import Foundation
import XCTest

@testable import LogbookCore

final class WholeClaimEligibilityTests: XCTestCase {
  func testPublicMergeKeepsSameIDMalformedRepositoryWithAuthorizedWorktreeUnchanged() throws {
    let fixture = try NativeOwnershipFixture(prefix: "SameIDWholeClaimEligibility")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000_000_000) }),
      databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let workspace = try store.addWorkspace(path: fixture.directory.path)
    let registered = try registerWork(
      in: store, sessionID: "owner", harness: "codex", theme: "Literal\0theme", repositoryPath: repository.path, branch: "main",
      summary: "Literal\0summary", worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .open,
      checkStatus: .passing)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        UPDATE work_items SET repository_name = 'Literal' || char(0) || 'name', status = 'waiting',
          created_at = 1.125, updated_at = 2.25, heartbeat_at = 3.375, harness_activity_at = 4.5
        WHERE id = '\(registered.id)';
        """)
    let owned = try store.item(id: registered.id)
    let activityAt = Date(timeIntervalSince1970: 2_000_000_100)
    let transcript = DetectedHarnessActivity(
      sessionID: owned.sessionID, harness: owned.harness, workingDirectory: repository.path, branch: owned.branch, activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: repository.path, branch: owned.branch, activityAt: activityAt))
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for (kind, path) in [("Relative", "relative-repository"), ("NUL", repository.path + "\0suffix")] {
      var malformed = owned
      malformed.repositoryPath = path
      malformed.observedActivityAt = Date(timeIntervalSince1970: 5.625)
      let actual = ActivityReconciler().merge(
        items: [malformed, owned], discoveries: [], harnessActivity: [transcript], workspaces: [workspace], evaluatedAt: activityAt)
      XCTAssertEqual(actual.count, 2)
      XCTAssertEqual(
        try encoder.encode(actual[0]), try encoder.encode(malformed),
        "\(kind) repository with same ID and harness must preserve the whole malformed item")
      var expected = owned
      expected.observedActivityAt = activityAt
      XCTAssertEqual(try encoder.encode(actual[1]), try encoder.encode(expected), "Only the eligible owner receives transcript activity")
      XCTAssertEqual(
        try encoder.encode(store.item(id: owned.id)), try encoder.encode(owned), "All durable metadata and clocks remain unchanged")
    }
  }

  func testPublicReconcilerKeepsSameIDRowFromDifferentHarnessUnchanged() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let repository = fixture.url.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.url.appendingPathComponent("claims.sqlite3"))
    let workspace = try store.addWorkspace(path: fixture.url.path)
    let owned = try registerWork(in: store, sessionID: "owner", harness: "codex", repositoryPath: repository.path, branch: "main")
    var other = owned
    other.harness = "claude-code"
    other.summary = "Other\0literal metadata"
    other.theme = "Other theme"
    let activityAt = owned.heartbeatAt.addingTimeInterval(100)
    let transcript = DetectedHarnessActivity(
      sessionID: owned.sessionID, harness: "codex", workingDirectory: repository.path, branch: owned.branch, activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: repository.path, branch: owned.branch, activityAt: activityAt))
    let actual = ActivityReconciler().merge(
      items: [other, owned], discoveries: [], harnessActivity: [transcript], workspaces: [workspace], evaluatedAt: activityAt)
    var expected = owned
    expected.observedActivityAt = activityAt
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    XCTAssertEqual(
      try encoder.encode(actual), try encoder.encode([other, expected]), "Public arrays may contain same-ID rows across harnesses")
    XCTAssertEqual(try encoder.encode(store.item(id: owned.id)), try encoder.encode(owned))
  }

  func testDifferentHarnessAtSameCheckoutDoesNotMakeInferredFallbackAmbiguous() throws {
    try assertDifferentHarnessDoesNotSuppressFallback(sameCheckout: true)
  }

  func testDifferentHarnessOwnedElsewhereDoesNotExcludeObservingSessionFallback() throws {
    try assertDifferentHarnessDoesNotSuppressFallback(sameCheckout: false)
  }

  private func assertDifferentHarnessDoesNotSuppressFallback(sameCheckout: Bool) throws {
    let fixture = try makeFixture(nativeGit: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let valid = try registerWork(
      in: fixture.store, sessionID: "eligible", harness: "codex", repositoryPath: fixture.repository.path, branch: "main",
      worktreePath: fixture.repository.path)
    let other = try registerWork(
      in: fixture.store, sessionID: sameCheckout ? "other-harness" : "observer", harness: "claude-code",
      repositoryPath: sameCheckout ? fixture.repository.path : fixture.other.path, branch: "main")
    let activityAt = Date(timeIntervalSince1970: 2_000_000_100)
    let transcript = DetectedHarnessActivity(
      sessionID: "observer", harness: "codex", workingDirectory: fixture.repository.path, branch: "main", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: fixture.repository.path, branch: "main", activityAt: activityAt))
    let reconciler = ActivityReconciler()
    let merged = reconciler.merge(
      items: [valid, other], discoveries: [], harnessActivity: [transcript], workspaces: [fixture.workspace],
      evaluatedAt: activityAt.addingTimeInterval(1))
    var expected = valid
    expected.observedActivityAt = activityAt
    XCTAssertEqual(
      merged, [expected, other],
      sameCheckout
        ? "Different harness must not make the eligible fallback candidate ambiguous"
        : "Different harness ownership must not exclude fallback")
    var sameHarness = other
    sameHarness.harness = "codex"
    XCTAssertEqual(
      reconciler.merge(
        items: [valid, sameHarness], discoveries: [], harnessActivity: [transcript], workspaces: [fixture.workspace],
        evaluatedAt: activityAt.addingTimeInterval(1)), [valid, sameHarness],
      "The same-harness control must still suppress ambiguous candidates or exclude an observer owning different work")
    XCTAssertEqual(try fixture.store.item(id: valid.id), valid, "Fallback clock and all other fields must remain unchanged in durable rows")
    XCTAssertEqual(try fixture.store.item(id: other.id), other)
  }

  func testEligibilityChecksEachRepositoryAndOptionalWorktreeClauseIndependently() throws {
    let fixture = try makeFixture(nativeGit: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let valid = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "main")
    let cases: [(repository: String, worktree: String?, eligible: Bool)] = [
      (fixture.repository.path, nil, true), (fixture.repository.path, fixture.repository.path, true),
      ("relative", fixture.repository.path, false), (fixture.repository.path + "\0suffix", fixture.repository.path, false),
      (fixture.repository.path, "relative", false), (fixture.repository.path, fixture.repository.path + "\0suffix", false),
    ]
    for paths in cases {
      var item = valid
      item.repositoryPath = paths.repository
      item.worktreePath = paths.worktree
      XCTAssertEqual(
        item.hasEligiblePaths, paths.eligible,
        "Repository \(paths.repository.debugDescription), worktree \(String(describing: paths.worktree))")
    }
  }

  func testMalformedRepositoryWithAuthorizedWorktreeNeverMatchesOrReceivesGitProjection() throws {
    for nulRepository in [false, true] {
      let fixture = try makeFixture(nativeGit: false)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let inert = try makeInertClaim(in: fixture.store, repository: fixture.repository, nulRepository: nulRepository)
      let valid = try registerWork(
        in: fixture.store, sessionID: "valid", repositoryPath: fixture.repository.path, branch: "main",
        worktreePath: fixture.repository.path)
      let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
      let discovery = DiscoveredWork(
        workspaceID: fixture.workspace.id, repositoryPath: fixture.repository.path, repositoryName: "repo", branch: "main",
        worktreePath: fixture.repository.path, lastCommitSubject: "Fixture", workingTreeActivityAt: activityAt)
      let reconciler = ActivityReconciler()
      XCTAssertFalse(reconciler.claimMatches(inert, discovery: discovery))
      XCTAssertTrue(reconciler.claimMatches(valid, discovery: discovery))
      let merged = reconciler.merge(
        items: [inert, valid], discoveries: [discovery], harnessActivity: [], workspaces: [fixture.workspace], evaluatedAt: activityAt)
      XCTAssertEqual(merged[0], inert, "Every inert metadata and activity field must survive Git projection")
      var projected = valid
      projected.observedActivityAt = activityAt
      XCTAssertEqual(merged[1], projected)
      XCTAssertEqual(try fixture.store.item(id: inert.id), inert)
      XCTAssertEqual(try fixture.store.item(id: valid.id), valid, "Inferred activity must stay out of durable rows")
    }
  }

  func testHistoricalCandidatesAndOwnershipExcludeWholeMalformedClaimsWithoutSuppressingEligibleFallback() throws {
    for nulRepository in [false, true] {
      let fixture = try makeFixture(nativeGit: false)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let inert = try makeInertClaim(in: fixture.store, repository: fixture.repository, nulRepository: nulRepository)
      let valid = try registerWork(
        in: fixture.store, sessionID: "valid", repositoryPath: fixture.repository.path, branch: "main",
        worktreePath: fixture.repository.path)
      let second = try registerWork(
        in: fixture.store, sessionID: "second", repositoryPath: fixture.other.path, branch: "main", worktreePath: fixture.repository.path)
      var inertElsewhere = inert
      inertElsewhere.worktreePath = fixture.other.path
      var sameOwner = second
      sameOwner.sessionID = valid.sessionID
      var eligibleElsewhere = second
      eligibleElsewhere.sessionID = "observer"
      eligibleElsewhere.worktreePath = fixture.other.path
      let cases: [(items: [WorkItem], observer: String, credited: String?)] = [
        ([inert], "inert", nil), ([inert], "unknown", nil), ([inert, valid], "inert", valid.id), ([inert, valid], "unknown", valid.id),
        ([inertElsewhere, valid], "inert", valid.id), ([inert, valid, second], "valid", valid.id),
        ([inert, valid, second], "unknown", nil), ([inert, valid, sameOwner], "valid", nil),
        ([inert, valid, eligibleElsewhere], "observer", nil),
      ]
      let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
      for scenario in cases {
        let transcript = DetectedHarnessActivity(
          sessionID: scenario.observer, harness: "codex", workingDirectory: fixture.repository.path, branch: "main", activityAt: activityAt,
          verifiedCheckout: verifiedCheckout(path: fixture.repository.path, branch: "main", activityAt: activityAt))
        let merged = ActivityReconciler().merge(
          items: scenario.items, discoveries: [], harnessActivity: [transcript], workspaces: [fixture.workspace], evaluatedAt: activityAt)
        for (original, actual) in zip(scenario.items, merged) {
          var expected = original
          if original.id == scenario.credited { expected.observedActivityAt = activityAt }
          XCTAssertEqual(actual, expected, "Observer \(scenario.observer); every other metadata/activity field must remain literal")
        }
      }
      for original in [inert, valid, second] { XCTAssertEqual(try fixture.store.item(id: original.id), original) }
    }
  }

  func testNativeHookNeitherUpdatesNorAdoptsMalformedRepositoryWithAuthorizedWorktree() throws {
    for nulRepository in [false, true] {
      let fixture = try makeFixture(nativeGit: true)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let store = fixture.store
      let inert = try makeInertClaim(in: store, repository: fixture.repository, nulRepository: nulRepository)
      let inertElsewhere = try makeInertClaim(in: store, repository: fixture.other, nulRepository: nulRepository)
      XCTAssertTrue(try store.observeActivity(sessionID: "inert", harness: "codex", workingDirectory: fixture.repository.path).isEmpty)
      XCTAssertTrue(
        try store.observeActivity(
          sessionID: "unknown", harness: "codex", workingDirectory: fixture.repository.path, fallbackSessionID: "inert"
        ).isEmpty)
      XCTAssertEqual(try store.item(id: inert.id), inert)
      let valid = try registerWork(
        in: store, sessionID: "valid", repositoryPath: fixture.repository.path, branch: "main", worktreePath: fixture.repository.path)
      XCTAssertTrue(
        try store.observeActivity(
          sessionID: "unknown", harness: "codex", workingDirectory: fixture.repository.path, fallbackSessionID: "wrong"
        ).isEmpty)
      XCTAssertEqual(try store.item(id: valid.id), valid)
      let otherOwner = try registerWork(in: store, sessionID: "observer", repositoryPath: fixture.other.path, branch: "main")
      XCTAssertTrue(
        try store.observeActivity(
          sessionID: "observer", harness: "codex", workingDirectory: fixture.repository.path, fallbackSessionID: "valid"
        ).isEmpty)
      XCTAssertEqual(try store.item(id: otherOwner.id), otherOwner)
      XCTAssertEqual(try store.item(id: valid.id), valid)
      let adopted = try store.observeActivity(
        sessionID: "inert", harness: "codex", workingDirectory: fixture.repository.path, fallbackSessionID: "valid")
      var expected = valid
      expected.sessionID = "inert"
      expected.harnessActivityAt = Date(timeIntervalSince1970: 2_000_000_000)
      XCTAssertEqual(adopted, [expected], "Inert candidate and ownership rows must not suppress eligible adoption")
      XCTAssertEqual(try store.observeActivity(sessionID: "inert", harness: "codex", workingDirectory: fixture.repository.path), [expected])
      let second = try registerWork(
        in: store, sessionID: "second", repositoryPath: fixture.other.path, branch: "main", worktreePath: fixture.repository.path)
      XCTAssertTrue(
        try store.observeActivity(
          sessionID: "unknown", harness: "codex", workingDirectory: fixture.repository.path, fallbackSessionID: "inert"
        ).isEmpty)
      XCTAssertEqual(
        try store.observeActivity(sessionID: "inert", harness: "codex", workingDirectory: fixture.repository.path), [expected],
        "Explicit eligible identity must still win over another owner")
      _ = try store.handoff(id: second.id, toSessionID: "inert", harness: "codex")
      let ambiguousBefore = try store.list()
      XCTAssertTrue(try store.observeActivity(sessionID: "inert", harness: "codex", workingDirectory: fixture.repository.path).isEmpty)
      XCTAssertEqual(try store.list(), ambiguousBefore, "Ambiguous explicit identity must leave every durable field unchanged")
      XCTAssertEqual(try store.item(id: inert.id), inert)
      XCTAssertEqual(try store.item(id: inertElsewhere.id), inertElsewhere)
      XCTAssertEqual(Array(try store.item(id: inert.id).repositoryPath.utf8), Array(inert.repositoryPath.utf8))
    }
  }

  private func makeFixture(nativeGit: Bool) throws -> (
    store: LogbookStore, directory: URL, repository: URL, other: URL, workspace: WorkspaceRoot
  ) {
    let temporary = try makeTemporaryDirectory(prefix: "WholeClaimEligibility")
    let directory = URL(fileURLWithPath: canonicalPath(temporary))
    let repository = directory.appendingPathComponent("repo")
    let other = directory.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    if nativeGit { try initializeRepository(at: repository) }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000_000_000) }),
      databaseURL: directory.appendingPathComponent("owned.sqlite3"))
    let workspace = try store.addWorkspace(path: directory.path)
    return (store, directory, repository, other, workspace)
  }

  private func makeInertClaim(in store: LogbookStore, repository: URL, nulRepository: Bool) throws -> WorkItem {
    let registered = try registerWork(
      in: store, sessionID: "inert", theme: "Literal\0theme", repositoryPath: repository.path, branch: "main", summary: "Literal\0summary",
      worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .open, checkStatus: .passing)
    let literal = nulRepository ? repository.path + "\0suffix" : "relative-repository"
    let bytes = literal.utf8.map { String(format: "%02X", $0) }.joined()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        UPDATE work_items SET repository_path = CAST(X'\(bytes)' AS TEXT), repository_name = 'Literal' || char(0) || 'name',
          status = 'waiting', created_at = 1.125, updated_at = 2.25, heartbeat_at = 3.375, harness_activity_at = 4.5
        WHERE id = '\(registered.id)';
        """)
    let inert = try store.item(id: registered.id)
    XCTAssertEqual(Array(inert.repositoryPath.utf8), Array(literal.utf8))
    XCTAssertEqual(inert.worktreePath, repository.path)
    return inert
  }
}
