import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

actor ControlledReviewMerge {
  private var result: VerifiedMerge?
  private var heldCall: Int?
  private var continuation: AsyncStream<Void>.Continuation?
  private(set) var calls = 0
  init(_ result: VerifiedMerge?, heldCall: Int? = nil) {
    self.result = result;
    self.heldCall = heldCall
  }
  func set(_ result: VerifiedMerge?) { self.result = result }
  /// Does nothing unless a call is already held, so callers await `awaitHeld` first.
  func release() { continuation?.finish() }
  func holdNext() { heldCall = calls + 1 }
  var isHeld: Bool { continuation != nil }
  func merge(_ link: GitHubPullLink) async throws -> VerifiedMerge? {
    calls += 1
    let answer = result
    if calls == heldCall {
      let (stream, release) = AsyncStream<Void>.makeStream()
      continuation = release
      for await _ in stream {}
      continuation = nil
      try Task.checkCancellation()
    }
    return answer
  }
}

private struct ClaimReviewDiscovery: WorkDiscovering {
  let item: DiscoveredWork
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: [item]) }
}

extension XCTestCase {
  @MainActor func awaitHeld(_ api: ControlledReviewMerge) async throws {
    let entered = expectation(description: "GitHub response held")
    let task = Task {
      while !(await api.isHeld) {
        try Task.checkCancellation();
        await Task.yield()
      }
      entered.fulfill()
    }
    await fulfillment(of: [entered], timeout: 3)
    task.cancel()
    _ = await task.result
    let held = await api.isHeld
    XCTAssertTrue(held)
  }
}

@MainActor final class ClaimReviewModelTests: XCTestCase {
  func testAwaitHeldRecordsFailureWithinItsBoundWhenNoCallIsHeld() async throws {
    let api = ControlledReviewMerge(nil)
    let options = XCTExpectedFailure.Options()
    options.isStrict = true
    XCTExpectFailure("awaitHeld gives up on a call that is never held and records a failure", options: options)
    try await awaitHeld(api)
  }

