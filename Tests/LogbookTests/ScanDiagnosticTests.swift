import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

private struct DiagnosticWorkDiscovery: WorkDiscovering {
  let issues: [ScanDiagnostic]
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: [], issues: issues) }
}

private struct DiagnosticHarnessDiscovery: HarnessActivityDiscovering {
  let issues: [ScanDiagnostic]
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: [], issues: issues) }
}

// The response sink can run outside the caller's actor; the lock owns every access to the captured bytes.
private final class DiagnosticWireResponses: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Data] = []
  func append(_ value: Data) { lock.withLock { values.append(value) } }
  var snapshot: [Data] { lock.withLock { values } }
}

final class GitScanDiagnosticTests: XCTestCase {
  func testOrdinaryStagedAndUnstagedDeletionsStayDirtyWithoutMissingTimestampDiagnostics() throws {
    for staged in [false, true] {
      let fixture = try UnicodeGitFixture()
      defer { fixture.remove() }
      let file = fixture.repository.appendingPathComponent("nested/removed.txt")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
      try Data("tracked".utf8).write(to: file)
      try UnicodeGitFixture.git(["add", "--", "nested/removed.txt"], at: fixture.repository)
      try UnicodeGitFixture.git(["commit", "-m", "Track deletion fixture"], at: fixture.repository)
      try FileManager.default.removeItem(at: file.deletingLastPathComponent())
      if staged { try UnicodeGitFixture.git(["add", "-u"], at: fixture.repository) }
      let porcelain = try UnicodeGitFixture.git(["status", "--porcelain=v1", "-z"], at: fixture.repository)
      XCTAssertEqual(String(decoding: porcelain, as: UTF8.self), staged ? "D  nested/removed.txt\0" : " D nested/removed.txt\0")
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.now = { fixture.evaluatedAt }
      discovery.dirtyPathWillInspect = { path in XCTFail("Deletion must not attempt metadata inspection: \(path)") }
      let scan = discovery.scanFolders(in: [fixture.workspace])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
      XCTAssertTrue(item.isDirty)
      XCTAssertNil(item.workingTreeActivityAt, "Neither scan time nor parent metadata may fabricate deletion activity")
      XCTAssertTrue(scan.issues.isEmpty, "Expected deletion is not an omission: \(scan.diagnostics)")
    }
  }

