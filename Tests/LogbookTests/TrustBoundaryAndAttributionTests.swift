import Foundation
import XCTest

@testable import LogbookCore

final class TrustBoundaryAndAttributionTests: XCTestCase {
  func testRelativeCallerInsideSelectedDirectoryNeverStartsResolution() throws { try assertRelativePathIsUnselected(.caller) }

  func testRelativeLexicalGrantInsideSelectedDirectoryNeverStartsResolution() throws { try assertRelativePathIsUnselected(.lexicalGrant) }

  func testRelativeCanonicalGrantInsideSelectedDirectoryNeverStartsResolution() throws {
    try assertRelativePathIsUnselected(.canonicalGrant)
  }

  private enum RelativePathField { case caller, lexicalGrant, canonicalGrant }

  private func assertRelativePathIsUnselected(_ field: RelativePathField) throws {
    let fixture = try NativeOwnershipFixture(prefix: "RelativeSelectedPath")
    defer { fixture.clean() }
    let root = fixture.owned.url.path
    let currentDirectory = FileManager.default.currentDirectoryPath
    let relative =
      String(repeating: "../", count: currentDirectory.utf8.split(separator: 0x2F).count)
      + String(decoding: root.utf8.dropFirst(), as: UTF8.self)
    XCTAssertEqual(URL(fileURLWithPath: relative).standardizedFileURL.path, root, "Relative spelling must normalize inside the owned root")
    XCTAssertEqual(FileManager.default.currentDirectoryPath, currentDirectory)
    let caller = field == .caller ? relative : root
    let grant = WorkspacePathGrant(
      lexicalPath: field == .lexicalGrant ? relative : root, canonicalRoot: field == .canonicalGrant ? relative : root)
    let message = "Relative \(field) must not start native resolution"
    let actual = workspacePathResolution(caller, grants: [grant]) { _ in XCTAssert(false, message) }
    XCTAssertEqual(Array(actual.path.utf8), Array(caller.utf8), "Relative \(field) must retain exact literal metadata")
    XCTAssertEqual(actual.authorization, .noMatchingGrant, "Relative \(field) must match no grant")
    XCTAssertNil(actual.authorizedRoot)
    let allowed = expectation(description: "Absolute control must start native resolution")
    allowed.assertForOverFulfill = true
    let control = workspacePathResolution(root, grants: [WorkspacePathGrant(lexicalPath: root, canonicalRoot: root)]) { path in
      XCTAssertEqual(path, root)
      allowed.fulfill()
    }
    wait(for: [allowed], timeout: 0)
    XCTAssertEqual(control.path, canonicalPath(fixture.owned.url))
    XCTAssertEqual(control.authorizedRoot, root)
    XCTAssertEqual(control.authorization, .inside)
    XCTAssertEqual(FileManager.default.currentDirectoryPath, currentDirectory)
  }

