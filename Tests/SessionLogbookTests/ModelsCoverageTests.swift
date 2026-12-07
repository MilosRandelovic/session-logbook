import Foundation
import XCTest

@testable import LogbookCore

final class ModelsCoverageTests: XCTestCase {
  func testWorkStatusOpenSemanticsAndCodableEnums() throws {
    XCTAssertTrue(WorkStatus.active.isOpen)
    XCTAssertTrue(WorkStatus.waiting.isOpen)
    XCTAssertTrue(WorkStatus.blocked.isOpen)
    XCTAssertFalse(WorkStatus.completed.isOpen)
    XCTAssertFalse(WorkStatus.abandoned.isOpen)

    let states = PullRequestState.allCases
    XCTAssertEqual(try JSONDecoder().decode([PullRequestState].self, from: JSONEncoder().encode(states)), states)
    let checks = CheckStatus.allCases
    XCTAssertEqual(try JSONDecoder().decode([CheckStatus].self, from: JSONEncoder().encode(checks)), checks)
  }

  func testThemeAndRepositoryMetrics() {
    let older = makeItem(id: "local", theme: "Export", repositoryPath: "/work/API", updatedAt: Date(timeIntervalSince1970: 10))
    let draft = makeItem(
      id: "draft", theme: "Export", repositoryPath: "/work/Web", pullRequestURL: "https://example.test/1", pullRequestState: .draft,
      checkStatus: .failing, updatedAt: Date(timeIntervalSince1970: 30))
    let merged = makeItem(
      id: "merged", theme: "Export", repositoryPath: "/work/API", pullRequestURL: "https://example.test/2", pullRequestState: .merged,
      updatedAt: Date(timeIntervalSince1970: 20))
    let group = ThemeGroup(name: "Export", items: [older, draft, merged])

    XCTAssertEqual(group.id, "Export")
    XCTAssertEqual(group.repositories.count, 2)
    XCTAssertEqual(group.pullRequests.count, 2)
    XCTAssertEqual(group.localBranches.map(\.id), ["local"])
    XCTAssertEqual(group.openPullRequestCount, 1)
    XCTAssertEqual(group.mergedPullRequestCount, 1)
    XCTAssertEqual(group.failingCheckCount, 1)
    XCTAssertEqual(group.lastActivityAt.timeIntervalSince1970, 30)

    let api = group.repositories.first { $0.path == "/work/API" }
    XCTAssertEqual(api?.id, "/work/API")
    XCTAssertEqual(api?.themes, ["Export"])
    XCTAssertEqual(api?.pullRequests.map(\.id), ["merged"])
    XCTAssertEqual(api?.localBranches.map(\.id), ["local"])
  }

  func testGroupingUsesUnsortedFallbackAndActivityOrdering() {
    let old = makeItem(id: "old", theme: "", repositoryPath: "/work/Old", updatedAt: Date(timeIntervalSince1970: 10))
    let new = makeItem(
      id: "new", sessionID: "second", harness: "claude-code", theme: "New", repositoryPath: "/work/New",
      updatedAt: Date(timeIntervalSince1970: 20), heartbeatAt: Date(timeIntervalSince1970: 30))
    let items = [old, new]

    XCTAssertEqual(items.groupedByTheme().map(\.name), ["New", "Unsorted"])
    XCTAssertEqual(items.groupedByRepository().map(\.name), ["New", "Old"])
    XCTAssertEqual(items.groupedBySession().map(\.id), ["Y2xhdWRlLWNvZGU=:c2Vjb25k", "Y29kZXg=:c2Vzc2lvbg=="])
    XCTAssertEqual(items.groupedBySession().first?.themes, ["New"])
  }