  func testStagedDeletionWithRecreatedUntrackedPathUsesOnlyTheLiveFileDate() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let file = fixture.repository.appendingPathComponent("recreated.txt")
    try Data("tracked".utf8).write(to: file)
    try UnicodeGitFixture.git(["add", "--", "recreated.txt"], at: fixture.repository)
    try UnicodeGitFixture.git(["commit", "-m", "Track recreated fixture"], at: fixture.repository)
    try UnicodeGitFixture.git(["rm", "--", "recreated.txt"], at: fixture.repository)
    try Data("untracked replacement".utf8).write(to: file)
    let date = fixture.evaluatedAt.addingTimeInterval(-60)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    let porcelain = try UnicodeGitFixture.git(["status", "--porcelain=v1", "-z"], at: fixture.repository)
    XCTAssertEqual(String(decoding: porcelain, as: UTF8.self), "D  recreated.txt\0?? recreated.txt\0")
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { fixture.evaluatedAt }
    let scan = discovery.scanFolders(in: [fixture.workspace])
    XCTAssertEqual(scan.items.first?.workingTreeActivityAt, date)
    XCTAssertTrue(scan.items.first?.isDirty == true)
    XCTAssertTrue(scan.issues.isEmpty)
  }

  func testStagedAdditionModificationAndRenameFollowedByDeletionHaveNoLiveTimestamp() throws {
    for change in ["addition", "modification", "rename"] {
      let fixture = try UnicodeGitFixture()
      defer { fixture.remove() }
      let file = fixture.repository.appendingPathComponent("file.txt")
      try Data("tracked".utf8).write(to: file)
      try UnicodeGitFixture.git(["add", "--", "file.txt"], at: fixture.repository)
      if change != "addition" { try UnicodeGitFixture.git(["commit", "-m", "Track fixture"], at: fixture.repository) }
      if change == "modification" {
        try Data("modified".utf8).write(to: file)
        try UnicodeGitFixture.git(["add", "--", "file.txt"], at: fixture.repository)
      }
      if change == "rename" { try UnicodeGitFixture.git(["mv", "file.txt", "renamed.txt"], at: fixture.repository) }
      try FileManager.default.removeItem(at: change == "rename" ? fixture.repository.appendingPathComponent("renamed.txt") : file)
      let porcelain = try UnicodeGitFixture.git(["status", "--porcelain=v1", "-z"], at: fixture.repository)
      XCTAssertEqual(
        String(decoding: porcelain, as: UTF8.self),
        change == "addition" ? "AD file.txt\0" : change == "modification" ? "MD file.txt\0" : "RD renamed.txt\0file.txt\0")
      let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [fixture.workspace])
      XCTAssertTrue(scan.items.first?.isDirty == true)
      XCTAssertNil(scan.items.first?.workingTreeActivityAt)
      XCTAssertTrue(scan.issues.isEmpty, "\(change): \(scan.diagnostics)")
    }
  }

  func testMissingModifiedAndUnmergedPathsRemainActivityOmissionsRatherThanExpectedDeletions() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    for status in [" M", "DD", "UD", "DU", "XX"] {
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "status" {
          return SubprocessOutput(status: 0, standardOutput: Data("\(status) missing.txt\0".utf8), standardError: Data())
        }
        return try capture(query)
      }
      let scan = discovery.scanFolders(in: [fixture.workspace])
      XCTAssertTrue(scan.items.first?.isDirty == true, status)
      XCTAssertNil(scan.items.first?.workingTreeActivityAt)
      XCTAssertEqual(scan.issues.count, 1, status)
      XCTAssertEqual(scan.issues.first?.kind, .activity)
      XCTAssertEqual(scan.issues.first?.scope, .repository(fixture.repository.path))
    }
  }

  func testUnreadableDirtyParentRemainsDiagnosedAndCannotPublishActivity() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let file = fixture.repository.appendingPathComponent("sources/file.swift")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("dirty".utf8).write(to: file)
    try UnicodeGitFixture.git(["add", "--", "sources/file.swift"], at: fixture.repository)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.dirtyDirectoryOpening = DirectoryChildOpeningOperations(open: { _, _, _ in
      errno = EACCES
      return -1
    })
    let scan = discovery.scanFolders(in: [fixture.workspace])
    XCTAssertNil(scan.items.first?.workingTreeActivityAt)
    XCTAssertFalse(scan.issues.isEmpty)
    XCTAssertTrue(scan.issues.allSatisfy { $0.kind == .activity })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Permission denied") })
    XCTAssertTrue(scan.issues.allSatisfy { $0.scope == .repository(fixture.repository.path) })
  }

  func testUnavailableWorkspaceIsAnInventoryOmissionWithWorkspaceContext() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let missing = fixture.directory.appendingPathComponent("missing")
    let root = WorkspaceRoot(id: "missing", path: missing.path, name: "Missing", addedAt: fixture.evaluatedAt)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertEqual(scan.issues.count, 1)
    XCTAssertEqual(scan.issues.first?.kind, .inventory)
    XCTAssertEqual(scan.issues.first?.scope, .workspace(missing.path))
  }
}