  func testOlderAuthorizedGitAndTranscriptEvidenceCannotRegressExistingProjection() throws {
    let fixture = try NativeOwnershipFixture(prefix: "MonotonicProjection")
    defer { fixture.clean() }
    let repository = fixture.owned.url.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), databaseURL: fixture.owned.url.appendingPathComponent("claims.sqlite3"))
    let workspace = try store.addWorkspace(path: fixture.owned.url.path)
    let registered = try registerWork(
      in: store, sessionID: "owner", theme: "Literal\0theme", repositoryPath: repository.path, branch: "feature",
      summary: "Literal\0summary", worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .open,
      checkStatus: .passing)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        UPDATE work_items SET status = 'waiting', created_at = 1.125, updated_at = 2.25,
          heartbeat_at = 3.375, harness_activity_at = 4.5 WHERE id = '\(registered.id)';
        """)
    let durable = try store.item(id: registered.id)
    var projected = durable
    projected.observedActivityAt = evaluatedAt.addingTimeInterval(-100)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for source in ["Git", "Transcript"] {
      for (offset, advances) in [(-200.0, false), (-50.0, true)] {
        let activityAt = evaluatedAt.addingTimeInterval(offset)
        let discovery = DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature",
          worktreePath: repository.path, lastCommitSubject: "Work", lastCommitAt: activityAt)
        let transcript = DetectedHarnessActivity(
          sessionID: durable.sessionID, harness: durable.harness, workingDirectory: repository.path, branch: durable.branch,
          activityAt: activityAt, verifiedCheckout: verifiedCheckout(path: repository.path, branch: durable.branch, activityAt: activityAt))
        let discoveries = source == "Git" ? [discovery] : []
        let transcripts = source == "Transcript" ? [transcript] : []
        let reconciler = ActivityReconciler()
        let control = reconciler.merge(
          items: [durable], discoveries: discoveries, harnessActivity: transcripts, workspaces: [workspace], evaluatedAt: evaluatedAt)[0]
        XCTAssertEqual(control.observedActivityAt, activityAt, "\(source) evidence must be otherwise valid and authorized")
        let actual = reconciler.merge(
          items: [projected], discoveries: discoveries, harnessActivity: transcripts, workspaces: [workspace], evaluatedAt: evaluatedAt)[0]
        var expected = projected
        if advances { expected.observedActivityAt = activityAt }
        XCTAssertEqual(
          try encoder.encode(actual), try encoder.encode(expected),
          advances ? "Newer \(source) evidence must advance projection only" : "Older \(source) evidence must preserve complete projection")
        XCTAssertEqual(
          try encoder.encode(store.item(id: durable.id)), try encoder.encode(durable), "Every durable field and clock must remain unchanged"
        )
      }
    }
  }

  func testFutureAndNonfiniteGitDatesDoNotOverrideValidDirtyActivityOrRefreshStaleClaim() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: directory.path)
    var claim = try registerWork(in: store, repositoryPath: repository.path, branch: "feature")
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    claim.heartbeatAt = evaluatedAt.addingTimeInterval(-3 * 24 * 60 * 60)
    let dirtyAt = evaluatedAt.addingTimeInterval(-30)
    let negativeInfinityOnly = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature", lastCommitSubject: "Invalid",
      lastCommitAt: Date(timeIntervalSince1970: -.infinity))
    XCTAssertNil(
      negativeInfinityOnly.detectedActivityAt(noLaterThan: evaluatedAt), "Negative-infinity-only activity must be rejected directly")
    for rejectedAt in [evaluatedAt.addingTimeInterval(1), Date(timeIntervalSince1970: .infinity)] {
      let discovery = DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature", lastCommitSubject: "Future",
        lastCommitAt: rejectedAt, workingTreeActivityAt: dirtyAt, isDirty: true)
      XCTAssertEqual(discovery.lastCommitAt, rejectedAt)
      XCTAssertEqual(discovery.detectedActivityAt(noLaterThan: evaluatedAt), dirtyAt)
      let withDirty = ActivityReconciler().merge(
        items: [claim], discoveries: [discovery], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)[0]
      XCTAssertEqual(withDirty.observedActivityAt, dirtyAt)
      XCTAssertEqual(withDirty.activityState(at: evaluatedAt), .drifted)

      let futureOnly = DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature", lastCommitSubject: "Future",
        lastCommitAt: rejectedAt)
      let unchanged = ActivityReconciler().merge(
        items: [claim], discoveries: [futureOnly], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)[0]
      XCTAssertNil(unchanged.observedActivityAt)
      XCTAssertEqual(unchanged.activityState(at: evaluatedAt), .stale)
    }
  }

  func testTranscriptProjectionRequiresCurrentStableSelectedRootWhileHookRemains() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected", isDirectory: true)
    let repository = selected.appendingPathComponent("repo", isDirectory: true)
    try initializeRepository(at: repository)
    let workspace = try store.addWorkspace(path: selected.path)
    _ = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let claim = try XCTUnwrap(store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).first)
    let hookAt = try XCTUnwrap(claim.harnessActivityAt)
    let activityAt = fixtureRuntime.now()
    let transcript = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: claim.repositoryPath, branch: "main", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: claim.repositoryPath, branch: "main", activityAt: activityAt))
    let reconciler = ActivityReconciler()
    let authorized = reconciler.merge(
      items: [claim], discoveries: [], harnessActivity: [transcript], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))[0]
    XCTAssertEqual(authorized.observedActivityAt, activityAt, "selected root positive control")
    XCTAssertEqual(authorized.harnessActivityAt, hookAt, "hook positive control")

    var unproven = workspace
    unproven.isUngranted = true
    XCTAssertTrue(workspace.hasStablePath)
    XCTAssertFalse(unproven.hasStablePath)
    let itemInUngrantedWorkspace = reconciler.merge(
      items: [claim], discoveries: [], harnessActivity: [transcript], workspaces: [unproven], evaluatedAt: activityAt.addingTimeInterval(60)
    )[0]
    XCTAssertNil(itemInUngrantedWorkspace.observedActivityAt, "ungranted workspace at consumption")
    XCTAssertEqual(itemInUngrantedWorkspace.harnessActivityAt, hookAt, "ungranted workspace retains hook")
    XCTAssertEqual(itemInUngrantedWorkspace.heartbeatAt, claim.heartbeatAt)
    XCTAssertEqual(try store.item(id: claim.id), claim)

    let moved = directory.appendingPathComponent("moved", isDirectory: true)
    try FileManager.default.moveItem(at: selected, to: moved)
    XCTAssertFalse(workspace.hasStablePath)
    let unavailable = reconciler.merge(
      items: [claim], discoveries: [], harnessActivity: [transcript], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))[0]
    XCTAssertNil(unavailable.observedActivityAt, "unavailable selected root")
    XCTAssertEqual(unavailable.harnessActivityAt, hookAt, "unavailable selected root retains hook")

    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: moved)
    XCTAssertFalse(workspace.hasStablePath)
    let redirected = reconciler.merge(
      items: [claim], discoveries: [], harnessActivity: [transcript], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))[0]
    XCTAssertNil(redirected.observedActivityAt, "redirected selected root")
    XCTAssertEqual(redirected.harnessActivityAt, hookAt, "redirected selected root retains hook")

    let unselected = reconciler.merge(
      items: [claim], discoveries: [], harnessActivity: [transcript], workspaces: [], evaluatedAt: activityAt.addingTimeInterval(60))[0]
    XCTAssertNil(unselected.observedActivityAt, "unselected root")
    XCTAssertEqual(unselected.harnessActivityAt, hookAt, "unselected root retains hook")
  }

  func testInferredAndHookActivityRemainSeparateAcrossStateAndCodableProjection() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: directory.path)
    var claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature")
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    claim.heartbeatAt = evaluatedAt.addingTimeInterval(-3 * 24 * 60 * 60)
    let gitDate = evaluatedAt.addingTimeInterval(-3_000)
    let transcriptDate = evaluatedAt.addingTimeInterval(-2_000)
    let hookDate = evaluatedAt.addingTimeInterval(-4_000)
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature", worktreePath: repository.path,
      lastCommitSubject: "Work", lastCommitAt: gitDate)
    let transcript = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: repository.path, branch: "feature", activityAt: transcriptDate,
      verifiedCheckout: GitCheckout(
        path: repository.path, branch: "feature", headChangedAt: gitDate.addingTimeInterval(-1), verifiedAt: evaluatedAt))
    for (name, git, session, hook, observed, last, state) in [
      ("none", false, false, false, nil, claim.heartbeatAt, WorkActivityState.stale),
      ("git", true, false, false, gitDate, gitDate, .drifted), ("transcript", false, true, false, transcriptDate, transcriptDate, .drifted),
      ("hook", false, false, true, nil, hookDate, .drifted), ("mixed", true, true, true, transcriptDate, transcriptDate, .drifted),
    ] as [(String, Bool, Bool, Bool, Date?, Date, WorkActivityState)] {
      var input = claim
      input.harnessActivityAt = hook ? hookDate : nil
      let merged = ActivityReconciler().merge(
        items: [input], discoveries: git ? [discovery] : [], harnessActivity: session ? [transcript] : [], workspaces: [workspace],
        evaluatedAt: evaluatedAt)[0]
      XCTAssertEqual(merged.harnessActivityAt, input.harnessActivityAt, name)
      XCTAssertEqual(merged.observedActivityAt, observed, name)
      XCTAssertEqual(merged.lastActivityAt, last, name)
      XCTAssertEqual(merged.activityState(at: evaluatedAt), state, name)
      var closed = input
      closed.status = .completed
      let unchanged = ActivityReconciler().merge(
        items: [closed], discoveries: [discovery], harnessActivity: [transcript], workspaces: [workspace], evaluatedAt: evaluatedAt)[0]
      XCTAssertNil(unchanged.observedActivityAt, name)
      XCTAssertEqual(unchanged.harnessActivityAt, input.harnessActivityAt, name)
    }
    claim.harnessActivityAt = hookDate
    var oldEncoding = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(claim)) as? [String: Any])
    oldEncoding.removeValue(forKey: "observedActivityAt")
    let decoded = try JSONDecoder().decode(WorkItem.self, from: JSONSerialization.data(withJSONObject: oldEncoding))
    XCTAssertNil(decoded.observedActivityAt)
    XCTAssertEqual(decoded.harnessActivityAt, claim.harnessActivityAt)
  }

  func testWorkspacePathResolutionKeepsMetadataLexicalAndAuthorizesOnlySelectedRealpaths() throws {
    let directory = try makeTemporaryDirectory(prefix: "WorkspacePathResolution")
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repository")
    let outside = directory.appendingPathComponent("outside")
    let selectedAlias = directory.appendingPathComponent("selected-alias")
    let unselectedAlias = directory.appendingPathComponent("unselected-alias")
    let escapingAlias = selected.appendingPathComponent("escaping-alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    for alias in [selectedAlias, unselectedAlias] { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository) }
    try FileManager.default.createSymbolicLink(at: escapingAlias, withDestinationURL: outside)
    let root = canonicalWorkspacePath(selected.path)
    let grants = [
      WorkspacePathGrant(lexicalPath: selected.path, canonicalRoot: root),
      WorkspacePathGrant(lexicalPath: selectedAlias.path, canonicalRoot: root),
    ]
    for (path, reason) in [
      (unselectedAlias.path, WorkspacePathAuthorization.noMatchingGrant), (selected.appendingPathComponent("missing").path, .unresolved),
      (escapingAlias.path, .outside),
    ] {
      let resolution = expectation(description: "Native resolution for \(reason)")
      resolution.isInverted = reason == .noMatchingGrant
      resolution.assertForOverFulfill = true
      let result = workspacePathResolution(path, grants: grants) { observedPath in
        XCTAssertEqual(observedPath, URL(fileURLWithPath: path).standardizedFileURL.path)
        resolution.fulfill()
      }
      wait(for: [resolution], timeout: 0)
      XCTAssertEqual(result.path, URL(fileURLWithPath: path).standardizedFileURL.path)
      XCTAssertNil(result.authorizedRoot)
      XCTAssertEqual(result.authorization, reason)
    }
    for path in [repository.path, selectedAlias.path] {
      let resolution = expectation(description: "Selected path must begin native resolution")
      resolution.assertForOverFulfill = true
      let result = workspacePathResolution(path, grants: grants) { observedPath in
        XCTAssertEqual(observedPath, URL(fileURLWithPath: path).standardizedFileURL.path)
        resolution.fulfill()
      }
      wait(for: [resolution], timeout: 0)
      XCTAssertEqual(result.path, canonicalWorkspacePath(repository.path))
      XCTAssertEqual(result.authorizedRoot, root)
      XCTAssertEqual(result.authorization, .inside)
    }
  }

  func testExplicitWorktreeMatchesOnlyItsOwnCheckoutWhileRepositoryClaimMatchesBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo").path
    let oldTree = selected.appendingPathComponent("old-tree").path
    let newTree = directory.appendingPathComponent("new-tree").path
    for path in [repository, oldTree, newTree] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    let workspace = try store.addWorkspace(path: selected.path)
    let explicit = try registerWork(in: store, sessionID: "explicit", repositoryPath: repository, branch: "feature", worktreePath: oldTree)
    let externalExplicit = try registerWork(
      in: store, sessionID: "external", repositoryPath: repository, branch: "feature", worktreePath: newTree)
    let externalRepository = try registerWork(in: store, sessionID: "outside", repositoryPath: newTree, branch: "feature")
    let repositoryLevel = try registerWork(in: store, sessionID: "general", repositoryPath: repository, branch: "feature")
    let discovery = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: repository, repositoryName: "repo", branch: "feature", worktreePath: newTree,
      lastCommitSubject: "New tree", lastCommitAt: Date(timeIntervalSince1970: 2_000_000_000))
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_001)
    let reconciler = ActivityReconciler()
    XCTAssertFalse(reconciler.claimMatches(explicit, discovery: discovery))
    XCTAssertTrue(reconciler.claimMatches(repositoryLevel, discovery: discovery))
    let explicitOnly = reconciler.merge(
      items: [explicit], discoveries: [discovery], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertNil(explicitOnly[0].observedActivityAt)
    let externalClaims = reconciler.merge(
      items: [externalExplicit, externalRepository], discoveries: [discovery], harnessActivity: [], workspaces: [workspace],
      evaluatedAt: evaluatedAt)
    XCTAssertTrue(externalClaims.allSatisfy { $0.observedActivityAt == nil })
    XCTAssertEqual(discovery.worktreePath, newTree)
    XCTAssertEqual([discovery].filter { item in ![explicit].contains { reconciler.claimMatches($0, discovery: item) } }.count, 1)
    let repositoryMatch = reconciler.merge(
      items: [repositoryLevel], discoveries: [discovery], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertEqual(repositoryMatch[0].observedActivityAt, discovery.detectedActivityAt)
  }

  func testExplicitRepositoryWorktreeRequiresDiscoveredCheckoutEvenWhenBranchMatches() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repository")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: directory.path)
    let explicit = try registerWork(
      in: store, sessionID: "explicit", repositoryPath: repository.path, branch: "feature", worktreePath: repository.path)
    let repositoryLevel = try registerWork(in: store, sessionID: "general", repositoryPath: repository.path, branch: "feature")
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let evaluatedAt = activityAt.addingTimeInterval(1)
    let branchOnly = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repository", branch: "feature",
      lastCommitSubject: "Work", lastCommitAt: activityAt)
    let reconciler = ActivityReconciler()
    XCTAssertFalse(reconciler.claimMatches(explicit, discovery: branchOnly))
    XCTAssertTrue(reconciler.claimMatches(repositoryLevel, discovery: branchOnly))
    let branchOnlyItems = reconciler.merge(
      items: [explicit, repositoryLevel], discoveries: [branchOnly], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertNil(branchOnlyItems.first { $0.id == explicit.id }?.observedActivityAt)
    XCTAssertEqual(branchOnlyItems.first { $0.id == repositoryLevel.id }?.observedActivityAt, activityAt)
    let attached = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repository", branch: "feature",
      worktreePath: repository.path, lastCommitSubject: "Work", lastCommitAt: activityAt)
    XCTAssertTrue(reconciler.claimMatches(explicit, discovery: attached))
    XCTAssertEqual(
      reconciler.merge(items: [explicit], discoveries: [attached], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)[
        0
      ].observedActivityAt, activityAt)
  }

  func testReadSideActivityRequiresOneMatchingOwnerEvenForKnownSession() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let first = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "feature")
    let second = try registerWork(
      in: store, sessionID: "owner", repositoryPath: directory.appendingPathComponent("other-repository").path, branch: "feature",
      worktreePath: path)
    XCTAssertNotEqual(first.id, second.id)
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "feature", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now()))
    let reconciler = ActivityReconciler()
    XCTAssertTrue(
      reconciler.merge(
        items: [first, second], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60)
      ).allSatisfy { $0.observedActivityAt == nil })
    XCTAssertEqual(
      reconciler.merge(
        items: [first], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))[0].observedActivityAt, activityAt)
  }

  func testPureReconcilerRequiresTranscriptWithinHeadProofBounds() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "feature")
    let base = Date(timeIntervalSince1970: 2_000_000_000)
    for (offset, accepted) in [(-1.0, false), (0.0, true), (10.0, true), (11.0, false)] {
      let activity = DetectedHarnessActivity(
        sessionID: "owner", harness: "codex", workingDirectory: path, activityAt: base.addingTimeInterval(offset),
        verifiedCheckout: GitCheckout(path: path, branch: "feature", headChangedAt: base, verifiedAt: base.addingTimeInterval(10)))
      let result = ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [activity], workspaces: [workspace], evaluatedAt: base.addingTimeInterval(60))
      XCTAssertEqual(result[0].observedActivityAt == activity.activityAt, accepted, "offset \(offset)")
    }
  }

  func testListWorkWithNoWorkspacesReportsIncompleteScanOnMCPWire() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPEmptyWorkspaceScan")
    defer { try? FileManager.default.removeItem(at: directory) }
    let request = Data(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_work\",\"arguments\":{}}}\n".utf8)
    let output = try MCPWireFixture.capture(
      standardInput: request, databaseURL: directory.appendingPathComponent("logbook.sqlite3"), timeout: 3,
      maximumOutputBytes: 1_024 * 1_024)
    XCTAssertEqual(output.status, 0, String(decoding: output.standardError, as: UTF8.self))
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any])
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    XCTAssertEqual(payload["scanComplete"] as? Bool, false)
    XCTAssertEqual(payload["scanDiagnostics"] as? [String], ["No workspaces configured; local discovery was not run."])
    XCTAssertEqual(payload["count"] as? Int, 0)
    let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    let jsonStart = try XCTUnwrap(content.firstIndex(of: "{"))
    let decodedTextPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content[jsonStart...].utf8)) as? [String: Any])
    XCTAssertEqual(decodedTextPayload["scanComplete"] as? Bool, false)
    XCTAssertEqual(decodedTextPayload["scanDiagnostics"] as? [String], ["No workspaces configured; local discovery was not run."])
  }

  func testClaimPathsResolveOnlyThroughSelectedWorkspaceRootsOrAliases() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repository", isDirectory: true)
    let internalAlias = workspace.appendingPathComponent("alias")
    let externalAlias = directory.appendingPathComponent("external-alias")
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    let escapingAlias = workspace.appendingPathComponent("escaping-alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: internalAlias, withDestinationURL: repository)
    try FileManager.default.createSymbolicLink(at: externalAlias, withDestinationURL: repository)
    try FileManager.default.createSymbolicLink(at: escapingAlias, withDestinationURL: outside)
    _ = try store.addWorkspace(path: workspace.path)

    let canonical = try registerWork(in: store, repositoryPath: repository.path)
    let withinWorkspace = try registerWork(in: store, repositoryPath: internalAlias.path)
    XCTAssertEqual(withinWorkspace.id, canonical.id)
    XCTAssertEqual(try store.repositoryPathForLookup(internalAlias.path), canonical.repositoryPath)

    let external = try registerWork(in: store, repositoryPath: externalAlias.path)
    XCTAssertNotEqual(external.id, canonical.id)
    XCTAssertEqual(external.repositoryPath, externalAlias.standardizedFileURL.path)
    XCTAssertEqual(try store.repositoryPathForLookup(externalAlias.path), externalAlias.standardizedFileURL.path)

    let escaping = try registerWork(in: store, repositoryPath: escapingAlias.path)
    XCTAssertEqual(escaping.repositoryPath, escapingAlias.standardizedFileURL.path)
    XCTAssertNotEqual(escaping.repositoryPath, canonicalPath(outside))
  }

  func testHarnessActivityChoosesUniqueMatchingSessionForKnownAndInferredBranches() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
    let workspace = try selectedWorkspace(in: directory, containing: [repository, worktree])
    let first = try registerWork(
      in: store, sessionID: "owner-a", repositoryPath: repository.path, branch: "feature", worktreePath: worktree.path)
    let second = try registerWork(
      in: store, sessionID: "owner-b", repositoryPath: repository.path, branch: "feature", worktreePath: worktree.path)
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let knownBranch = DetectedHarnessActivity(
      sessionID: "owner-b", harness: "codex", workingDirectory: worktree.path, branch: "feature", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: worktree.path, branch: "feature", activityAt: fixtureRuntime.now()))
    let matched = ActivityReconciler().merge(
      items: [first, second], discoveries: [], harnessActivity: [knownBranch], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertNil(matched.first { $0.id == first.id }?.observedActivityAt)
    XCTAssertEqual(matched.first { $0.id == second.id }?.observedActivityAt, activityAt)

    let discovery = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "feature", worktreePath: worktree.path,
      lastCommitSubject: "Work")
    let inferredBranch = DetectedHarnessActivity(
      sessionID: "owner-a", harness: "codex", workingDirectory: worktree.path, activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: worktree.path, branch: "feature", activityAt: fixtureRuntime.now()))
    let inferred = ActivityReconciler().merge(
      items: [first, second], discoveries: [discovery], harnessActivity: [inferredBranch], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertEqual(inferred.first { $0.id == first.id }?.observedActivityAt, activityAt)
    XCTAssertNil(inferred.first { $0.id == second.id }?.observedActivityAt)

    let unowned = DetectedHarnessActivity(
      sessionID: "unknown", harness: "codex", workingDirectory: worktree.path, branch: "feature", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: worktree.path, branch: "feature", activityAt: fixtureRuntime.now()))
    let ambiguous = ActivityReconciler().merge(
      items: [first, second], discoveries: [], harnessActivity: [unowned], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertTrue(ambiguous.allSatisfy { $0.observedActivityAt == nil })
  }

  func testBranchlessActivityCreditsOnlyTheVerifiedCurrentBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    let workspace = try selectedWorkspace(in: directory, containing: [repository])
    let first = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "first")
    let second = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "second")
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: repository.path, activityAt: Date(timeIntervalSince1970: 2_000_000_000),
      verifiedCheckout: verifiedCheckout(path: repository.path, branch: "first", activityAt: fixtureRuntime.now()))
    let merged = ActivityReconciler().merge(
      items: [first, second], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertEqual(merged.first { $0.id == first.id }?.observedActivityAt, activity.activityAt)
    XCTAssertNil(merged.first { $0.id == second.id }?.observedActivityAt)
  }

  func testBranchlessActivityRejectsDiscoveredWorktreeWithDifferentBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
    let workspace = try selectedWorkspace(in: directory, containing: [repository, worktree])
    let claim = try registerWork(
      in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature/claimed", worktreePath: worktree.path)
    let discovery = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "feature/other",
      worktreePath: worktree.path, lastCommitSubject: "Other work")
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: worktree.path, activityAt: Date(timeIntervalSince1970: 2_000_000_000),
      verifiedCheckout: verifiedCheckout(path: worktree.path, branch: "feature/other", activityAt: fixtureRuntime.now()))
    let merged = ActivityReconciler().merge(
      items: [claim], discoveries: [discovery], harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertNil(merged.first?.observedActivityAt)
    let matching = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: worktree.path, activityAt: activity.activityAt,
      verifiedCheckout: verifiedCheckout(path: worktree.path, branch: "feature/claimed", activityAt: fixtureRuntime.now()))
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [matching], workspaces: [workspace],
        evaluatedAt: activity.activityAt.addingTimeInterval(60))[0].observedActivityAt, activity.activityAt)
  }

  func testBranchlessChildWorktreeActivityDoesNotCreditParentBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let child = repository.appendingPathComponent(".worktrees/child")
    let workspace = try selectedWorkspace(in: directory, containing: [repository, child])
    let parentClaim = try registerWork(in: store, sessionID: "parent", repositoryPath: repository.path, branch: "main")
    let childClaim = try registerWork(
      in: store, sessionID: "child", repositoryPath: repository.path, branch: "feature/child", worktreePath: child.path)
    let discoveries = [
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "main", worktreePath: repository.path,
        lastCommitSubject: "Parent"),
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "feature/child",
        worktreePath: child.path, lastCommitSubject: "Child"),
    ]
    let activity = DetectedHarnessActivity(
      sessionID: "parent", harness: "codex", workingDirectory: child.appendingPathComponent("Sources").path,
      activityAt: Date(timeIntervalSince1970: 2_000_000_000),
      verifiedCheckout: verifiedCheckout(path: child.path, branch: "feature/child", activityAt: fixtureRuntime.now()))
    let merged = ActivityReconciler().merge(
      items: [parentClaim, childClaim], discoveries: discoveries, harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertNil(merged.first { $0.id == parentClaim.id }?.observedActivityAt)
    let owned = DetectedHarnessActivity(
      sessionID: "child", harness: "codex", workingDirectory: child.path, activityAt: activity.activityAt,
      verifiedCheckout: verifiedCheckout(path: child.path, branch: "feature/child", activityAt: fixtureRuntime.now()))
    let positive = ActivityReconciler().merge(
      items: [parentClaim, childClaim], discoveries: discoveries, harnessActivity: [owned], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertEqual(positive.first { $0.id == childClaim.id }?.observedActivityAt, activity.activityAt)
  }

  func testBranchlessNestedRepositoryActivityUsesNearestRepositoryIdentity() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("parent")
    let nested = parent.appendingPathComponent("nested")
    let workspace = try selectedWorkspace(in: directory, containing: [parent, nested])
    let parentClaim = try registerWork(in: store, sessionID: "parent", repositoryPath: parent.path, branch: "main")
    let nestedClaim = try registerWork(in: store, sessionID: "nested", repositoryPath: nested.path, branch: "main")
    let discoveries = [
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: parent.path, repositoryName: "parent", branch: "main", worktreePath: parent.path,
        lastCommitSubject: "Parent"),
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: nested.path, repositoryName: "nested", branch: "main", worktreePath: nested.path,
        lastCommitSubject: "Nested"),
    ]
    let activity = DetectedHarnessActivity(
      sessionID: "parent", harness: "codex", workingDirectory: nested.appendingPathComponent("Sources").path,
      activityAt: Date(timeIntervalSince1970: 2_000_000_000),
      verifiedCheckout: verifiedCheckout(path: nested.path, branch: "main", activityAt: fixtureRuntime.now()))
    let merged = ActivityReconciler().merge(
      items: [parentClaim, nestedClaim], discoveries: discoveries, harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertNil(merged.first { $0.id == parentClaim.id }?.observedActivityAt)
    let owned = DetectedHarnessActivity(
      sessionID: "nested", harness: "codex", workingDirectory: nested.path, activityAt: activity.activityAt,
      verifiedCheckout: verifiedCheckout(path: nested.path, branch: "main", activityAt: fixtureRuntime.now()))
    let positive = ActivityReconciler().merge(
      items: [parentClaim, nestedClaim], discoveries: discoveries, harnessActivity: [owned], workspaces: [workspace],
      evaluatedAt: activity.activityAt.addingTimeInterval(60))
    XCTAssertEqual(positive.first { $0.id == nestedClaim.id }?.observedActivityAt, activity.activityAt)
  }

  func testUnverifiedHarnessActivityCannotRefreshAClaim() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "main")
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "main", activityAt: Date(timeIntervalSince1970: 2_000_000_000))
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activity.activityAt.addingTimeInterval(60))[0].observedActivityAt)
    let verified = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "main", activityAt: activity.activityAt,
      verifiedCheckout: verifiedCheckout(path: path, branch: "main", activityAt: fixtureRuntime.now()))
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [verified], workspaces: [workspace],
        evaluatedAt: activity.activityAt.addingTimeInterval(60))[0].observedActivityAt, activity.activityAt)
  }

  func testStaleTranscriptBranchCannotRefreshUniquelyOwnedMatchingCheckout() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "feature")
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let checkout = verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now())
    let valid = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "feature", activityAt: activityAt, verifiedCheckout: checkout)
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [valid], workspaces: [workspace], evaluatedAt: activityAt.addingTimeInterval(60))[
          0
        ].observedActivityAt, activityAt)
    let stale = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "old", activityAt: activityAt, verifiedCheckout: checkout)
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [stale], workspaces: [workspace], evaluatedAt: activityAt.addingTimeInterval(60))[
          0
        ].observedActivityAt)
  }

  func testCompletedMatchingClaimCannotAcquireHarnessActivity() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let open = try registerWork(in: store, sessionID: "owner", repositoryPath: path, branch: "feature")
    let completed = try store.update(id: open.id, status: .completed)
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "feature", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now()))
    let discovery = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: path, repositoryName: "repo", branch: "feature", worktreePath: path,
      lastCommitSubject: "Work", lastCommitAt: activityAt)
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [open], discoveries: [discovery], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))[0].observedActivityAt, activityAt)
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [completed], discoveries: [discovery], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))[0].observedActivityAt)
  }

  func testKnownBranchNestedRepositoryRequiresNearestRepositoryAndCurrentBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("parent")
    let nested = parent.appendingPathComponent("nested")
    let workspace = try selectedWorkspace(in: directory, containing: [parent, nested])
    let parentClaim = try registerWork(in: store, sessionID: "parent", repositoryPath: parent.path, branch: "main")
    let nestedClaim = try registerWork(in: store, sessionID: "nested", repositoryPath: nested.path, branch: "main")
    let discoveries = [
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: parent.path, repositoryName: "parent", branch: "main", worktreePath: parent.path,
        lastCommitSubject: "Parent"),
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: nested.path, repositoryName: "nested", branch: "main", worktreePath: nested.path,
        lastCommitSubject: "Nested"),
    ]
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let workingDirectory = nested.appendingPathComponent("Sources").path
    for (sessionID, branch) in [("parent", "main"), ("parent", "other")] {
      let activity = DetectedHarnessActivity(
        sessionID: sessionID, harness: "codex", workingDirectory: workingDirectory, branch: branch, activityAt: activityAt,
        verifiedCheckout: verifiedCheckout(path: nested.path, branch: "main", activityAt: fixtureRuntime.now()))
      let merged = ActivityReconciler().merge(
        items: [parentClaim, nestedClaim], discoveries: discoveries, harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))
      XCTAssertNil(merged.first { $0.id == parentClaim.id }?.observedActivityAt)
      XCTAssertNil(merged.first { $0.id == nestedClaim.id }?.observedActivityAt)
    }
    let childActivity = DetectedHarnessActivity(
      sessionID: "nested", harness: "codex", workingDirectory: workingDirectory, branch: "main", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: nested.path, branch: "main", activityAt: fixtureRuntime.now()))
    let matched = ActivityReconciler().merge(
      items: [parentClaim, nestedClaim], discoveries: discoveries, harnessActivity: [childActivity], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertNil(matched.first { $0.id == parentClaim.id }?.observedActivityAt)
    XCTAssertEqual(matched.first { $0.id == nestedClaim.id }?.observedActivityAt, activityAt)
  }

  func testKnownBranchChildWorktreeRequiresNearestCurrentBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let child = repository.appendingPathComponent(".worktrees/child")
    let workspace = try selectedWorkspace(in: directory, containing: [repository, child])
    let parentClaim = try registerWork(in: store, sessionID: "parent", repositoryPath: repository.path, branch: "main")
    let childClaim = try registerWork(
      in: store, sessionID: "child", repositoryPath: repository.path, branch: "feature/child", worktreePath: child.path)
    let discoveries = [
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "main", worktreePath: repository.path,
        lastCommitSubject: "Parent"),
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "feature/child",
        worktreePath: child.path, lastCommitSubject: "Child"),
    ]
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let workingDirectory = child.appendingPathComponent("Sources").path
    for (sessionID, branch) in [("parent", "main"), ("parent", "other")] {
      let activity = DetectedHarnessActivity(
        sessionID: sessionID, harness: "codex", workingDirectory: workingDirectory, branch: branch, activityAt: activityAt,
        verifiedCheckout: verifiedCheckout(path: child.path, branch: "feature/child", activityAt: fixtureRuntime.now()))
      let merged = ActivityReconciler().merge(
        items: [parentClaim, childClaim], discoveries: discoveries, harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))
      XCTAssertNil(merged.first { $0.id == parentClaim.id }?.observedActivityAt)
      XCTAssertNil(merged.first { $0.id == childClaim.id }?.observedActivityAt)
    }
    let childActivity = DetectedHarnessActivity(
      sessionID: "child", harness: "codex", workingDirectory: workingDirectory, branch: "feature/child", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: child.path, branch: "feature/child", activityAt: fixtureRuntime.now()))
    let matched = ActivityReconciler().merge(
      items: [parentClaim, childClaim], discoveries: discoveries, harnessActivity: [childActivity], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertNil(matched.first { $0.id == parentClaim.id }?.observedActivityAt)
    XCTAssertEqual(matched.first { $0.id == childClaim.id }?.observedActivityAt, activityAt)
    let changedCheckout = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: repository.path, repositoryName: "repo", branch: "feature/other", worktreePath: child.path,
      lastCommitSubject: "Branch changed")
    let changedActivity = DetectedHarnessActivity(
      sessionID: "child", harness: "codex", workingDirectory: workingDirectory, branch: "feature/child", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: child.path, branch: "feature/other", activityAt: fixtureRuntime.now()))
    let conflicting = ActivityReconciler().merge(
      items: [parentClaim, childClaim], discoveries: [discoveries[0], changedCheckout], harnessActivity: [changedActivity],
      workspaces: [workspace], evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertNil(conflicting.first { $0.id == parentClaim.id }?.observedActivityAt)
    XCTAssertNil(conflicting.first { $0.id == childClaim.id }?.observedActivityAt)
  }

  func testKnownSessionFallbackDoesNotCreditDifferentOpenWork() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let other = directory.appendingPathComponent("other")
    let workspace = try selectedWorkspace(in: directory, containing: [repository, other])
    let fallback = try registerWork(in: store, sessionID: "fallback", repositoryPath: repository.path, branch: "main")
    let otherClaim = try registerWork(in: store, sessionID: "known", repositoryPath: other.path, branch: "main")
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let activity = DetectedHarnessActivity(
      sessionID: "known", harness: "codex", workingDirectory: repository.path, branch: "main", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: repository.path, branch: "main", activityAt: fixtureRuntime.now()))
    let rejected = ActivityReconciler().merge(
      items: [fallback, otherClaim], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertNil(rejected.first { $0.id == fallback.id }?.observedActivityAt)
    XCTAssertNil(rejected.first { $0.id == otherClaim.id }?.observedActivityAt)

    let unknown = DetectedHarnessActivity(
      sessionID: "unknown", harness: "codex", workingDirectory: repository.path, branch: "main", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: repository.path, branch: "main", activityAt: fixtureRuntime.now()))
    let adopted = ActivityReconciler().merge(
      items: [fallback, otherClaim], discoveries: [], harnessActivity: [unknown], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertEqual(adopted.first { $0.id == fallback.id }?.observedActivityAt, activityAt)
    XCTAssertNil(adopted.first { $0.id == otherClaim.id }?.observedActivityAt)

    let closed = try store.update(id: otherClaim.id, status: .completed)
    let afterClosure = ActivityReconciler().merge(
      items: [fallback, closed], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
      evaluatedAt: activityAt.addingTimeInterval(60))
    XCTAssertEqual(afterClosure.first { $0.id == fallback.id }?.observedActivityAt, activityAt)
    XCTAssertNil(afterClosure.first { $0.id == closed.id }?.observedActivityAt)
  }

  func testHarnessMismatchCannotRefreshTheSameSessionPathAndBranch() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let claim = try registerWork(in: store, sessionID: "owner", harness: "codex", repositoryPath: path, branch: "feature")
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "claude-code", workingDirectory: path, branch: "feature",
      activityAt: Date(timeIntervalSince1970: 2_000_000_000),
      verifiedCheckout: verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now()))
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activity.activityAt.addingTimeInterval(60))[0].observedActivityAt)
    let matching = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: path, branch: "feature", activityAt: activity.activityAt,
      verifiedCheckout: verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now()))
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [matching], workspaces: [workspace],
        evaluatedAt: activity.activityAt.addingTimeInterval(60))[0].observedActivityAt, activity.activityAt)
  }

  func testClaudeHarnessAliasMatchesTheSameClaim() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("repo").path
    let workspace = try selectedWorkspace(in: directory, containing: [URL(fileURLWithPath: path)])
    let claim = try registerWork(in: store, sessionID: "owner", harness: "claude-code", repositoryPath: path, branch: "feature")
    let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
    let activity = DetectedHarnessActivity(
      sessionID: "owner", harness: "claude", workingDirectory: path, branch: "feature", activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: path, branch: "feature", activityAt: fixtureRuntime.now()))
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: [activity], workspaces: [workspace],
        evaluatedAt: activityAt.addingTimeInterval(60))[0].observedActivityAt, activityAt)
  }

  private func selectedWorkspace(in directory: URL, containing paths: [URL]) throws -> WorkspaceRoot {
    for path in paths { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    return WorkspaceRoot(id: "selected", path: directory.path, name: "selected", addedAt: fixtureRuntime.now())
  }
}