  func testSessionGroupingPreservesLiteralTupleIdentity() throws {
    let identities = [
      (harness: "a:b", session: "c", publicID: "YTpi:Yw=="), (harness: "a", session: "b:c", publicID: "YQ==:Yjpj"),
      (harness: "codex", session: "caf\u{00E9}", publicID: "Y29kZXg=:Y2Fmw6k="),
      (harness: "codex", session: "cafe\u{0301}", publicID: "Y29kZXg=:Y2FmZcyB"),
    ]
    var items: [WorkItem] = []
    for (index, identity) in identities.enumerated() {
      let date = Date(timeIntervalSince1970: Double(index + 1) * 100)
      items.append(makeItem(id: "first-\(index)", sessionID: identity.session, harness: identity.harness, updatedAt: date))
      var repeated = makeItem(
        id: "repeat-\(index)", sessionID: identity.session, harness: identity.harness, updatedAt: date.addingTimeInterval(1))
      repeated.harnessActivityAt = date.addingTimeInterval(10)
      items.append(repeated)
    }

    let groups = items.groupedBySession()
    XCTAssertEqual(groups.count, identities.count)
    XCTAssertEqual(Set(groups.map(\.id)).count, identities.count)
    for (index, identity) in identities.enumerated() {
      let group = try XCTUnwrap(
        groups.first { Data($0.harness.utf8) == Data(identity.harness.utf8) && Data($0.sessionID.utf8) == Data(identity.session.utf8) })
      XCTAssertEqual(group.id, identity.publicID)
      XCTAssertEqual(group.items.map(\.id), ["repeat-\(index)", "first-\(index)"])
      XCTAssertTrue(
        group.items.allSatisfy {
          Data($0.harness.utf8) == Data(identity.harness.utf8) && Data($0.sessionID.utf8) == Data(identity.session.utf8)
        })
      XCTAssertEqual(group.lastActivityAt, Date(timeIntervalSince1970: Double(index + 1) * 100 + 10))
    }
  }

  func testSessionStalenessRequiresAllOpenItemsToBeStale() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let staleDate = now.addingTimeInterval(-(3 * 24 * 60 * 60))
    let freshDate = now
    let stale = makeItem(id: "stale", heartbeatAt: staleDate)
    let fresh = makeItem(id: "fresh", heartbeatAt: freshDate)
    let completed = makeItem(id: "closed", status: .completed, heartbeatAt: staleDate)