@MainActor final class ScanDiagnosticModelTests: XCTestCase {
  func testTypedKindsNotMessageWordingChooseFooterAndInventoryFailureWinsMixedIssues() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ScanDiagnosticModel")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    let activity = ScanDiagnostic(message: "Git inventory failed (deliberately misleading wording)", kind: .activity)
    let inventory = ScanDiagnostic(message: "Activity unavailable (deliberately misleading wording)")
    for (git, harness, expected) in [
      ([], [], SidebarScanStatus.ready), ([activity], [], .activityLimited([activity.message])),
      ([], [activity], .activityLimited([activity.message])),
      ([inventory], [activity], .incomplete([inventory.message, activity.message])),
    ] {
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: DiagnosticWorkDiscovery(issues: git),
        harnessActivityDiscovery: DiagnosticHarnessDiscovery(issues: harness))
      await model.refresh()
      XCTAssertEqual(model.sidebarScanStatus, expected)
      XCTAssertEqual(model.currentScanIssues, git + harness)
      XCTAssertEqual(model.discoveryDiagnostics, (git + harness).map(\.message))
    }
    let legacy: DiscoveryScan<DiscoveredWork> = DiscoveryScan(items: [], diagnostics: ["Activity unavailable"])
    XCTAssertEqual(legacy.issues.first?.kind, .inventory, "Untyped provider errors remain conservative, not inferred from text")
  }

  func testAWorkspaceHasOnlyWhatCouldNotBeReadInIt() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ScanDiagnosticModel")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let innerFolder = fixture.directory.appendingPathComponent("inner")
    try FileManager.default.createDirectory(at: innerFolder, withIntermediateDirectories: false)
    let workspace = try store.addWorkspace(path: fixture.directory.path)
    let inner = try store.addWorkspace(path: innerFolder.path)
    try store.fixtureConfiguration.update(for: store) { _ in
      [.addRepositories(["inner/both", "inner/outer"], to: workspace.name), .addRepositories(["both"], to: inner.name)]
    }
    let listedByBoth = ScanDiagnostic(message: "Broken", scope: .repository(inner.path + "/both"))
    let listedByOuter = ScanDiagnostic(message: "Broken", scope: .repository(inner.path + "/outer"))
    let inside = [
      ScanDiagnostic(message: "Unavailable", scope: .workspace(workspace.path)),
      ScanDiagnostic(message: "Broken", scope: .repository(workspace.path + "/app")),
    ]
    let insideInner = [ScanDiagnostic(message: "Broken", scope: .repository(inner.path + "/app"))]
    let others = [
      ScanDiagnostic(message: "Date", kind: .activity, scope: .repository(workspace.path + "/app")),
      ScanDiagnostic(message: "Next to it", scope: .repository(workspace.path + "-other/app")), ScanDiagnostic(message: "Retry"),
      ScanDiagnostic(message: "Session", scope: .harnessStore(workspace.path)),
    ]
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store,
      discovery: DiagnosticWorkDiscovery(issues: inside + insideInner + [listedByBoth, listedByOuter] + others),
      harnessActivityDiscovery: DiagnosticHarnessDiscovery(issues: []))
    await model.refresh()
    XCTAssertEqual(model.unreadParts(of: workspace), inside + [listedByBoth, listedByOuter])
    XCTAssertEqual(model.unreadParts(of: inner), insideInner + [listedByBoth])
  }

  func testAProblemConcernsTheWorkspacesThatListTheRepositoryOrElseTheInnermostOne() {
    let outer = WorkspaceRoot(
      id: "outer", path: "/tmp/work", name: "Outer", addedAt: .distantPast,
      repositories: ["/tmp/work/inner", "/tmp/work/inner/listed", "/tmp/work/inner/both"])
    let inner = WorkspaceRoot(
      id: "inner", path: "/tmp/work/inner", name: "Inner", addedAt: .distantPast, repositories: ["/tmp/work/inner/both"])
    for (scope, title) in [
      (.repository("/tmp/work/inner/listed"), "Outer · listed"), (.repository("/tmp/work/inner/both"), "Outer, Inner · both"),
      (.repository("/tmp/work/inner/worktree"), "Inner · worktree"), (.repository("/tmp/work/app"), "Outer · app"),
      (.repository("/tmp/app"), "Repository · app"), (.workspace("/tmp/work/inner"), "Workspace · Inner"),
    ] as [(ScanDiagnostic.Scope, String)] {
      let issue = ScanDiagnostic(message: "Broken", scope: scope)
      XCTAssertEqual(ScanDiagnosticGroup.groups(issues: [issue], workspaces: [outer, inner]).map(\.title), [title])
    }
  }

  func testDetailsGroupByTypedLocationAndDeduplicateWithoutReadingPaths() {
    let workspace = WorkspaceRoot(id: "root", path: "/unavailable/root", name: "Project", addedAt: .distantPast, aliases: ["/chosen-alias"])
    let inventory = ScanDiagnostic(message: "Workspace unavailable", scope: .workspace(workspace.path))
    let activity = ScanDiagnostic(message: "Date unavailable", kind: .activity, scope: .repository("/chosen-alias/repo"))
    let store = ScanDiagnostic(message: "Session unreadable", kind: .activity, scope: .harnessStore("/unavailable/sessions"))
    let general = ScanDiagnostic(message: "Retry")
    let other = ScanDiagnostic(message: "Unknown checkout", kind: .activity, scope: .repository("/elsewhere/repo"))
    let groups = ScanDiagnosticGroup.groups(issues: [inventory, activity, activity, store, general, other], workspaces: [workspace])
    XCTAssertEqual(groups.map(\.title), ["Workspace · Project", "Project · repo", "Harness activity", "Scan", "Repository · repo"])
    XCTAssertEqual(groups.map(\.scope), [inventory.scope, activity.scope, store.scope, general.scope, other.scope])
    XCTAssertEqual(groups.map(\.issues), [[inventory], [activity], [store], [general], [other]])
    XCTAssertEqual(groups.map(\.path), [workspace.path, "/chosen-alias/repo", "/unavailable/sessions", nil, "/elsewhere/repo"])
    XCTAssertTrue(ScanDiagnosticGroup.groups(issues: [], workspaces: []).isEmpty)
  }

  func testUnknownWorkspaceAndSamePrefixSiblingKeepLiteralFallbackGrouping() {
    let workspace = WorkspaceRoot(id: "root", path: "/unavailable/project", name: "Selected", addedAt: .distantPast)
    let issues = [
      ScanDiagnostic(message: "Unknown workspace", scope: .workspace("/unavailable/unknown")),
      ScanDiagnostic(message: "Sibling checkout", scope: .repository("/unavailable/project-sibling/repo")),
    ]
    let groups = ScanDiagnosticGroup.groups(issues: issues, workspaces: [workspace])
    XCTAssertEqual(groups.map(\.title), ["Workspace · unknown", "Repository · repo"])
    XCTAssertEqual(groups.map(\.path), ["/unavailable/unknown", "/unavailable/project-sibling/repo"])
  }

  func testTmpAliasDiagnosticsGroupWithPrivateTmpWorkspaceUsingLiteralExpectations() {
    let workspace = WorkspaceRoot(id: "root", path: "/private/tmp/selected", name: "Temporary", addedAt: .distantPast)
    let issues = [
      ScanDiagnostic(message: "Workspace unavailable", scope: .workspace("/tmp/selected")),
      ScanDiagnostic(message: "Repository unavailable", scope: .repository("/tmp/selected/repo")),
      ScanDiagnostic(message: "Activity unavailable", kind: .activity, scope: .repository("/private/tmp/selected/repo")),
    ]
    let groups = ScanDiagnosticGroup.groups(issues: issues, workspaces: [workspace])
    XCTAssertEqual(groups.map(\.title), ["Workspace · Temporary", "Temporary · repo"])
    XCTAssertEqual(groups.map(\.path), ["/private/tmp/selected", "/private/tmp/selected/repo"])
    XCTAssertEqual(
      groups.map { $0.issues.map(\.message) }, [["Workspace unavailable"], ["Repository unavailable", "Activity unavailable"]])
  }

  func testActivityOnlyLimitationsKeepMCPCompletenessFalseInBothPayloads() throws {
    let fixture = try NativeOwnershipFixture(prefix: "ScanDiagnosticWire")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    let claim = try registerWork(in: store, repositoryPath: fixture.directory.path)
    let issue = ScanDiagnostic(message: "Dirty activity unavailable", kind: .activity, scope: .repository(fixture.directory.path))
    let responses = DiagnosticWireResponses()
    var server = MCPServer(
      store: store, environment: [:], now: { Date(timeIntervalSince1970: 2_000_000_000) },
      discovery: DiagnosticWorkDiscovery(issues: [issue]), harnessActivityDiscovery: DiagnosticHarnessDiscovery(issues: []),
      writeResponse: responses.append, serverVersion: "0.0.0")
    server.process(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_work","arguments":{}}}"#)
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot.first)) as? [String: Any])
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    let start = try XCTUnwrap(text.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
    for payload in [structured, textPayload] {
      XCTAssertEqual(payload["scanComplete"] as? Bool, false)
      XCTAssertEqual(payload["scanDiagnostics"] as? [String], [issue.message])
      XCTAssertEqual((payload["entries"] as? [[String: Any]])?.first?["id"] as? String, claim.id)
    }
  }
}
