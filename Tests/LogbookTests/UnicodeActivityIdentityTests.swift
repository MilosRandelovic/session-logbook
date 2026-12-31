import Foundation
import XCTest

@testable import LogbookCore

final class UnicodeActivityIdentityTests: XCTestCase {
  private let composed = "caf\u{E9}"
  private let decomposed = "cafe\u{301}"
  private let activityAt = Date(timeIntervalSince1970: 2_000_000_000)

  func testGitProjectionCreditsOnlyLiteralBranch() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try claim(fixture, id: "branch-nfc", session: "owner", branch: composed)
    let second = try claim(fixture, id: "branch-nfd", session: "owner", branch: decomposed)
    let discovery = DiscoveredWork(
      workspaceID: fixture.workspace.id, repositoryPath: fixture.repository.path, repositoryName: "repo", branch: decomposed,
      worktreePath: fixture.repository.path, lastCommitSubject: "Fixture", workingTreeActivityAt: activityAt)
    let reconciler = ActivityReconciler()
    XCTAssertFalse(reconciler.claimMatches(first, discovery: discovery))
    XCTAssertTrue(reconciler.claimMatches(second, discovery: discovery))
    let originals = [fixture.inert, first, second]
    assertProjection(
      reconciler.merge(
        items: originals, discoveries: [discovery], harnessActivity: [], workspaces: [fixture.workspace], evaluatedAt: activityAt),
      originals: originals, credited: "branch-nfd")
    try assertDurable(fixture, originals: originals)
  }

  func testTranscriptCreditsOnlyLiteralCheckoutBranch() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try claim(fixture, id: "branch-nfc", session: "owner", branch: composed)
    let second = try claim(fixture, id: "branch-nfd", session: "owner", branch: decomposed)
    let originals = [fixture.inert, first, second]
    assertProjection(merge(fixture, items: originals, session: "owner", branch: decomposed), originals: originals, credited: "branch-nfd")
    try assertDurable(fixture, originals: originals)
  }

  func testTranscriptExplicitLiteralOwnerWinsDespiteEquivalentCompetitor() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try claim(fixture, id: "owner-nfc", session: composed)
    let second = try claim(fixture, id: "owner-nfd", session: decomposed)
    let originals = [fixture.inert, first, second]
    assertProjection(merge(fixture, items: originals, session: decomposed), originals: originals, credited: "owner-nfd")
    assertProjection(merge(fixture, items: originals, session: composed), originals: originals, credited: "owner-nfc")
    try assertDurable(fixture, originals: originals)
  }

  func testTranscriptInitialMetadataRequiresLiteralCheckoutBranch() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "owner", session: "observer", branch: decomposed)
    let originals = [fixture.inert, owner]
    assertProjection(
      merge(fixture, items: originals, session: "observer", branch: decomposed, metadataBranch: composed), originals: originals,
      credited: nil)
    assertProjection(
      merge(fixture, items: originals, session: "observer", branch: decomposed, metadataBranch: decomposed), originals: originals,
      credited: "owner")
    try assertDurable(fixture, originals: originals)
  }

  func testTranscriptKnownOwnerExclusionUsesLiteralSession() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "local-owner", session: "local")
    let elsewhere = try claim(fixture, id: "elsewhere-nfc", session: composed, repository: fixture.other)
    let originals = [fixture.inert, owner, elsewhere]
    assertProjection(merge(fixture, items: originals, session: composed), originals: originals, credited: nil)
    assertProjection(merge(fixture, items: originals, session: decomposed), originals: originals, credited: "local-owner")
    try assertDurable(fixture, originals: originals)
  }

  func testNativeHookRejectsLoneDifferentlySpelledOwner() throws {
    let fixture = try makeFixture(nativeBranch: "main")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "owner-nfc", session: composed)
    XCTAssertTrue(try observe(fixture, session: decomposed).isEmpty)
    try assertDurable(fixture, originals: [fixture.inert, owner])
    var expected = owner
    expected.harnessActivityAt = activityAt
    assertLiteral(try XCTUnwrap(observe(fixture, session: composed).first), expected: expected)
    try assertDurable(fixture, originals: [fixture.inert, expected])
  }

  func testNativeHookCreditsOnlyExactRequestedOwner() throws {
    let fixture = try makeFixture(nativeBranch: "main")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try claim(fixture, id: "owner-nfc", session: composed)
    let second = try claim(fixture, id: "owner-nfd", session: decomposed)
    var expected = second
    expected.harnessActivityAt = activityAt
    let updates = try observe(fixture, session: decomposed)
    XCTAssertEqual(updates.map(\.id), ["owner-nfd"])
    assertLiteral(try XCTUnwrap(updates.first), expected: expected)
    try assertDurable(fixture, originals: [fixture.inert, first, expected])
  }

  func testNativeHookFallbackRequiresLiteralSpelling() throws {
    let fixture = try makeFixture(nativeBranch: "main")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "owner-nfc", session: composed)
    XCTAssertTrue(try observe(fixture, session: "observer", fallback: decomposed).isEmpty)
    try assertDurable(fixture, originals: [fixture.inert, owner])
    var expected = owner
    expected.sessionID = "observer"
    expected.harnessActivityAt = activityAt
    let updates = try observe(fixture, session: "observer", fallback: composed)
    XCTAssertEqual(updates.map(\.id), ["owner-nfc"])
    assertLiteral(try XCTUnwrap(updates.first), expected: expected)
    try assertDurable(fixture, originals: [fixture.inert, expected])
  }

  func testNativeHookExactFallbackAdoptionChangesLiteralSessionBytes() throws {
    let fixture = try makeFixture(nativeBranch: "main")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "owner-nfc", session: composed)
    var expected = owner
    expected.sessionID = decomposed
    expected.harnessActivityAt = activityAt
    let updates = try observe(fixture, session: decomposed, fallback: composed)
    XCTAssertEqual(updates.map(\.id), ["owner-nfc"])
    assertLiteral(try XCTUnwrap(updates.first), expected: expected)
    XCTAssertNotEqual(Array(owner.sessionID.utf8), Array(expected.sessionID.utf8))
    try assertDurable(fixture, originals: [fixture.inert, expected])
  }

  func testNativeHookKnownOwnerExclusionUsesLiteralSession() throws {
    let fixture = try makeFixture(nativeBranch: "main")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let owner = try claim(fixture, id: "local-owner", session: "local")
    let elsewhere = try claim(fixture, id: "elsewhere-nfc", session: composed, repository: fixture.other)
    XCTAssertTrue(try observe(fixture, session: composed, fallback: "local").isEmpty)
    try assertDurable(fixture, originals: [fixture.inert, owner, elsewhere])
    var expected = owner
    expected.sessionID = decomposed
    expected.harnessActivityAt = activityAt
    let updates = try observe(fixture, session: decomposed, fallback: "local")
    XCTAssertEqual(updates.map(\.id), ["local-owner"])
    assertLiteral(try XCTUnwrap(updates.first), expected: expected)
    try assertDurable(fixture, originals: [fixture.inert, expected, elsewhere])
  }

  func testNativeHookRejectsByteDistinctCheckoutBranch() throws {
    let fixture = try makeFixture(nativeBranch: decomposed)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = try claim(fixture, id: "branch-nfc", session: "owner", branch: composed)
    XCTAssertTrue(try observe(fixture, session: "owner").isEmpty)
    try assertDurable(fixture, originals: [fixture.inert, first])
    let second = try claim(fixture, id: "branch-nfd", session: "owner", branch: decomposed)
    var expected = second
    expected.harnessActivityAt = activityAt
    let updates = try observe(fixture, session: "owner")
    XCTAssertEqual(updates.map(\.id), ["branch-nfd"])
    assertLiteral(try XCTUnwrap(updates.first), expected: expected)
    try assertDurable(fixture, originals: [fixture.inert, first, expected])
  }

  private struct Fixture {
    let store: LogbookStore
    let directory: URL
    let repository: URL
    let other: URL
    let workspace: WorkspaceRoot
    let inert: WorkItem
  }

  private func makeFixture(nativeBranch: String? = nil) throws -> Fixture {
    let temporary = try makeTemporaryDirectory(prefix: "UnicodeActivityIdentity")
    let directory = URL(fileURLWithPath: canonicalPath(temporary))
    do {
      let repository = directory.appendingPathComponent("repo")
      let other = directory.appendingPathComponent("other")
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
      if let nativeBranch { try initializeRepository(at: repository, branch: nativeBranch) }
      let store = LogbookStore(
        runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000_000_000) }),
        databaseURL: directory.appendingPathComponent("owned.sqlite3"))
      let workspace = try store.addWorkspace(path: directory.path)
      let registered = try registerWork(in: store, sessionID: decomposed, repositoryPath: repository.path, branch: nativeBranch ?? "main")
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: "UPDATE work_items SET id='inert', repository_path='relative', worktree_path='relative' WHERE id='\(registered.id)';")
      return Fixture(
        store: store, directory: directory, repository: repository, other: other, workspace: workspace, inert: try store.item(id: "inert"))
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  private func claim(_ fixture: Fixture, id: String, session: String, branch: String = "main", repository: URL? = nil) throws -> WorkItem {
    let repository = repository ?? fixture.repository
    let registered = try registerWork(
      in: fixture.store, sessionID: session, harness: "Claude_Code", theme: "Literal\0theme", repositoryPath: repository.path,
      branch: branch, summary: "Literal\0summary", worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1",
      pullRequestState: .open, checkStatus: .passing)
    try runSQLite(
      databaseURL: fixture.store.databaseURL,
      sql: """
        UPDATE work_items SET id='\(id)', status='waiting', created_at=1.125, updated_at=2.25,
          heartbeat_at=3.375, harness_activity_at=4.5 WHERE id='\(registered.id)';
        """)
    return try fixture.store.item(id: id)
  }

  private func merge(_ fixture: Fixture, items: [WorkItem], session: String, branch: String = "main", metadataBranch: String? = nil)
    -> [WorkItem]
  {
    let transcript = DetectedHarnessActivity(
      sessionID: session, harness: "claude", workingDirectory: fixture.repository.path, branch: metadataBranch, activityAt: activityAt,
      verifiedCheckout: verifiedCheckout(path: fixture.repository.path, branch: branch, activityAt: activityAt))
    return ActivityReconciler().merge(
      items: items, discoveries: [], harnessActivity: [transcript], workspaces: [fixture.workspace], evaluatedAt: activityAt)
  }

  private func observe(_ fixture: Fixture, session: String, fallback: String? = nil) throws -> [WorkItem] {
    try fixture.store.observeActivity(
      sessionID: session, harness: "claude", workingDirectory: fixture.repository.appendingPathComponent(".").path,
      fallbackSessionID: fallback)
  }

  private func assertProjection(
    _ actual: [WorkItem], originals: [WorkItem], credited: String?, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(actual.map(\.id), originals.map(\.id), file: file, line: line)
    for (item, original) in zip(actual, originals) {
      var expected = original
      if original.id == credited { expected.observedActivityAt = activityAt }
      assertLiteral(item, expected: expected, file: file, line: line)
    }
    XCTAssertEqual(actual.filter { $0.observedActivityAt == activityAt }.map(\.id), credited.map { [$0] } ?? [], file: file, line: line)
  }

  private func assertDurable(_ fixture: Fixture, originals: [WorkItem], file: StaticString = #filePath, line: UInt = #line) throws {
    XCTAssertEqual(try fixture.store.list().map(\.id).sorted(), originals.map(\.id).sorted(), file: file, line: line)
    for original in originals { assertLiteral(try fixture.store.item(id: original.id), expected: original, file: file, line: line) }
  }

  private func assertLiteral(_ actual: WorkItem, expected: WorkItem, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(actual, expected, file: file, line: line)
    XCTAssertEqual(actual.id, expected.id, file: file, line: line)
    XCTAssertTrue(actual.id.utf8.allSatisfy { $0 < 128 }, file: file, line: line)
    XCTAssertEqual(Array(actual.sessionID.utf8), Array(expected.sessionID.utf8), file: file, line: line)
    XCTAssertEqual(Array(actual.branch.utf8), Array(expected.branch.utf8), file: file, line: line)
    XCTAssertEqual(Array(actual.repositoryPath.utf8), Array(expected.repositoryPath.utf8), file: file, line: line)
    XCTAssertEqual(actual.worktreePath.map { Array($0.utf8) }, expected.worktreePath.map { Array($0.utf8) }, file: file, line: line)
    XCTAssertEqual(Array(actual.theme.utf8), Array(expected.theme.utf8), file: file, line: line)
    XCTAssertEqual(Array(actual.summary.utf8), Array(expected.summary.utf8), file: file, line: line)
  }
}