    XCTAssertTrue(stale.isStale(at: now))
    XCTAssertFalse(fresh.isStale(at: now))
    XCTAssertFalse(completed.isStale(at: now))
    XCTAssertTrue(SessionGroup(sessionID: "s", harness: "codex", items: [stale, completed]).isStale(at: now))
    XCTAssertFalse(SessionGroup(sessionID: "s", harness: "codex", items: [stale, fresh]).isStale(at: now))
    XCTAssertFalse(SessionGroup(sessionID: "s", harness: "codex", items: [completed]).isStale(at: now))
  }

  func testHarnessActivityDistinguishesDriftedWorkFromStaleWork() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let oldHeartbeat = now.addingTimeInterval(-(3 * 24 * 60 * 60))
    let recentActivity = now.addingTimeInterval(-60)
    var active = makeItem(id: "active", updatedAt: oldHeartbeat, heartbeatAt: oldHeartbeat)

    XCTAssertEqual(active.activityState(at: now), .stale)
    active.harnessActivityAt = recentActivity
    XCTAssertEqual(active.activityState(at: now), .drifted)
    XCTAssertEqual(SessionGroup(sessionID: "session", harness: "codex", items: [active]).lastActivityAt, recentActivity)
    XCTAssertTrue(SessionGroup(sessionID: "session", harness: "codex", items: [active]).isDrifted(at: now))

    active.harnessActivityAt = now.addingTimeInterval(-(3 * 24 * 60 * 60))
    XCTAssertEqual(active.activityState(at: now), .stale)
    active.status = .completed
    XCTAssertEqual(active.activityState(at: now), .current)
  }

  func testActivityThresholdsAllowTwoDaysAndOneHourToUpdateTheLog() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let fortySevenHoursAgo = now.addingTimeInterval(-(47 * 60 * 60))
    var active = makeItem(id: "active", updatedAt: fortySevenHoursAgo, heartbeatAt: fortySevenHoursAgo)

    XCTAssertEqual(WorkItem.staleInterval, 48 * 60 * 60)
    XCTAssertEqual(WorkItem.logUpdateGraceInterval, 60 * 60)
    XCTAssertEqual(active.activityState(at: now), .current)

    active.harnessActivityAt = now.addingTimeInterval(-(46 * 60 * 60))
    XCTAssertEqual(active.activityState(at: now), .drifted)

    active.heartbeatAt = now.addingTimeInterval(-30 * 60)
    active.harnessActivityAt = now.addingTimeInterval(-10 * 60)
    XCTAssertEqual(active.activityState(at: now), .current)
  }

  func testDiscoveredWorkIdentityDistinguishesBranchesAndWorktrees() {
    let branch = DiscoveredWork(
      workspaceID: "w", repositoryPath: "/repo", repositoryName: "repo", branch: "feature", lastCommitSubject: "Work")
    let worktree = DiscoveredWork(
      workspaceID: "w", repositoryPath: "/repo", repositoryName: "repo", branch: "feature", worktreePath: "/worktree",
      lastCommitSubject: "Work", lastCommitAt: Date(timeIntervalSince1970: 10), workingTreeActivityAt: Date(timeIntervalSince1970: 20))
    XCTAssertEqual(branch.id, "L3JlcG8=:ZmVhdHVyZQ==:none")
    XCTAssertEqual(worktree.id, "L3JlcG8=:ZmVhdHVyZQ==:some:L3dvcmt0cmVl")
    XCTAssertNotEqual(branch.id, worktree.id)
    XCTAssertEqual(worktree.detectedActivityAt, Date(timeIntervalSince1970: 20))
  }

  func testPublicIDPreservesOnlyRepositoryLiteralBytes() {
    let composed = literalRow(repository: "/caf\u{00E9}")
    let decomposed = literalRow(repository: "/cafe\u{0301}")
    XCTAssertEqual(composed.id, "L2NhZsOp:ZmVhdHVyZQ==:some:L2NoZWNrb3V0")
    XCTAssertEqual(decomposed.id, "L2NhZmXMgQ==:ZmVhdHVyZQ==:some:L2NoZWNrb3V0")
    XCTAssertNotEqual(composed.id, decomposed.id, "Repository bytes alone must distinguish public IDs")
    XCTAssertEqual(Set([composed.id, decomposed.id]).count, 2)
  }

  func testPublicIDPreservesOnlyBranchLiteralBytes() {
    let composed = literalRow(branch: "caf\u{00E9}")
    let decomposed = literalRow(branch: "cafe\u{0301}")
    XCTAssertEqual(composed.id, "L3JlcG8=:Y2Fmw6k=:some:L2NoZWNrb3V0")
    XCTAssertEqual(decomposed.id, "L3JlcG8=:Y2FmZcyB:some:L2NoZWNrb3V0")
    XCTAssertNotEqual(composed.id, decomposed.id, "Branch bytes alone must distinguish public IDs")
    XCTAssertEqual(Set([composed.id, decomposed.id]).count, 2)
  }

  func testPublicIDPreservesOnlyCheckoutLiteralBytes() {
    let composed = literalRow(checkout: "/caf\u{00E9}")
    let decomposed = literalRow(checkout: "/cafe\u{0301}")
    XCTAssertEqual(composed.id, "L3JlcG8=:ZmVhdHVyZQ==:some:L2NhZsOp")
    XCTAssertEqual(decomposed.id, "L3JlcG8=:ZmVhdHVyZQ==:some:L2NhZmXMgQ==")
    XCTAssertNotEqual(composed.id, decomposed.id, "Checkout bytes alone must distinguish public IDs")
    XCTAssertEqual(Set([composed.id, decomposed.id]).count, 2)
  }

  private func literalRow(repository: String = "/repo", branch: String = "feature", checkout: String = "/checkout") -> DiscoveredWork {
    DiscoveredWork(
      workspaceID: "w", repositoryPath: repository, repositoryName: "repo", branch: branch, worktreePath: checkout,
      lastCommitSubject: "Work")
  }

  private func makeItem(
    id: String, sessionID: String = "session", harness: String = "codex", theme: String = "Theme", repositoryPath: String = "/work/Repo",
    pullRequestURL: String? = nil, pullRequestState: PullRequestState? = nil, checkStatus: CheckStatus = .unknown,
    status: WorkStatus = .active, updatedAt: Date = Date(timeIntervalSince1970: 1_000_000), heartbeatAt: Date? = nil
  ) -> WorkItem {
    WorkItem(
      id: id, sessionID: sessionID, harness: harness, theme: theme, repositoryPath: repositoryPath,
      repositoryName: URL(fileURLWithPath: repositoryPath).lastPathComponent, branch: "feature/\(id)", summary: "Summary \(id)",
      worktreePath: nil, pullRequestURL: pullRequestURL, pullRequestState: pullRequestState, checkStatus: checkStatus, status: status,
      createdAt: updatedAt, updatedAt: updatedAt, heartbeatAt: heartbeatAt ?? updatedAt, closedAt: status.isOpen ? nil : updatedAt)
  }
}