  func testCompletedClaimCleanupVerifiesMergeAndHonorsIgnoredConsent() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    try f.setOriginDefault()
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Merged by squash"], at: f.checkout)
    let claim = try owner(f)
    _ = try f.store.update(id: claim.id, status: .completed)
    try Data("artifact\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
    try Data("generated".utf8).write(to: f.checkout.appendingPathComponent("artifact"))
    let branch = try XCTUnwrap(f.preview().first { $0.kind == .branch })
    let api = ControlledReviewMerge(VerifiedMerge(branch: claim.branch, head: branch.head, mergedAt: fixtureRuntime.now()))
    let model = model(f, api: api)
    await model.refresh()
    model.cleanup.show(.theme(claim.theme))
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    XCTAssertTrue(try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch }).canSelect)
    XCTAssertFalse(try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .worktree }).canSelect)
    model.cleanup.show(.theme(claim.theme), includeIgnoredFiles: true)
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    XCTAssertEqual(model.cleanup.candidates.count, 2)
    XCTAssertTrue(model.cleanup.candidates.allSatisfy(\.canSelect))
    let previewCalls = await api.calls
    XCTAssertEqual(previewCalls, 1, "Changing ignored-file consent can reuse already verified PR evidence.")
    model.cleanup.execute(ids: Set(model.cleanup.candidates.map(\.id)))
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true, true])
    XCTAssertFalse(try f.branchExists())
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertEqual(try f.store.item(id: claim.id).status, .completed)
    let totalCalls = await api.calls
    XCTAssertEqual(totalCalls, 2, "Submission requires a fresh GitHub check.")
    await model.cancelActions()
  }

  func testAProtectedBranchStaysBlockedOnceGitHubSaysThatItIsMerged() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Merged by squash"], at: f.checkout)
    let api = ControlledReviewMerge(try evidence(f))
    let claim = try owner(f)
    try f.store.fixtureConfiguration.update(for: f.store) { [.setWorkspace($0.workspaces[0].name, .protectedBranches([claim.branch]))] }
    let model = model(f, api: api)
    await model.refresh()
    model.cleanup.show(.repository(f.repository.path))
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    let calls = await api.calls
    XCTAssertEqual(calls, 1)
    let branch = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch && $0.branch == claim.branch })
    XCTAssertEqual(branch.blockers, ["\(claim.branch) is protected in config.yml."])
    XCTAssertFalse(branch.canSelect)
    await model.cancelActions()
  }

  func testABranchThatIsProtectedWhileTheSheetIsOpenStays() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let branch = "feature/finished"
    let model = model(f, api: ControlledReviewMerge(nil))
    await model.refresh()
    model.cleanup.show(.repository(f.repository.path))
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    let chosen = model.cleanup.candidates.filter(\.canSelect)
    XCTAssertEqual(Set(chosen.map(\.kind)), [.branch, .worktree])
    try f.store.fixtureConfiguration.update(for: f.store) { [.setWorkspace($0.workspaces[0].name, .protectedBranches([branch]))] }
    model.cleanup.execute(ids: Set(chosen.map(\.id)))
    try await waitUntil { !model.cleanup.isExecuting && !model.cleanup.results.isEmpty }
    XCTAssertTrue(try f.branchExists())
    XCTAssertEqual(model.cleanup.results.filter { !$0.succeeded }.map(\.message), ["\(branch) is protected in config.yml."])
    XCTAssertEqual(model.cleanup.results.count, 2, "The worktree can still go")
    await model.cancelActions()
  }

  func testCleanupServiceChecksClosedPostMergeActivityOnlyForCleanup() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let merged = try evidence(f)
    var claim = try owner(f)
    claim.status = .completed
    claim.harnessActivityAt = merged.mergedAt.addingTimeInterval(1)
    let api = ControlledReviewMerge(merged)
    let service = ClaimReviewService(merge: api.merge)
    let maintenance = LocalGitMaintenance(runtime: fixtureRuntime)
    let completion = try await service.check(items: [claim], workspaces: [f.workspace], maintenance: maintenance)
    XCTAssertTrue(completion.rows.isEmpty)
    let completionCalls = await api.calls
    XCTAssertEqual(completionCalls, 0)
    var openClaim = claim
    openClaim.status = .active
    let openCompletion = try await service.check(items: [openClaim], workspaces: [f.workspace], maintenance: maintenance)
    XCTAssertNil(openCompletion.rows[openClaim.id])
    XCTAssertTrue(openCompletion.issues.isEmpty)
    let cleanup = try await service.check(items: [claim], workspaces: [f.workspace], maintenance: maintenance, purpose: .cleanup)
    XCTAssertEqual(cleanup.rows[claim.id]?.localHead, merged.head)
    XCTAssertEqual(cleanup.rows[claim.id]?.item.harnessActivityAt, claim.harnessActivityAt)
    let cleanupCalls = await api.calls
    XCTAssertEqual(cleanupCalls, 2)
  }

  func testRepositoryAndEntryCleanupVerifyLinkedAndAliasOwnersOnly() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    let merged = try evidence(f)
    let recordedAlias = f.directory.appendingPathComponent("checkout-alias")
    let linked = try registerWork(
      in: f.store, sessionID: "linked", repositoryPath: f.checkout.path, branch: merged.branch,
      pullRequestURL: "https://github.com/org/repo/pull/1")
    let alias = try registerWork(
      in: f.store, sessionID: "alias", repositoryPath: recordedAlias.path, branch: merged.branch,
      pullRequestURL: "https://github.com/org/repo/pull/2")
    XCTAssertNotEqual(alias.repositoryPath, linked.repositoryPath)
    try FileManager.default.createSymbolicLink(at: recordedAlias, withDestinationURL: f.checkout)
    let foreign = f.directory.appendingPathComponent("unrelated")
    try runGit(["clone", "--no-hardlinks", f.repository.path, foreign.path], at: f.directory)
    try runGit(["remote", "set-url", "origin", "https://github.com/org/repo.git"], at: foreign)
    try runGit(["branch", merged.branch, "refs/remotes/origin/" + merged.branch], at: foreign)
    XCTAssertEqual(
      GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", merged.branch], at: foreign), as: UTF8.self)), merged.head)
    _ = try registerWork(
      in: f.store, sessionID: "unrelated", repositoryPath: foreign.path, branch: merged.branch,
      pullRequestURL: "https://github.com/org/repo/pull/3")
    let requests = TestDateProvider(Date(timeIntervalSince1970: 0))
    let review = ClaimReviewService { link in
      requests.set(requests().addingTimeInterval(1))
      XCTAssertTrue([1, 2].contains(link.number), "An unrelated repository cannot authorize cleanup even with the same origin and tip.")
      return merged
    }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: review)
    await model.refresh()
    for scope in [CleanupScope.repository(f.repository.path), .entry(repository: f.repository.path, branch: merged.branch)] {
      model.cleanup.show(scope)
      try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
      let branch = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch && $0.branch == merged.branch })
      XCTAssertEqual(Set(branch.owners.map(\.id)), [linked.id, alias.id])
      XCTAssertTrue(branch.canSelect, "\(branch.blockers), \(model.cleanup.verificationIssues)")
      XCTAssertTrue(try f.branchExists())
      model.cleanup.dismiss()
    }
    XCTAssertEqual(requests().timeIntervalSince1970, 4)
    await model.cancelActions()
  }

  func testCleanupShowsUsableLocalPreviewWhileGitHubIsHeldAndNoMergeRemainsBlocked() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Not proven merged"], at: f.checkout)
    let merged = try evidence(f)
    _ = try owner(f)
    try runGit(["branch", "locally-integrated", "main"], at: f.repository)
    let api = ControlledReviewMerge(nil, heldCall: 1)
    let model = model(f, api: api)
    await model.refresh()
    model.cleanup.show(.repository(f.repository.path))
    try await awaitHeld(api)
    XCTAssertTrue(model.cleanup.isCheckingMerges)
    XCTAssertFalse(model.cleanup.isPreparing)
    XCTAssertEqual(model.cleanup.candidates.first { $0.branch == "locally-integrated" }?.canSelect, true)
    XCTAssertEqual(model.cleanup.candidates.first { $0.kind == .worktree && $0.branch == merged.branch }?.canSelect, true)
    let pending = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch && $0.branch == merged.branch })
    XCTAssertFalse(pending.canSelect)
    await api.release()
    try await waitUntil { !model.cleanup.isCheckingMerges && !model.cleanup.isPreparing }
    XCTAssertEqual(model.cleanup.candidates.first { $0.id == pending.id }?.canSelect, false)
    XCTAssertTrue(model.cleanup.verificationIssues.isEmpty)
    await model.cancelActions()
  }

  func testCleanupKeepsIndependentResourcesWhenEffectiveOriginFailsAfterGitHubProof() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    let merged = try evidence(f)
    _ = try owner(f)
    let originFailure = TestDateProvider(.distantPast)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: ClaimReviewService { _ in
        originFailure.set(.distantFuture)
        return merged
      })
    let native = model.cleanup.maintenance.capture
    model.cleanup.maintenance.capture = { query in
      if query.arguments == ["remote", "get-url", "--all", "origin"], originFailure() == .distantFuture {
        return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("fixture origin query failed".utf8))
      }
      return try native(query)
    }
    await model.refresh()
    model.cleanup.show(.entry(repository: f.repository.path, branch: merged.branch))
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    XCTAssertEqual(originFailure(), .distantFuture)
    let worktree = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .worktree })
    XCTAssertTrue(worktree.canSelect)
    let diagnostic = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch })
    XCTAssertFalse(diagnostic.canSelect)
    XCTAssertEqual(diagnostic.blockers, ["Could not verify the effective origin: fixture origin query failed"])
    XCTAssertTrue(model.cleanup.verificationIssues.isEmpty)
    await model.cancelActions()
  }

  func testHeldMergeRefreshDistinguishesFailedInspectionFromVerifiedRefAbsence() async throws {
    for scenario in ["failed inventory", "absent ref", "changed tip"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
      try runGit(["worktree", "remove", f.checkout.path], at: f.repository)
      try runGit(["branch", "independent"], at: f.repository)
      try runGit(["worktree", "add", f.checkout.path, "independent"], at: f.repository)
      let merged = try evidence(f)
      _ = try owner(f)
      let api = ControlledReviewMerge(merged, heldCall: 1)
      let model = model(f, api: api)
      let native = model.cleanup.maintenance.capture
      let failInspection = TestDateProvider(.distantPast)
      model.cleanup.maintenance.capture = { query in
        if failInspection() == .distantFuture && query.arguments.starts(with: ["for-each-ref"]) {
          return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("held refresh inventory failed".utf8))
        }
        return try native(query)
      }
      await model.refresh()
      model.cleanup.show(.repository(f.repository.path))
      try await awaitHeld(api)
      let pending = try XCTUnwrap(model.cleanup.candidates.first { $0.branch == merged.branch && $0.kind == .branch })
      let independent = try XCTUnwrap(model.cleanup.candidates.first { $0.branch == "independent" && $0.kind == .worktree })
      XCTAssertFalse(pending.canSelect)
      XCTAssertTrue(independent.canSelect)
      switch scenario {
      case "failed inventory": failInspection.set(.distantFuture)
      case "absent ref": try runGit(["update-ref", "-d", "refs/heads/" + merged.branch], at: f.repository)
      default: try runGit(["branch", "-f", merged.branch, "main"], at: f.repository)
      }
      await api.release()
      try await waitUntil { !model.cleanup.isCheckingMerges && !model.cleanup.isPreparing }
      if scenario != "absent ref" {
        let diagnostic = try XCTUnwrap(model.cleanup.candidates.first { $0.id == pending.id })
        XCTAssertFalse(diagnostic.canSelect)
        XCTAssertFalse(diagnostic.ownershipIsVerified)
        XCTAssertEqual(diagnostic.branch, pending.branch)
        XCTAssertEqual(diagnostic.repositoryPath, f.repository.path)
        let message = scenario == "failed inventory" ? "held refresh inventory failed" : "The reviewed branch tip changed."
        XCTAssertTrue(diagnostic.blockers.contains { $0.contains(message) }, "\(diagnostic.blockers)")
      } else {
        XCTAssertFalse(model.cleanup.candidates.contains { $0.branch == merged.branch })
      }
      let retained = try XCTUnwrap(model.cleanup.candidates.first { $0.id == independent.id })
      XCTAssertTrue(retained.canSelect)
      XCTAssertEqual(retained.head, independent.head)
      XCTAssertTrue(try f.branchExists("independent"))
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
      XCTAssertEqual(try f.branchExists(), scenario != "absent ref")
      XCTAssertTrue(model.cleanup.results.isEmpty)
      await model.cancelActions()
    }
  }

  func testHeldMergeRefreshRefusesRetargetedRequestedCheckoutAlias() async throws {
    for duringInspection in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
      let merged = try evidence(f)
      _ = try owner(f)
      let alias = f.directory.appendingPathComponent("alias")
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.checkout)
      let api = ControlledReviewMerge(merged, heldCall: 1)
      let model = model(f, api: api)
      let retarget: @Sendable () throws -> Void = {
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.repository)
      }
      let inspection = TestDateProvider(.distantPast)
      let native = model.cleanup.maintenance.capture
      model.cleanup.maintenance.capture = { query in
        let result = try native(query)
        if duringInspection, inspection() == .distantFuture, query.directory.url.lastPathComponent == f.repository.lastPathComponent,
          query.arguments == ["for-each-ref", "--format=%(refname)%00%(objectname)", "refs/heads/"]
        {
          XCTAssertEqual(result.status, 0)
          XCTAssertFalse(String(decoding: result.standardOutput, as: UTF8.self).contains("refs/heads/\(merged.branch)\0"))
          try retarget()
          inspection.set(.distantPast)
        }
        return result
      }
      await model.refresh()
      model.cleanup.show(.entry(repository: alias.path, branch: merged.branch))
      try await awaitHeld(api)
      let pending = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch })
      if duringInspection {
        try runGit(["switch", "--detach", merged.head], at: f.checkout)
        try runGit(["update-ref", "-d", "refs/heads/" + merged.branch], at: f.repository)
        inspection.set(.distantFuture)
      } else {
        try retarget()
      }
      await api.release()
      try await waitUntil { !model.cleanup.isCheckingMerges && !model.cleanup.isPreparing }
      XCTAssertEqual(inspection(), .distantPast)
      let diagnostic = try XCTUnwrap(model.cleanup.candidates.first { $0.id == pending.id })
      XCTAssertFalse(diagnostic.canSelect)
      XCTAssertEqual(diagnostic.repositoryPath, alias.path)
      XCTAssertEqual(diagnostic.blockers, ["Requested checkout changed since review."])
      XCTAssertEqual(try f.branchExists(), !duringInspection)
      XCTAssertEqual(
        GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "HEAD"], at: f.checkout), as: UTF8.self)), merged.head)
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.repository.path))
      XCTAssertTrue(model.cleanup.results.isEmpty)
      await model.cancelActions()
    }
  }

  func testHeldMergeProofCannotRefreshIndependentIntegratedBranchTip() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    let merged = try evidence(f)
    _ = try owner(f)
    try runGit(["branch", "independent"], at: f.repository)
    let api = ControlledReviewMerge(merged, heldCall: 1)
    let model = model(f, api: api)
    await model.refresh()
    model.cleanup.show(.repository(f.repository.path))
    try await awaitHeld(api)
    let presentation = try XCTUnwrap(model.cleanup.presentation)
    let original = try XCTUnwrap(model.cleanup.candidates.first { $0.branch == "independent" })
    XCTAssertTrue(original.canSelect)
    try runGit(["commit", "--allow-empty", "-m", "New integrated tip"], at: f.repository)
    try runGit(["branch", "-f", "independent", "main"], at: f.repository)
    try f.setOriginDefault()
    let advanced = try XCTUnwrap(f.preview(branch: "independent").first)
    XCTAssertTrue(advanced.canSelect)
    XCTAssertNotEqual(advanced.head, original.head)
    XCTAssertNotEqual(advanced.baseHead, original.baseHead)
    await api.release()
    try await waitUntil { !model.cleanup.isCheckingMerges && !model.cleanup.isPreparing }
    let displayed = try XCTUnwrap(model.cleanup.candidates.first { $0.id == original.id })
    XCTAssertEqual(displayed.head, original.head)
    XCTAssertEqual(displayed.baseHead, original.baseHead)
    XCTAssertTrue(displayed.canSelect)
    XCTAssertEqual(model.cleanup.candidates.first { $0.branch == merged.branch && $0.kind == .branch }?.canSelect, true)
    model.cleanup.execute(selected: [displayed], presentationID: presentation.id)
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [false])
    XCTAssertTrue(try f.branchExists("independent"))
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
    await model.cancelActions()
  }

  func testStaleConfirmationCannotSubmitSameCandidateAfterReopeningCleanup() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let model = model(f, api: ControlledReviewMerge(nil))
    let mutations = TestDateProvider(Date(timeIntervalSince1970: 0))
    model.cleanup.maintenance.beforeMutation = { _ in mutations.set(mutations().addingTimeInterval(1)) }
    let scope = CleanupScope.entry(repository: f.repository.path, branch: "feature/finished")
    await model.refresh()
    model.cleanup.show(scope)
    try await waitUntil { !model.cleanup.isPreparing }
    let stale = try XCTUnwrap(model.cleanup.presentation)
    let staleCandidate = try XCTUnwrap(model.cleanup.candidates.first)
    XCTAssertTrue(staleCandidate.canSelect)
    model.cleanup.dismiss()
    model.cleanup.show(scope)
    try await waitUntil { !model.cleanup.isPreparing }
    let current = try XCTUnwrap(model.cleanup.presentation)
    let currentCandidate = try XCTUnwrap(model.cleanup.candidates.first)
    XCTAssertNotEqual(stale.id, current.id)
    XCTAssertEqual(staleCandidate.id, currentCandidate.id)

    model.cleanup.execute(selected: [staleCandidate], presentationID: stale.id)
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertTrue(model.cleanup.results.isEmpty)
    XCTAssertEqual(mutations().timeIntervalSince1970, 0)
    XCTAssertTrue(try f.branchExists())

    model.cleanup.execute(selected: [currentCandidate], presentationID: current.id)
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true])
    XCTAssertEqual(mutations().timeIntervalSince1970, 1)
    XCTAssertFalse(try f.branchExists())
    await model.cancelActions()
  }

  func testHeldMergeProofCannotRefreshSelectedWorktreeIgnoredPaths() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    try Data("first-cache\nlate-cache\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
    let first = f.checkout.appendingPathComponent("first-cache")
    let late = f.checkout.appendingPathComponent("late-cache")
    try Data("reviewed".utf8).write(to: first)
    let merged = try evidence(f)
    _ = try owner(f)
    let api = ControlledReviewMerge(merged, heldCall: 1)
    let model = model(f, api: api)
    await model.refresh()
    model.cleanup.show(.entry(repository: f.repository.path, branch: merged.branch), includeIgnoredFiles: true)
    try await awaitHeld(api)
    let presentation = try XCTUnwrap(model.cleanup.presentation)
    let selected = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .worktree })
    XCTAssertTrue(selected.canSelect)
    XCTAssertEqual(selected.ignoredPaths, ["first-cache"])
    try Data("keep".utf8).write(to: late)
    await api.release()
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    XCTAssertEqual(model.cleanup.candidates.first { $0.kind == .branch }?.canSelect, true)
    XCTAssertEqual(model.cleanup.candidates.first { $0.id == selected.id }?.ignoredPaths, selected.ignoredPaths)
    model.cleanup.execute(selected: [selected], presentationID: presentation.id)
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [false])
    XCTAssertTrue(model.cleanup.results.first?.message.contains("Local state changed or is blocked") == true)
    XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "reviewed")
    XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "keep")
    XCTAssertTrue(try f.branchExists())
    await model.cancelActions()
  }

  func testCleanupReportsGitHubFailureAndRefusesChangedEligibilityOnSubmission() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    let merged = try evidence(f)
    let claim = try owner(f)
    let api = ControlledReviewMerge(merged)
    let available = TestDateProvider(.distantPast)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: ClaimReviewService { link in
        if available() == .distantPast { throw GitHubRateLimit() }
        return try await api.merge(link)
      })
    let scope = CleanupScope.entry(repository: f.repository.path, branch: merged.branch)
    await model.refresh()
    model.cleanup.show(scope)
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    let pending = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .branch })
    XCTAssertFalse(pending.canSelect)
    XCTAssertEqual(model.cleanup.verificationIssues[pending.id], GitHubRateLimit().localizedDescription)
    model.cleanup.dismiss()
    available.set(.distantFuture)
    model.cleanup.show(scope)
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    XCTAssertEqual(model.cleanup.candidates.first { $0.id == pending.id }?.canSelect, true)
    await api.set(nil)
    let worktree = try XCTUnwrap(model.cleanup.candidates.first { $0.kind == .worktree })
    XCTAssertTrue(worktree.canSelect)
    let selected = Set(model.cleanup.candidates.map(\.id))
    model.cleanup.execute(ids: selected)
    try await waitUntil { !model.cleanup.isExecuting }
    let result = try XCTUnwrap(model.cleanup.results.first { $0.id == pending.id })
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("could not reconfirm"), result.message)
    XCTAssertEqual(model.cleanup.results.first { $0.id == worktree.id }?.succeeded, true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(try f.store.item(id: claim.id).status.isOpen)
    let calls = await api.calls
    XCTAssertEqual(calls, 2)
    await model.cancelActions()
  }

  private let url = "https://github.com/org/repo/pull/12"

  private func owner(_ f: MaintenanceFixture, session: String = "owner", branch: String = "feature/finished") throws -> WorkItem {
    try registerWork(in: f.store, sessionID: session, repositoryPath: f.repository.path, branch: branch, pullRequestURL: url)
  }

  private func evidence(_ f: MaintenanceFixture) throws -> VerifiedMerge {
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    try f.setOriginDefault()
    let head = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "feature/finished"], at: f.repository), as: UTF8.self))
    return VerifiedMerge(branch: "feature/finished", head: head, mergedAt: fixtureRuntime.now())
  }

  private func model(_ f: MaintenanceFixture, api: ControlledReviewMerge, runtime: LogbookRuntime = fixtureRuntime) -> LogbookModel {
    LogbookModel(
      runtime: runtime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: ClaimReviewService(merge: api.merge))
  }

  func testServiceUsesLiteralBranchAndBeforeEqualAfterHarnessActivity() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let merged = try evidence(f)
    var item = try owner(f)
    let git = LocalGitMaintenance(runtime: fixtureRuntime)
    let service = ClaimReviewService { _ in merged }
    for offset in [-1.0, 0, 1] {
      item.harnessActivityAt = merged.mergedAt.addingTimeInterval(offset)
      let report = try await service.check(items: [item], workspaces: [f.workspace], maintenance: git)
      XCTAssertEqual(report.rows[item.id] != nil, offset <= 0)
    }
    try runGit(["branch", "é"], at: f.repository)
    item = try owner(f, session: "unicode", branch: "é")
    let differentBytes = ClaimReviewService { _ in VerifiedMerge(branch: "e\u{301}", head: merged.head, mergedAt: merged.mergedAt) }
    let report = try await differentBytes.check(items: [item], workspaces: [f.workspace], maintenance: git)
    XCTAssertTrue(report.rows.isEmpty)
  }

  func testSubmissionRechecksGitHubAndLocalWorkCreatedDuringResponse() async throws {
    for changed in ["github", "local"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let api = ControlledReviewMerge(try evidence(f), heldCall: changed == "local" ? 2 : nil)
      let item = try owner(f)
      let model = model(f, api: api)
      await model.refresh()
      await model.checkReadyClaims()
      let reviewed = try XCTUnwrap(model.readyClaim(item))
      if changed == "github" { await api.set(nil) }
      let task = Task { try await model.closeReviewed([reviewed], roots: [f.workspace]) }
      if changed == "local" {
        try await awaitHeld(api)
        try Data("follow-up".utf8).write(to: f.checkout.appendingPathComponent("new-work"))
        await api.release()
      }
      let closed = try await task.value
      XCTAssertTrue(closed.isEmpty, changed)
      XCTAssertTrue(try f.store.item(id: item.id).status.isOpen)
      XCTAssertTrue(try f.branchExists())
      XCTAssertTrue(model.skippedClaimReasons[item.id]?.contains(changed == "local" ? "local work" : "no longer matches") == true)
      if changed == "local" {
        XCTAssertEqual(try String(contentsOf: f.checkout.appendingPathComponent("new-work"), encoding: .utf8), "follow-up")
      }
      XCTAssertFalse(model.checkingClaims)
    }
  }

  func testSubmissionRejectsIndependentlyChangedValidLocalAndMergedHeads() async throws {
    for change in ["local", "merged"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      let original = try evidence(f)
      let merged = VerifiedMerge(branch: "removed", head: original.head, mergedAt: original.mergedAt)
      let api = ControlledReviewMerge(merged, heldCall: change == "local" ? 2 : nil)
      let item = try owner(f, branch: "removed")
      let model = model(f, api: api)
      await model.refresh()
      await model.checkReadyClaims()
      let row = try XCTUnwrap(model.readyClaim(item))
      XCTAssertNil(row.localHead)
      if change == "local" {
        try runGit(["branch", "removed", merged.head], at: f.repository)
      } else {
        try runGit(["commit", "--allow-empty", "-m", "Different merged tip"], at: f.repository)
        let head = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "HEAD"], at: f.repository), as: UTF8.self))
        XCTAssertNotEqual(head, merged.head)
        await api.set(VerifiedMerge(branch: "removed", head: head, mergedAt: merged.mergedAt))
      }
      let task = Task { try await model.closeReviewed([row], roots: [f.workspace]) }
      if change == "local" {
        try await awaitHeld(api)
        // Return to the reviewed absence so the final inspection cannot mask a missing comparison against the fresh evidence.
        try runGit(["branch", "-D", "removed"], at: f.repository)
        await api.release()
      }
      let completed = try await task.value
      XCTAssertTrue(completed.isEmpty, change)
      XCTAssertEqual(try f.store.item(id: item.id), item, change)
      XCTAssertTrue(model.skippedClaimReasons[item.id]?.contains("no longer matches") == true)
      XCTAssertFalse(try f.branchExists("removed"))
    }
  }

  func testSubmissionRejectsCleanBranchRemovalDuringGitHubResponse() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let api = ControlledReviewMerge(try evidence(f), heldCall: 2)
    let item = try owner(f)
    let model = model(f, api: api)
    await model.refresh()
    await model.checkReadyClaims()
    let row = try XCTUnwrap(model.readyClaim(item))
    let task = Task { try await model.closeReviewed([row], roots: [f.workspace]) }
    try await awaitHeld(api)
    try runGit(["branch", "-D", item.branch], at: f.repository)
    await api.release()
    let completed = try await task.value
    XCTAssertTrue(completed.isEmpty)
    XCTAssertEqual(model.skippedClaimReasons[item.id], "Local branch tip changed.")
    XCTAssertEqual(try f.store.item(id: item.id), item)
    XCTAssertFalse(try f.branchExists())
    XCTAssertTrue(try fixtureGit(["status", "--porcelain"], at: f.repository).isEmpty)
  }

  func testCommittedCompletionSurvivesSubsequentSnapshotFailure() async throws {
    for cancellation in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      let merged = try evidence(f)
      let item = try owner(f)
      let next = try owner(f, session: "next")
      let failRead = TestDateProvider(.distantPast)
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: f.store.databaseURL,
        testHooks: LogbookStoreTestHooks(snapshotRootsRead: {
          if failRead() == .distantFuture {
            if cancellation { throw CancellationError() }
            throw LogbookError.invalid("Fixture snapshot failure")
          }
        }))
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
        reviewService: ClaimReviewService { _ in merged })
      await model.refresh()
      await model.checkReadyClaims()
      let row = try XCTUnwrap(model.readyClaim(item))
      let nextRow = try XCTUnwrap(model.readyClaim(next))
      failRead.set(.distantFuture)
      let completed = try await model.closeReviewed([row], roots: [f.workspace])
      XCTAssertEqual(completed, [item.id])
      XCTAssertEqual(try f.store.item(id: item.id).status, .completed)
      if cancellation {
        XCTAssertNil(model.claimCompletionRefreshError)
      } else {
        XCTAssertTrue(model.claimCompletionRefreshError?.contains("Fixture snapshot failure") == true)
      }
      XCTAssertNil(model.readyClaim(item))
      failRead.set(.distantPast)
      let nextCompleted = try await model.closeReviewed([nextRow], roots: [f.workspace])
      XCTAssertEqual(nextCompleted, [next.id])
      XCTAssertEqual(try f.store.item(id: next.id).status, .completed)
      XCTAssertNil(model.claimCompletionRefreshError, "A successful submission clears the previous refresh warning")
    }
  }

  func testPinnedReviewUsesActualSheetCandidatesForSelectAll() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let api = ControlledReviewMerge(try evidence(f))
    let pinned = try registerWork(
      in: f.store, sessionID: "pinned", theme: "Pinned", repositoryPath: f.repository.path, branch: "feature/finished", pullRequestURL: url)
    let hidden = try registerWork(
      in: f.store, sessionID: "hidden", theme: "Hidden", repositoryPath: f.repository.path, branch: "feature/finished", pullRequestURL: url)
    let model = model(f, api: api)
    await model.refresh()
    model.selectAttention(.readyToClose)
    await model.checkReadyClaims()
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [pinned.id, hidden.id])
    let preferences = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("pinned-review").path))
    preferences.set(true, forKey: "pinnedThemesOnly")
    preferences.set(try JSONEncoder().encode(["Pinned"]), forKey: "pinnedThemes")
    let view = activityView(model: model, preferences: preferences)
    let selection = view.readyReviewSelection
    XCTAssertEqual(selection.rows.map(\.id), [pinned.id])
    let completed = try await model.closeReviewed(selection.rows, roots: selection.roots)
    XCTAssertEqual(completed, [pinned.id])
    XCTAssertEqual(try f.store.item(id: hidden.id), hidden)
    model.selectedLens = .sessions
    await model.checkReadyClaims()
    XCTAssertEqual(view.readyReviewSelection.rows.map(\.id), [hidden.id], "Pinned-only applies to the theme lens")
  }

  func testCachedReviewCanOpenDuringRecheckAndWithdrawsIneligibleRows() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let api = ControlledReviewMerge(try evidence(f))
    let item = try owner(f)
    let model = model(f, api: api)
    await model.refresh()
    model.selectAttention(.readyToClose)
    await model.checkReadyClaims()
    let preferences = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("review-refresh").path))
    let content = activityView(model: model, preferences: preferences)
    await api.set(nil)
    await api.holdNext()
    let recheck = Task { await model.checkReadyClaims() }
    try await awaitHeld(api)
    XCTAssertTrue(model.checkingClaims)
    XCTAssertEqual(content.readyReviewSelection.rows.map(\.id), [item.id])
    model.searchText = "merged"
    XCTAssertEqual(model.visibleItems.map(\.id), [item.id])
    _ = try f.store.update(id: item.id, summary: "Session resumed work")
    await model.refresh()
    XCTAssertTrue(content.readyReviewSelection.rows.isEmpty, "An edited claim must lose its cached eligibility immediately")
    await api.release()
    await recheck.value
    XCTAssertTrue(model.claimReview.rows.isEmpty)
    XCTAssertTrue(try f.store.item(id: item.id).status.isOpen)
  }

  func testReviewedCleanupScopeRestrictsEachEligibleTargetIndependently() throws {
    let fixture = try MailboxFixture()
    let link = try XCTUnwrap(GitHubPullLink(url))
    func row(_ name: String, theme: String = "Theme", repository: String = "/repo", branch: String = "é", checkout: String = "/wt") throws
      -> ReviewedClaim
    {
      let item = try registerWork(
        in: fixture.store, sessionID: name, theme: theme, repositoryPath: repository, branch: branch, worktreePath: checkout)
      return ReviewedClaim(item: item, link: link, mergedHead: name, localHead: name)
    }
    let first = try row("first")
    let otherTheme = try row("other-theme", theme: "Other")
    let otherRepo = try row("other-repo", repository: "/other")
    let otherBranch = try row("other-branch", branch: "e\u{301}")
    let otherCheckout = try row("other-checkout", checkout: "/other-wt")
    let rows = [first, otherTheme, otherRepo, otherBranch, otherCheckout]
    let review = ClaimReviewSelection(rows: rows, roots: [])
    let firstTarget = CleanupTarget(repositoryPath: "/repo", branch: "é", worktreePath: "/wt", reviewedHead: "first")
    let themeTarget = CleanupTarget(repositoryPath: "/repo", branch: "é", worktreePath: "/wt", reviewedHead: "other-theme")
    let repoTarget = CleanupTarget(repositoryPath: "/other", branch: "é", worktreePath: "/wt", reviewedHead: "other-repo")
    let branchTarget = CleanupTarget(repositoryPath: "/repo", branch: "e\u{301}", worktreePath: "/wt", reviewedHead: "other-branch")
    let checkoutTarget = CleanupTarget(repositoryPath: "/repo", branch: "é", worktreePath: "/other-wt", reviewedHead: "other-checkout")
    XCTAssertEqual(review.cleanupScope(for: [first.id]), .reviewedClaims([firstTarget]))
    XCTAssertEqual(review.restricting(.theme("Theme")), .reviewedClaims([firstTarget, repoTarget, branchTarget, checkoutTarget]))
    XCTAssertEqual(review.restricting(.repository("/repo")), .reviewedClaims([firstTarget, themeTarget, branchTarget, checkoutTarget]))
    XCTAssertEqual(
      review.restricting(.entry(repository: "/repo", branch: "é", worktreePath: "/wt")), .reviewedClaims([firstTarget, themeTarget]))
    XCTAssertEqual(
      review.restricting(.merged([CleanupTarget(repositoryPath: "/repo", branch: "é", worktreePath: "/wt")], in: "a")),
      .reviewedClaims([firstTarget, themeTarget]))
  }

  func testReviewedCleanupPreviewsOnlyChosenLocalResourcesAndKeepsClaimsOpen() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let api = ControlledReviewMerge(try evidence(f))
    try f.addCheckout()
    let claim = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path, pullRequestURL: url)
    try runGit(["branch", "other-feature"], at: f.repository)
    let other = try owner(f, session: "other-session", branch: "other-feature")
    let model = model(f, api: api)
    await model.refresh()
    model.selectAttention(.readyToClose)
    await model.checkReadyClaims()
    let row = try XCTUnwrap(model.readyClaim(claim))
    let absent = ReviewedClaim(item: other, link: row.link, mergedHead: row.mergedHead, localHead: nil)
    let review = ClaimReviewSelection(rows: [row, absent], roots: model.workspaces)
    XCTAssertNil(review.cleanupScope(for: []))
    XCTAssertNil(review.cleanupScope(for: [absent.id]))
    let scope = try XCTUnwrap(review.cleanupScope(for: [row.id, absent.id]))
    XCTAssertEqual(review.restricting(.theme(row.item.theme)), scope)
    XCTAssertEqual(review.restricting(.repository(claim.repositoryPath)), scope)
    XCTAssertEqual(review.restricting(.entry(repository: other.repositoryPath, branch: other.branch)), .reviewedClaims([]))
    model.cleanup.show(scope)
    try await waitUntil { !model.cleanup.isPreparing }
    XCTAssertNil(model.cleanup.error)
    XCTAssertEqual(Set(model.cleanup.candidates.map(\.kind)), [.branch, .worktree])
    XCTAssertTrue(model.cleanup.candidates.allSatisfy { $0.branch == claim.branch && $0.canSelect })
    XCTAssertTrue(try f.branchExists(), "Preview cannot remove anything.")
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
    let revision = model.claimReviewRevision
    model.cleanup.execute(ids: Set(model.cleanup.candidates.map(\.id)))
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true, true])
    XCTAssertFalse(try f.branchExists())
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertTrue(try f.branchExists(other.branch))
    XCTAssertTrue(try f.store.item(id: claim.id).status.isOpen)
    XCTAssertGreaterThan(model.claimReviewRevision, revision)
    await model.checkReadyClaims()
    let refreshed = try XCTUnwrap(model.readyClaim(claim))
    XCTAssertNil(refreshed.localHead)
    await model.cancelActions()
  }

  func testReviewPublicationRejectsSupersededCancelledAndChangedGrantResults() async throws {
    for obstacle in ["superseded", "cancelled", "grant"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      let api = ControlledReviewMerge(try evidence(f), heldCall: 1)
      let item = try owner(f)
      let model = model(f, api: api)
      await model.refresh()
      let first = Task { await model.checkReadyClaims() }
      try await awaitHeld(api)
      switch obstacle {
      case "superseded":
        await api.set(nil)
        await model.checkReadyClaims()
      case "cancelled": first.cancel()
      default:
        try f.store.removeWorkspace(id: f.workspace.id)
        await model.refresh()
      }
      await api.release()
      await first.value
      XCTAssertNil(model.readyClaim(item), obstacle)
      XCTAssertTrue(model.claimReview.rows.isEmpty, obstacle)
      XCTAssertFalse(model.checkingClaims, obstacle)
    }
  }

  func testClaimsAreCheckedAgainOnARescanAndPeriodicallyOnlyInReadyFilter() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let date = TestDateProvider(fixtureRuntime.now())
    let api = ControlledReviewMerge(try evidence(f))
    _ = try owner(f)
    let model = model(f, api: api, runtime: fixtureRuntime.replacingNow({ date() }))
    await model.refresh()
    model.selectAttention(.readyToClose)
    await model.checkReadyClaims()
    let initial = model.claimReviewRevision
    date.set(date().addingTimeInterval(299))
    await model.refresh()
    XCTAssertEqual(model.claimReviewRevision, initial)
    date.set(date().addingTimeInterval(1))
    await model.refresh()
    XCTAssertEqual(model.claimReviewRevision, initial + 1)
    await model.checkReadyClaims()
    let scanned = model.scanRevision
    model.reloadScan()
    XCTAssertEqual(model.claimReviewRevision, initial + 2)
    try await waitUntil { model.scanRevision == scanned + 1 }
    await model.checkReadyClaims()
    model.selectAttention(nil)
    date.set(date().addingTimeInterval(600))
    await model.refresh()
    XCTAssertEqual(model.claimReviewRevision, initial + 2)
  }

  func testReadyFilterActuallySuppressesAnOtherwiseVisibleDiscovery() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let discovery = DiscoveredWork(
      workspaceID: f.workspace.id, repositoryPath: f.repository.path, repositoryName: "repo", branch: "unclaimed",
      lastCommitSubject: "Work", lastCommitAt: fixtureRuntime.now())
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: ClaimReviewDiscovery(item: discovery),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
    XCTAssertEqual(model.visibleDiscoveries.map(\.id), [discovery.id])
    model.selectAttention(.readyToClose)
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
  }

  func testPositivelyAbsentBranchCompletesThroughModelWithoutDeletingHistory() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let merged = try evidence(f)
    let api = ControlledReviewMerge(VerifiedMerge(branch: "removed", head: merged.head, mergedAt: merged.mergedAt))
    let item = try owner(f, branch: "removed")
    let model = model(f, api: api)
    await model.refresh()
    await model.checkReadyClaims()
    let row = try XCTUnwrap(model.readyClaim(item))
    XCTAssertNil(row.localHead)
    let completed = try await model.closeReviewed([row], roots: [f.workspace])
    XCTAssertEqual(completed, [item.id])
    XCTAssertEqual(try f.store.item(id: item.id).status, .completed)
    XCTAssertEqual(try f.store.item(id: item.id).heartbeatAt, item.heartbeatAt)
    XCTAssertTrue(try f.branchExists(), "Unrelated local refs remain intact")
  }

  func testIssuesRetainClaimSpecificLocalGitHubAndRateLimitReasons() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    _ = try evidence(f)
    let a = try owner(f, session: "a")
    var b = try owner(f, session: "b")
    b.pullRequestURL = "https://github.com/org/repo/pull/13"
    let other = try MaintenanceFixture()
    defer { other.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/another/repo.git"], at: other.repository)
    var otherItem = try owner(other, session: "c")
    otherItem.pullRequestURL = "https://github.com/another/repo/pull/14"
    let c = otherItem
    let requests = TestDateProvider(Date(timeIntervalSince1970: 0))
    let api = ClaimReviewService { link in
      requests.set(requests().addingTimeInterval(1))
      XCTAssertNotEqual(link.number, 13, "An owner-wide limit suppresses a different PR for that owner")
      if link.owner == "org" { throw GitHubRateLimit() }
      return VerifiedMerge(branch: c.branch, head: try XCTUnwrap(try other.preview().first?.head), mergedAt: .distantFuture)
    }
    let report = try await api.check(
      items: [a, b, c], workspaces: [f.workspace, other.workspace], maintenance: LocalGitMaintenance(runtime: fixtureRuntime))
    XCTAssertEqual(requests().timeIntervalSince1970, 2)
    XCTAssertEqual(report.issues[a.id], GitHubRateLimit().localizedDescription)
    XCTAssertEqual(report.issues[b.id], GitHubRateLimit().localizedDescription)
    XCTAssertNotNil(report.rows[c.id], "Another owner's request remains eligible")
    try f.addCheckout()
    try Data("dirty".utf8).write(to: f.checkout.appendingPathComponent("local"))
    let local = try await api.check(items: [a], workspaces: [f.workspace], maintenance: LocalGitMaintenance(runtime: fixtureRuntime))
    XCTAssertTrue(local.issues[a.id]?.contains("local work") == true)
  }

  func testFailedReviewPublishesReasonAndRecoversOnRetry() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let merged = try evidence(f)
    let item = try owner(f)
    let available = TestDateProvider(.distantPast)
    let service = ClaimReviewService { _ in
      if available() == .distantPast { throw GitHubRateLimit() }
      return merged
    }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      reviewService: service)
    await model.refresh()
    await model.checkReadyClaims()
    XCTAssertFalse(model.checkingClaims)
    XCTAssertNil(model.readyClaim(item))
    XCTAssertEqual(model.claimReview.issues[item.id], GitHubRateLimit().localizedDescription)
    available.set(.distantFuture)
    await model.checkReadyClaims()
    XCTAssertFalse(model.checkingClaims)
    XCTAssertNotNil(model.readyClaim(item))
    XCTAssertTrue(model.claimReview.issues.isEmpty)
    XCTAssertEqual(try f.store.item(id: item.id), item)
  }

  func testDurableCompletionUsesByteIdentityButIgnoresInferredPresentation() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let item = try registerWork(
      in: f.store, sessionID: "é", harness: "é", repositoryPath: f.repository.appendingPathComponent("café").path, branch: "é",
      worktreePath: f.checkout.appendingPathComponent("café").path)
    let link = try XCTUnwrap(GitHubPullLink(url))
    for field in ["session", "branch", "harness", "repository", "checkout"] {
      var previous = item
      switch field {
      case "session": previous.sessionID = "e\u{301}"
      case "branch": previous.branch = "e\u{301}"
      case "harness": previous.harness = "e\u{301}"
      case "repository":
        previous.repositoryPath = item.repositoryPath.precomposedStringWithCanonicalMapping
        if previous.repositoryPath.utf8.elementsEqual(item.repositoryPath.utf8) {
          previous.repositoryPath = item.repositoryPath.decomposedStringWithCanonicalMapping
        }
      default:
        previous.worktreePath = item.worktreePath?.precomposedStringWithCanonicalMapping
        if previous.worktreePath.map({ Data($0.utf8) }) == item.worktreePath.map({ Data($0.utf8) }) {
          previous.worktreePath = item.worktreePath?.decomposedStringWithCanonicalMapping
        }
      }
      XCTAssertEqual(previous, item, "Fixture isolates String's canonical equivalence")
      XCTAssertFalse(previous.matchesReviewedClaim(item), field)
      XCTAssertNotEqual(
        ClaimCheckKey(workspace: nil, scanBasis: ScanBasis([]), revision: 0, claims: [previous]),
        ClaimCheckKey(workspace: nil, scanBasis: ScanBasis([]), revision: 0, claims: [item]), field)
      let row = ReviewedClaim(item: previous, link: link, mergedHead: "unused", localHead: nil)
      XCTAssertTrue(try f.store.completeReviewedClaims([row], workspaces: [f.workspace]).isEmpty, field)
      XCTAssertEqual(try f.store.item(id: item.id).status, item.status)
    }
    var presentation = item
    presentation.sessionTitle = "Inferred title"
    presentation.observedActivityAt = fixtureRuntime.now()
    XCTAssertEqual(
      ClaimCheckKey(workspace: nil, scanBasis: ScanBasis([]), revision: 0, claims: [presentation]),
      ClaimCheckKey(workspace: nil, scanBasis: ScanBasis([]), revision: 0, claims: [item]))
    let row = ReviewedClaim(item: presentation, link: link, mergedHead: "unused", localHead: nil)
    XCTAssertEqual(try f.store.completeReviewedClaims([row], workspaces: [f.workspace]), [item.id])
  }

  func testCompletionSkipsDisappearedAndAlreadyClosedClaims() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let missing = try owner(f, session: "missing")
    let closed = try owner(f, session: "closed")
    let link = try XCTUnwrap(GitHubPullLink(url))
    try runSQLite(databaseURL: f.store.databaseURL, sql: "DELETE FROM work_items WHERE id = '\(missing.id)'")
    let current = try f.store.update(id: closed.id, status: .abandoned)
    let rows = [missing, closed, current].map { ReviewedClaim(item: $0, link: link, mergedHead: "unused", localHead: nil) }
    XCTAssertTrue(try f.store.completeReviewedClaims(rows, workspaces: [f.workspace]).isEmpty)
    XCTAssertEqual(try f.store.item(id: closed.id), current)
    XCTAssertFalse(try f.store.list().contains { $0.id == missing.id })
  }

  func testCancellationDuringBatchRollsBackEarlierCompletion() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let items = try ["one", "two", "three"].map { try owner(f, session: $0) }
    let reads = TestDateProvider(.distantPast)
    let link = try XCTUnwrap(GitHubPullLink(url))
    let rows = items.map { ReviewedClaim(item: $0, link: link, mergedHead: "unused", localHead: nil) }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: f.store.databaseURL,
      testHooks: LogbookStoreTestHooks(beforeReadStep: { _, kind in
        if kind == .item {
          if reads() != .distantPast { withUnsafeCurrentTask { $0?.cancel() } }
          reads.set(.distantFuture)
        }
      }))
    let task = Task.detached { try store.completeReviewedClaims(rows, workspaces: [f.workspace]) }
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch is CancellationError {} catch { XCTFail("\(error)") }
    for item in items { XCTAssertEqual(try f.store.item(id: item.id), item) }
  }
}
