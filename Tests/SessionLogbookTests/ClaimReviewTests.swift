import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

@MainActor final class ClaimReviewTests: XCTestCase {
  private let url = "https://github.com/Org/Repo/pull/12"

  func testVerifiedAPIRejectsForkAndOpenReplacement() async throws {
    let link = try XCTUnwrap(GitHubPullLink(url))
    XCTAssertNil(GitHubPullLink("https://example.org/Org/Repo/pull/12"))
    XCTAssertNil(GitHubPullLink("https://github.com/Org/Repo/compare/main...branch"))
    let head = String(repeating: "a", count: 40)
    @Sendable func payload(_ owner: String) -> Data {
      Data(
        """
        {"number":12,"merged_at":"2026-01-10T00:00:00Z","base":{"ref":"main","sha":"unused","repo":{"full_name":"org/repo"}},"head":{"ref":"feature/a+b","sha":"\(head)","repo":{"full_name":"\(owner)/repo"}}}
        """.utf8)
    }
    let fork = try await GitHubClaimAPI.verifiedMerge(link) { _ in payload("fork") }
    XCTAssertNil(fork)
    let reused = try await GitHubClaimAPI.verifiedMerge(link) { endpoint in
      endpoint.query == nil ? payload("org") : Data("[".utf8) + payload("org") + Data("]".utf8)
    }
    XCTAssertNil(reused)
    let merged = try await GitHubClaimAPI.verifiedMerge(link) { endpoint in
      XCTAssertEqual(endpoint.host, "api.github.com")
      if endpoint.query == nil { return payload("org") }
      XCTAssertTrue(endpoint.absoluteString.contains("%2B"))
      XCTAssertEqual(URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.queryItems?.last?.value, "org:feature/a+b")
      return Data("[]".utf8)
    }
    XCTAssertEqual(merged?.head, head)
  }

  func testReviewAndSelectiveClosureRecheckDurableAndGitState() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "git@github.com-work:Org/Repo.git"], at: f.repository)
    let head = try XCTUnwrap(try f.preview().first?.head)
    let service = ClaimReviewService { _ in VerifiedMerge(branch: "feature/finished", head: head, mergedAt: .distantFuture) }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: service)
    func owner(_ name: String, branch: String = "feature/finished") throws -> WorkItem {
      try registerWork(
        in: f.store, sessionID: name, repositoryPath: f.repository.path, branch: branch, pullRequestURL: url, pullRequestState: .open)
    }
    let selected = try owner("selected")
    let changed = try owner("changed")
    let untouched = try owner("untouched")
    _ = try owner("reviewer", branch: "review/helper")
    await model.refresh()
    model.toggleAttention(.readyToClose)
    await model.checkReadyClaims()
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [selected.id, changed.id, untouched.id])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    let reviewed = model.visibleItems.compactMap(model.readyClaim)
    _ = try f.store.update(id: changed.id, summary: "New work since review")
    let completed = try await model.closeReviewed(reviewed.filter { $0.id != untouched.id }, roots: model.workspaces)
    XCTAssertEqual(completed, [selected.id])
    let closed = try f.store.item(id: selected.id)
    XCTAssertEqual(closed.status, .completed)
    XCTAssertEqual(closed.updatedAt, fixtureRuntime.now())
    XCTAssertEqual(closed.closedAt, fixtureRuntime.now())
    XCTAssertTrue(try f.store.list(statuses: [.completed]).contains { $0.id == selected.id && $0.status == .completed })
    XCTAssertEqual(closed.pullRequestState, .merged)
    XCTAssertEqual(try f.store.item(id: selected.id).heartbeatAt, selected.heartbeatAt)
    XCTAssertTrue(try f.store.item(id: changed.id).status.isOpen)
    XCTAssertTrue(try f.store.item(id: untouched.id).status.isOpen)
    try f.addCheckout()
    try Data("follow-up".utf8).write(to: f.checkout.appendingPathComponent("new-work"))
    let stale = try await model.closeReviewed(reviewed.filter { $0.id == untouched.id }, roots: model.workspaces)
    XCTAssertTrue(stale.isEmpty)
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(try f.store.item(id: untouched.id).status.isOpen)
  }

  func testReviewRequiresUnchangedHeadAndReliableGitHubEvidence() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let head = try XCTUnwrap(try f.preview().first?.head)
    let item = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", pullRequestURL: url, pullRequestState: .merged)
    let git = LocalGitMaintenance(runtime: fixtureRuntime)
    let merged = ClaimReviewService { _ in VerifiedMerge(branch: item.branch, head: head, mergedAt: .distantFuture) }
    for service in [ClaimReviewService { _ in nil }, ClaimReviewService { _ in throw URLError(.notConnectedToInternet) }] {
      let report = try await service.check(items: [item], workspaces: [f.workspace], maintenance: git)
      XCTAssertTrue(report.rows.isEmpty)
    }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "follow-up"], at: f.checkout)
    let updated = try await merged.check(items: [item], workspaces: [f.workspace], maintenance: git)
    XCTAssertTrue(updated.rows.isEmpty)
    try runGit(["checkout", "--detach"], at: f.checkout)
    var recorded = item
    recorded.worktreePath = f.checkout.path
    XCTAssertThrowsError(try git.reviewedLocalHead(item: recorded, link: XCTUnwrap(GitHubPullLink(url)), workspaces: [f.workspace]))
  }

  func testMissingBranchNeedsPositiveInventoryAndSameOrigin() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "already-removed", pullRequestURL: url)
    let link = try XCTUnwrap(GitHubPullLink(url))
    let git = LocalGitMaintenance(runtime: fixtureRuntime)
    XCTAssertThrowsError(try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]))
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    XCTAssertNil(try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]))
    XCTAssertThrowsError(try git.reviewedLocalHead(item: item, link: link, workspaces: []))
    let row = ReviewedClaim(item: item, link: link, mergedHead: String(repeating: "0", count: 40), localHead: nil)
    try f.store.setThemeArchived(item.theme, archived: true)
    XCTAssertTrue(try f.store.completeReviewedClaims([row], workspaces: [f.workspace]).isEmpty)
    XCTAssertThrowsError(try f.store.completeReviewedClaims([row], workspaces: []))
    XCTAssertTrue(try f.store.item(id: item.id).status.isOpen)
  }
}
