import Foundation
import XCTest

@testable import LogbookCore

final class HarnessActivityDiscoveryTests: XCTestCase {
  func testTranscriptCutoffSkipsOldIdentityBeforeCheckoutVerification() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let oldPath = fixture.repository.appendingPathComponent("old-working")
    let recentPath = fixture.repository.appendingPathComponent("recent-working")
    let oldDate = Date(timeIntervalSince1970: 100)
    let recentDate = Date(timeIntervalSince1970: 300)
    for (identity, path, date) in [("old", oldPath, oldDate), ("recent", recentPath, recentDate)] {
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(identity)\",\"cwd\":\"\(path.path)\"}}",
        to: fixture.codex.appendingPathComponent("\(identity).jsonl"), modifiedAt: date)
    }
    let entries = QueryLog()
    var discovery = fixture.discovery
    discovery.activityCheckout = { path, root, _ in
      entries.appendPath(path)
      XCTAssertEqual(root, fixture.workspace.path)
      return GitCheckout(
        path: fixture.repository.path, branch: "main", headChangedAt: Date(timeIntervalSince1970: 50),
        verifiedAt: Date(timeIntervalSince1970: 400))
    }
    let scan = discovery.scan(in: [fixture.workspace], since: Date(timeIntervalSince1970: 200))
    XCTAssertEqual(scan.items.map(\.sessionID), ["recent"])
    XCTAssertEqual(scan.items.map(\.activityAt), [recentDate])
    XCTAssertEqual(entries.paths, [canonicalPath(recentPath)])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }

  func testSelectedNestedAliasCreditsHookAndTranscriptUnderBroadRootInBothOrders() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let nested = fixture.repository.appendingPathComponent("nested")
    let working = nested.appendingPathComponent("working")
    let alias = fixture.directory.appendingPathComponent("selected-nested-alias")
    let unselected = fixture.directory.appendingPathComponent("unselected-nested-alias")
    let outside = fixture.directory.appendingPathComponent("outside-repo")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    try initializeRepository(at: outside)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
    try FileManager.default.createSymbolicLink(at: unselected, withDestinationURL: nested)
    try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("escape"), withDestinationURL: outside)
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: fixture.directory.appendingPathComponent("alias.sqlite3"))
    let broad = try store.addWorkspace(path: fixture.workspace.path)
    let selected = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(canonicalWorkspacePath(selected.path), canonicalPath(nested))
    XCTAssertTrue(selected.aliases.contains(alias.path))
    let owner = try registerWork(in: store, sessionID: "alias-owner", repositoryPath: fixture.repository.path, branch: "main")
    let outsideOwner = try registerWork(in: store, sessionID: "alias-owner", repositoryPath: outside.path, branch: "main")
    let transcript = fixture.codex.appendingPathComponent("selected-nested.jsonl")
    let activityAt = fixtureRuntime.now()
    for (index, order) in [[broad.id, selected.id], [selected.id, broad.id]].enumerated() {
      try store.reorderWorkspaces(ids: order)
      let roots = try store.listWorkspaces()
      XCTAssertEqual(roots.map(\.id), order)
      clock.set(activityAt.addingTimeInterval(Double(index + 1) * 60))
      for path in [unselected.appendingPathComponent("working").path, alias.appendingPathComponent("escape").path] {
        XCTAssertTrue(try store.observeActivity(sessionID: "alias-owner", harness: "codex", workingDirectory: path).isEmpty)
        try write(
          "{\"type\":\"session_meta\",\"payload\":{\"id\":\"alias-owner\",\"cwd\":\"\(path)\"}}", to: transcript, modifiedAt: activityAt)
        XCTAssertTrue(fixture.discovery.scan(in: roots, since: .distantPast).items.isEmpty)
      }
      let path = alias.appendingPathComponent("working").path
      let updates = try store.observeActivity(sessionID: "alias-owner", harness: "codex", workingDirectory: path)
      XCTAssertEqual(updates.map(\.id), [owner.id], "Selected nested alias hook needs broad checkout ancestry")
      XCTAssertEqual(
        try XCTUnwrap(store.item(id: owner.id).harnessActivityAt).timeIntervalSince1970, clock().timeIntervalSince1970, accuracy: 0.000001)
      XCTAssertEqual(try store.item(id: owner.id).heartbeatAt, owner.heartbeatAt)
      XCTAssertNil(try store.item(id: outsideOwner.id).harnessActivityAt)
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"alias-owner\",\"cwd\":\"\(path)\"}}", to: transcript, modifiedAt: activityAt)
      let scan = fixture.discovery.scan(in: roots, since: .distantPast)
      XCTAssertEqual(
        scan.items.map(\.sessionID), ["alias-owner"], "Selected nested alias transcript needs broad checkout ancestry: \(scan.diagnostics)")
      XCTAssertEqual(scan.items.first?.workingDirectory, canonicalPath(working))
      XCTAssertEqual(try XCTUnwrap(scan.items.first?.verifiedCheckout).path, fixture.repository.path)
      let reconciled = ActivityReconciler().merge(
        items: [owner, outsideOwner], discoveries: [], harnessActivity: scan.items, workspaces: roots, evaluatedAt: clock())
      XCTAssertEqual(
        try XCTUnwrap(reconciled.first { $0.id == owner.id }?.observedActivityAt).timeIntervalSince1970, activityAt.timeIntervalSince1970,
        accuracy: 0.000001)
      XCTAssertNil(reconciled.first { $0.id == outsideOwner.id }?.observedActivityAt)
    }
  }

  func testHistoricalTranscriptRejectsRegularMarkerRetargetWithStableOldHeadAndSameBranch() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let oldAdministration = fixture.directory.appendingPathComponent("old-administration")
    let newer = fixture.directory.appendingPathComponent("newer")
    let marker = fixture.repository.appendingPathComponent(".git")
    try FileManager.default.moveItem(at: marker, to: oldAdministration)
    try initializeRepository(at: newer)
    let newAdministration = newer.appendingPathComponent(".git")
    try Data("gitdir: \(oldAdministration.path)\n".utf8).write(to: marker)
    let oldDirectory = try OwnedDirectory.open(path: oldAdministration.path)
    let oldHead = try Data(contentsOf: oldAdministration.appendingPathComponent("HEAD"))
    let activityAt = Date(timeIntervalSince1970: 200)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("binding.jsonl"), modifiedAt: activityAt)
    var discovery = fixture.discovery
    discovery.checkoutDiscovery.headInformation = { administration in
      guard var information = try administration.information(named: "HEAD") else { return nil }
      information.st_mtimespec.tv_sec = administration.url.path == oldAdministration.path ? 100 : 300
      information.st_ctimespec.tv_sec = information.st_mtimespec.tv_sec
      information.st_mtimespec.tv_nsec = 0
      information.st_ctimespec.tv_nsec = 0
      return information
    }
    discovery.checkoutDiscovery.markerInformation = { directory in
      guard var information = try directory.information(named: ".git") else { return nil }
      information.st_mtimespec = timespec(tv_sec: 100, tv_nsec: 0)
      information.st_ctimespec = information.st_mtimespec
      return information
    }
    let control = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(control.items.map(\.sessionID), ["owner"])
    XCTAssertEqual(control.items.first?.verifiedCheckout?.branch, "main")
    let log = QueryLog()
    let capture = discovery.checkoutDiscovery.capture
    discovery.checkoutDiscovery.capture = { query in
      let output = try capture(query)
      log.append(query)
      if query.arguments == ["symbolic-ref", "--quiet", "HEAD"] && log.queries.filter({ $0.arguments == query.arguments }).count == 2 {
        try Data("gitdir: \(newAdministration.path)\n".utf8).write(to: marker)
      }
      return output
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty, "retargeted binding must withhold historical transcript")
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("No verifiable Git checkout") && $0.contains("binding.jsonl") })
    XCTAssertTrue(oldDirectory.matchesCurrentPath)
    XCTAssertEqual(try Data(contentsOf: oldAdministration.appendingPathComponent("HEAD")), oldHead)
    let stableNewBinding = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(stableNewBinding.items.isEmpty, "transcript predates newer administration HEAD")
  }

  func testNestedSelectedWorkspaceOrderKeepsNearestGitCheckoutForTranscript() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let nested = fixture.repository.appendingPathComponent("nested/working", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let nestedWorkspace = WorkspaceRoot(id: "nested", path: nested.path, name: "nested", addedAt: fixtureRuntime.now())
    let transcript = fixture.codex.appendingPathComponent("nested-order.jsonl")
    let activityAt = fixtureRuntime.now()
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"nested-order\",\"cwd\":\"\(nested.path)\"}}", to: transcript, modifiedAt: activityAt
    )

    let checkout = try XCTUnwrap(
      fixture.discovery.checkoutDiscovery.activityCheckout(
        at: nested.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(checkout.path, fixture.repository.path)
    XCTAssertEqual(checkout.branch, "main")
    XCTAssertLessThanOrEqual(try XCTUnwrap(checkout.headChangedAt), activityAt)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(checkout.verifiedAt), activityAt)

    for (name, workspaces) in [
      ("broader only", [fixture.workspace]), ("broader first", [fixture.workspace, nestedWorkspace]),
      ("nested first", [nestedWorkspace, fixture.workspace]),
    ] {
      let scan = fixture.discovery.scan(in: workspaces, since: activityAt.addingTimeInterval(-60))
      XCTAssertEqual(scan.items.map(\.sessionID), ["nested-order"], "\(name): \(scan.diagnostics)")
      XCTAssertEqual(scan.items.first?.workingDirectory, canonicalWorkspacePath(nested.path), name)
      XCTAssertEqual(scan.items.first?.verifiedCheckout?.path, fixture.repository.path, name)
      XCTAssertEqual(scan.items.first?.verifiedCheckout?.branch, "main", name)
    }
  }

  func testOnlyResolvedSelectedTranscriptPathsEnterCheckoutDiscovery() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let selected = URL(fileURLWithPath: fixture.workspace.path)
    let selectedAlias = fixture.directory.appendingPathComponent("selected-alias")
    let unselectedAlias = fixture.directory.appendingPathComponent("unselected-alias")
    let escaping = selected.appendingPathComponent("escaping")
    let outside = fixture.directory.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: selected)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: selected)
    try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: outside)
    let workspace = WorkspaceRoot(
      id: fixture.workspace.id, path: fixture.workspace.path, name: fixture.workspace.name, addedAt: fixture.workspace.addedAt,
      aliases: [selectedAlias.path])
    let transcript = fixture.codex.appendingPathComponent("authorization.jsonl")
    for (name, path, expectedQueries) in [
      ("missing", selected.appendingPathComponent("missing").path, 0),
      ("unselected", unselectedAlias.appendingPathComponent("repo").path, 0), ("escaping", escaping.path, 0),
      ("selected", fixture.repository.path, 1), ("alias", selectedAlias.appendingPathComponent("repo").path, 1),
    ] {
      let date = fixtureRuntime.now()
      try write("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(name)\",\"cwd\":\"\(path)\"}}", to: transcript, modifiedAt: date)
      let log = QueryLog()
      let entries = QueryLog()
      var discovery = fixture.discovery
      discovery.activityCheckout = { workingDirectory, _, _ in
        entries.appendPath(workingDirectory)
        return nil
      }
      discovery.checkoutDiscovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          log.append(query)
          return SubprocessOutput(status: 1, standardOutput: Data(), standardError: Data())
        })
      let scan = discovery.scan(in: [workspace], since: date.addingTimeInterval(-60))
      if name == "missing" {
        XCTAssertEqual(scan.diagnostics, ["Could not resolve working directory \(path) for harness session authorization.jsonl"])
      } else if expectedQueries == 0 {
        XCTAssertTrue(scan.diagnostics.isEmpty, "\(name): \(scan.diagnostics)")
      }
      XCTAssertEqual(entries.paths.count, expectedQueries, name)
      XCTAssertEqual(log.queries.count, expectedQueries, name)
      if expectedQueries > 0 {
        XCTAssertEqual(entries.paths[0], canonicalWorkspacePath(fixture.repository.path), name)
        XCTAssertEqual(macOSRootAlias(log.queries[0].directory.path), canonicalWorkspacePath(fixture.repository.path), name)
      }
    }
    let currentDirectory = FileManager.default.currentDirectoryPath
    let relativeAlias =
      Array(repeating: "..", count: URL(fileURLWithPath: currentDirectory).pathComponents.count - 1).joined(separator: "/")
      + selectedAlias.path
    for malformedAlias in [relativeAlias, selectedAlias.path + "\0suffix"] {
      let malformedWorkspace = WorkspaceRoot(
        id: workspace.id, path: workspace.path, name: workspace.name, addedAt: workspace.addedAt, aliases: [malformedAlias])
      let date = fixtureRuntime.now()
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"malformed\",\"cwd\":\"\(selectedAlias.appendingPathComponent("repo").path)\"}}",
        to: transcript, modifiedAt: date)
      let scan = fixture.discovery.scan(in: [malformedWorkspace], since: date.addingTimeInterval(-60))
      XCTAssertTrue(scan.items.isEmpty, malformedAlias)
    }
  }

  func testSelectedMissingTranscriptReportsExactOmissionAndKeepsValidSiblingWhileIgnoringUnselectedMetadata() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let missing = URL(fileURLWithPath: fixture.workspace.path).appendingPathComponent("missing")
    let unrelated = fixture.directory.appendingPathComponent("unselected-missing")
    let date = fixtureRuntime.now()
    for (name, path) in [("missing", missing.path), ("valid", fixture.repository.path), ("unrelated", unrelated.path)] {
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(name)\",\"cwd\":\"\(path)\"}}",
        to: fixture.codex.appendingPathComponent("\(name).jsonl"), modifiedAt: date)
    }
    let entries = QueryLog()
    let queries = QueryLog()
    var discovery = fixture.discovery
    let capture = discovery.checkoutDiscovery.capture
    discovery.activityCheckout = { workingDirectory, _, _ in
      entries.appendPath(workingDirectory)
      XCTAssertEqual(workingDirectory, canonicalWorkspacePath(fixture.repository.path))
      return nil
    }
    discovery.checkoutDiscovery.capture = { query in
      queries.append(query)
      XCTAssertEqual(macOSRootAlias(query.directory.path), canonicalWorkspacePath(fixture.repository.path))
      return try capture(query)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-60))
    XCTAssertEqual(scan.diagnostics, ["Could not resolve working directory \(missing.path) for harness session missing.jsonl"])
    XCTAssertEqual(entries.paths, [canonicalWorkspacePath(fixture.repository.path)])
    XCTAssertFalse(queries.queries.isEmpty, "Valid sibling must retain native checkout verification")
    let activity = try XCTUnwrap(scan.items.first)
    XCTAssertEqual(scan.items.count, 1)
    XCTAssertEqual(activity.sessionID, "valid")
    XCTAssertEqual(activity.workingDirectory, canonicalWorkspacePath(fixture.repository.path))
    XCTAssertNil(activity.branch)
    XCTAssertEqual(activity.verifiedCheckout?.branch, "main")
    XCTAssertEqual(activity.activityAt.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.000_001)
  }

  func testRelativeTranscriptWorkingDirectoryIsUnusableForBothHarnesses() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let originalDirectory = FileManager.default.currentDirectoryPath
    let relativeRepository =
      Array(repeating: "..", count: URL(fileURLWithPath: originalDirectory).pathComponents.count - 1).joined(separator: "/")
      + fixture.repository.path
    XCTAssertEqual(
      URL(fileURLWithPath: relativeRepository, relativeTo: URL(fileURLWithPath: originalDirectory, isDirectory: true)).standardizedFileURL
        .path, fixture.repository.path)
    let date = fixtureRuntime.now()
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"relative-codex\",\"cwd\":\"\(relativeRepository)\"}}",
      to: fixture.codex.appendingPathComponent("relative.jsonl"), modifiedAt: date)
    try write(
      "{\"type\":\"user\",\"sessionId\":\"relative-claude\",\"cwd\":\"\(relativeRepository)\"}",
      to: fixture.claude.appendingPathComponent("relative.jsonl"), modifiedAt: date)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"absolute\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("absolute.jsonl"), modifiedAt: date)
    let log = QueryLog()
    var discovery = fixture.discovery
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        let output =
          query.arguments == ["rev-parse", "--absolute-git-dir"]
          ? fixture.repository.appendingPathComponent(".git").path
          : query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
      })
    let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-60))
    XCTAssertEqual(scan.items.map(\.sessionID), ["absolute"])
    XCTAssertEqual(scan.diagnostics.count { $0.contains("Unusable harness session working directory") }, 2)
    XCTAssertEqual(log.queries.count, 5)
  }

  func testRedirectedStoredWorkspaceWithholdsHarnessActivityBeforeGitQueries() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let outside = fixture.directory.appendingPathComponent("outside")
    let outsideRepository = outside.appendingPathComponent("repo")
    try initializeRepository(at: outsideRepository)
    let selected = URL(fileURLWithPath: fixture.workspace.path)
    let moved = fixture.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: selected, to: moved)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: outside)
    let date = fixtureRuntime.now()
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(selected.appendingPathComponent("repo").path)\"}}",
      to: fixture.codex.appendingPathComponent("outside.jsonl"), modifiedAt: date)
    let log = QueryLog()
    var discovery = fixture.discovery
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        throw NSError(domain: "UnexpectedGitVerification", code: 1)
      })
    let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-60))
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("unavailable or redirected") })
    XCTAssertTrue(log.queries.isEmpty)
  }

  func testRedirectedParentOfStoredWorkspaceWithholdsHarnessActivity() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let parent = fixture.directory.appendingPathComponent("parent")
    let selected = parent.appendingPathComponent("selected")
    let outsideParent = fixture.directory.appendingPathComponent("outside-parent")
    let outsideRepository = outsideParent.appendingPathComponent("selected/repo")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    try initializeRepository(at: outsideRepository)
    let root = WorkspaceRoot(id: "stored", path: selected.path, name: "selected", addedAt: fixtureRuntime.now())
    try FileManager.default.removeItem(at: parent)
    try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outsideParent)
    let date = fixtureRuntime.now()
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(selected.appendingPathComponent("repo").path)\"}}",
      to: fixture.codex.appendingPathComponent("parent.jsonl"), modifiedAt: date)
    let log = QueryLog()
    var discovery = fixture.discovery
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        throw NSError(domain: "UnexpectedGitVerification", code: 1)
      })
    let scan = discovery.scan(in: [root], since: date.addingTimeInterval(-60))
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("unavailable or redirected") })
    XCTAssertTrue(log.queries.isEmpty)
  }

  func testHistoricalCheckoutRejectsRelativeAdminAndMalformedGitOutput() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let renamed = fixture.repository.deletingLastPathComponent().appendingPathComponent("repo\u{FFFD}")
    try FileManager.default.moveItem(at: fixture.repository, to: renamed)
    let replacementAdmin = renamed.appendingPathComponent(".git-\u{FFFD}")
    try FileManager.default.createDirectory(at: replacementAdmin, withIntermediateDirectories: true)
    try Data("ref: refs/heads/feature/\u{FFFD}\n".utf8).write(to: replacementAdmin.appendingPathComponent("HEAD"))
    let currentDirectory = FileManager.default.currentDirectoryPath
    let relativeAdmin =
      Array(repeating: "..", count: URL(fileURLWithPath: currentDirectory).pathComponents.count - 1).joined(separator: "/")
      + replacementAdmin.path
    XCTAssertEqual(
      URL(fileURLWithPath: relativeAdmin, relativeTo: URL(fileURLWithPath: currentDirectory, isDirectory: true)).standardizedFileURL.path,
      replacementAdmin.path)
    let malformedRoot = Data(renamed.path.dropLast().utf8) + Data([0xFF, 0x0A])
    let malformedBranch = Data("refs/heads/feature/".utf8) + Data([0xFF, 0x0A])
    let malformedAdmin = Data(replacementAdmin.path.dropLast().utf8) + Data([0xFF, 0x0A])
    for (failure, expectedQueries) in [
      ("relative-admin", 3), ("root-utf8", 1), ("branch-utf8", 2), ("admin-utf8", 3), ("repeated-branch-utf8", 4),
      ("admin-requery-utf8", 5), ("control", 5),
    ] {
      let log = QueryLog()
      let discovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          log.append(query)
          let occurrence = log.queries.filter { $0.arguments == query.arguments }.count
          let output: Data
          switch query.arguments {
          case ["rev-parse", "--show-toplevel"]: output = failure == "root-utf8" ? malformedRoot : Data("\(renamed.path)\n".utf8)
          case ["symbolic-ref", "--quiet", "HEAD"]:
            let malformed = (failure == "branch-utf8" && occurrence == 1) || (failure == "repeated-branch-utf8" && occurrence == 2)
            output = malformed ? malformedBranch : Data("refs/heads/feature/\u{FFFD}\n".utf8)
          case ["rev-parse", "--absolute-git-dir"]:
            let malformed = (failure == "admin-utf8" && occurrence == 1) || (failure == "admin-requery-utf8" && occurrence == 2)
            output =
              failure == "relative-admin"
              ? Data("\(relativeAdmin)\n".utf8) : malformed ? malformedAdmin : Data("\(replacementAdmin.path)\n".utf8)
          default:
            XCTFail("Unexpected query: \(query.arguments)")
            output = Data()
          }
          return SubprocessOutput(status: 0, standardOutput: output, standardError: Data())
        })
      let checkout = try discovery.activityCheckout(
        at: renamed.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      if failure == "control" {
        XCTAssertEqual(checkout?.branch, "feature/\u{FFFD}")
        XCTAssertNotNil(checkout?.headChangedAt)
      } else {
        XCTAssertNil(checkout, failure)
      }
      XCTAssertEqual(log.queries.count, expectedQueries, failure)
    }
  }
  // The lock protects captured queries shared by the injected capture callback and assertions.
  private final class QueryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [GitCheckoutQuery] = []
    private var workingPaths: [String] = []
    func append(_ query: GitCheckoutQuery) { lock.withLock { values.append(query) } }
    func appendPath(_ path: String) { lock.withLock { workingPaths.append(path) } }
    var queries: [GitCheckoutQuery] { lock.withLock { values } }
    var paths: [String] { lock.withLock { workingPaths } }
  }
  // The lock serializes the sequence index used by the injected date lookup.
  private final class DateSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Date?]

    init(_ dates: [Date?]) { self.dates = dates }

    func next(_: URL) -> Date? { lock.withLock { dates.removeFirst() } }
  }

  // The lock serializes the injected scan dates and the checkout change between activity reads.
  private final class CheckoutChangeDates: @unchecked Sendable {
    private let lock = NSLock()
    private let head: URL
    private let oldDate: Date
    private let clock: TestDateProvider
    private let checkout: @Sendable () throws -> GitCheckout
    private let advanceMetadata: Bool
    private var reads = 0

    init(head: URL, oldDate: Date, clock: TestDateProvider, advanceMetadata: Bool, checkout: @escaping @Sendable () throws -> GitCheckout) {
      self.head = head
      self.oldDate = oldDate
      self.clock = clock
      self.advanceMetadata = advanceMetadata
      self.checkout = checkout
    }

    func next(_: URL) throws -> Date? {
      try lock.withLock {
        reads += 1
        if reads == 4 {
          try Data("ref: refs/heads/feature/new\n".utf8).write(to: head)
          if advanceMetadata {
            try FileManager.default.setAttributes(
              [.modificationDate: clock().addingTimeInterval(60)], ofItemAtPath: head.deletingLastPathComponent().path)
          }
          let lowerBound = try XCTUnwrap(checkout().headChangedAt)
          let newer = max(lowerBound, clock()).addingTimeInterval(1)
          clock.set(newer.addingTimeInterval(1))
          return newer
        }
        return oldDate
      }
    }
  }

  func testDiscoversRecentCodexAndClaudeSessionMetadataInsideWorkspaces() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let codexFile = fixture.codex.appendingPathComponent("2026/09/05/rollout.jsonl")
    try write(
      """
      {"type":"session_meta","payload":{"id":"codex-session","cwd":"\(fixture.repository.path)"}}
      {"type":"response_item","payload":{"type":"message","content":"ignored"}}
      """, to: codexFile, modifiedAt: now.addingTimeInterval(-20))

    let claudeFile = fixture.claude.appendingPathComponent("project/claude-session.jsonl")
    try write(
      """
      {"type":"custom-title","sessionId":"claude-session","customTitle":"Selected export chat"}
      {"type":"ai-title","sessionId":"claude-session","aiTitle":"Generated name"}
      {"type":"custom-title","sessionId":"other-session","customTitle":"Different chat"}
      {"type":"custom-title","sessionId":"claude-session","isSidechain":true,"customTitle":"Sidechain"}
      {"type":"queue-operation","sessionId":"claude-session","content":"ignored"}
      {"type":"user","sessionId":"claude-session","cwd":"\(fixture.repository.path)","gitBranch":" feature/export ","message":{"content":"ignored"}}
      """, to: claudeFile, modifiedAt: now.addingTimeInterval(-10))

    var discovery = fixture.discovery
    discovery.activityCheckout = { path, _, _ in
      GitCheckout(path: path, branch: "main", headChangedAt: now.addingTimeInterval(-60), verifiedAt: now)
    }
    let activities = discovery.discover(in: [fixture.workspace], since: now.addingTimeInterval(-60))

    XCTAssertEqual(activities.map(\.sessionID), ["claude-session", "codex-session"])
    XCTAssertEqual(activities.map(\.sessionTitle), ["Selected export chat", nil])
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.repository.appendingPathComponent("titles.sqlite3"))
    let named = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "first")
    let other = try registerWork(in: store, sessionID: "other", harness: "claude-code", branch: "second")
    let sameIDOtherHarness = try registerWork(in: store, sessionID: named.sessionID, harness: "grok", branch: "third")
    let projected = ActivityReconciler().merge(
      items: [named, other, sameIDOtherHarness], discoveries: [], harnessActivity: activities, evaluatedAt: now)
    XCTAssertEqual(projected.map(\.sessionTitle), ["Selected export chat", nil, nil])
    XCTAssertNil(try store.item(id: named.id).sessionTitle)

    XCTAssertEqual(activities.map(\.activityAt), [now.addingTimeInterval(-10), now.addingTimeInterval(-20)])
    XCTAssertEqual(activities.first { $0.sessionID == "codex-session" }?.workingDirectory, canonicalWorkspacePath(fixture.repository.path))
    XCTAssertNil(activities.first { $0.sessionID == "codex-session" }?.branch)
    XCTAssertEqual(
      activities.first { $0.sessionID == "claude-session" }.map { Data(($0.branch ?? "").utf8) }, Data(" feature/export ".utf8))
  }

  func testProjectedTitlesRequirePastVerifiedObservationsAndPreserveSavedTitles() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = fixtureRuntime.now()
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("titles.sqlite3"))
    let ids = ["valid", "future", "unverified", "saved"]
    let items = try ids.map { id in
      try store.register(
        WorkRegistration(
          sessionID: id, harness: "claude-code", sessionTitle: id == "saved" ? "Saved" : nil, repositoryPath: fixture.repository.path,
          branch: id, summary: "Work"))
    }
    let before = try mailboxFixtureBytes(store.snapshot().items)
    let observations = ids.map { id in
      DetectedHarnessActivity(
        sessionID: id, harness: "claude-code", workingDirectory: fixture.repository.path,
        activityAt: now.addingTimeInterval(id == "future" ? 1 : -1),
        verifiedCheckout: id == "unverified"
          ? nil : GitCheckout(path: fixture.repository.path, branch: id, headChangedAt: now.addingTimeInterval(-60), verifiedAt: now),
        sessionTitle: "Discovered " + id)
    }
    let projected = ActivityReconciler().merge(items: items, discoveries: [], harnessActivity: observations, evaluatedAt: now)
    XCTAssertEqual(projected.map(\.sessionTitle), ["Discovered valid", nil, nil, "Saved"])
    XCTAssertEqual(try mailboxFixtureBytes(store.snapshot().items), before)
  }

  func testClaudeTitleTailSelectsLatestCustomOrGeneratedRenameWithinBound() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = fixtureRuntime.now()
    var discovery = fixture.discovery
    discovery.activityCheckout = { path, _, _ in
      GitCheckout(path: path, branch: "main", headChangedAt: now.addingTimeInterval(-60), verifiedAt: now)
    }
    func title(_ id: String, _ type: String, _ value: String) -> String {
      "{\"type\":\"\(type)-title\",\"sessionId\":\"\(id)\",\"\(type == "custom" ? "customTitle" : "aiTitle")\":\"\(value)\"}\n"
    }
    for extra in [0, 7] {
      for kind in ["custom", "ai", "outside"] {
        let id = "\(kind)-\(extra)"
        let metadata = "{\"type\":\"user\",\"sessionId\":\"\(id)\",\"cwd\":\"\(fixture.repository.path)\"}\n"
        let outside = title(id, "custom", "Outside tail")
        let renames = kind == "outside" ? "" : title(id, kind, "Old rename") + title(id, kind, "Latest rename")
        let generated = kind == "custom" ? title(id, "ai", "Newer generated") : ""
        // Retain exactly the tail bound, then move the boundary into a partial leading record.
        let tail = renames + generated + String(repeating: " ", count: 65_536 - (renames + generated).utf8.count - extra)
        try write(
          metadata + outside + String(repeating: "x", count: 40) + "\n" + tail,
          to: fixture.claude.appendingPathComponent("project/\(id).jsonl"), modifiedAt: now)
      }
    }
    let activities = discovery.discover(in: [fixture.workspace], since: now.addingTimeInterval(-60))
    XCTAssertEqual(activities.count, 6)
    for activity in activities {
      XCTAssertEqual(activity.sessionTitle, activity.sessionID.hasPrefix("outside") ? nil : "Latest rename", activity.sessionID)
    }
  }

  func testClaudeInvalidAutomaticTitlesRetainActivity() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = fixtureRuntime.now()
    var discovery = fixture.discovery
    discovery.activityCheckout = { path, _, _ in
      GitCheckout(path: path, branch: "main", headChangedAt: now.addingTimeInterval(-60), verifiedAt: now)
    }
    let titles: [Any] = ["two\nlines", "embedded\u{0001}control", String(repeating: "é", count: 257), 42, "Valid"]
    for kind in ["custom", "ai"] {
      for (index, title) in titles.enumerated() {
        let id = "\(kind)-title-\(index)"
        let records: [[String: Any]] = [
          ["type": "user", "sessionId": id, "cwd": fixture.repository.path],
          ["type": "\(kind)-title", "sessionId": id, kind == "custom" ? "customTitle" : "aiTitle": title],
        ]
        let text = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(
          separator: "\n")
        try write(text, to: fixture.claude.appendingPathComponent("project/\(id).jsonl"), modifiedAt: now)
      }
    }
    let activities = discovery.discover(in: [fixture.workspace], since: now.addingTimeInterval(-60))
    XCTAssertEqual(Set(activities.map(\.sessionID)), Set(["custom", "ai"].flatMap { kind in (0...4).map { "\(kind)-title-\($0)" } }))
    for activity in activities { XCTAssertEqual(activity.sessionTitle, activity.sessionID.hasSuffix("-4") ? "Valid" : nil) }
  }

  func testIgnoresOldOutsideMalformedSymlinkedAndSubagentSessions() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = fixtureRuntime.now()
    let outside = fixture.directory.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"old\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("old.jsonl"), modifiedAt: now.addingTimeInterval(-120))
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(outside.path)\"}}",
      to: fixture.codex.appendingPathComponent("outside.jsonl"), modifiedAt: now)
    try write("not json", to: fixture.codex.appendingPathComponent("malformed.jsonl"), modifiedAt: now)

    let source = outside.appendingPathComponent("source.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"symlink\",\"cwd\":\"\(fixture.repository.path)\"}}", to: source, modifiedAt: now)
    try FileManager.default.createSymbolicLink(at: fixture.codex.appendingPathComponent("linked.jsonl"), withDestinationURL: source)

    try write(
      "{\"type\":\"user\",\"sessionId\":\"agent\",\"cwd\":\"\(fixture.repository.path)\",\"gitBranch\":\"feature/agent\"}",
      to: fixture.claude.appendingPathComponent("project/session/subagents/agent.jsonl"), modifiedAt: now)

    let scan = fixture.discovery.scan(in: [fixture.workspace], since: now.addingTimeInterval(-60))
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("malformed.jsonl") })
    XCTAssertTrue(fixture.discovery.discover(in: [], since: .distantPast).isEmpty)
  }

  func testKeepsNewestFileWhenAHarnessSessionHasMultipleTranscripts() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let record = "{\"type\":\"session_meta\",\"payload\":{\"session_id\":\"same-session\",\"cwd\":\"\(fixture.repository.path)\"}}"
    let oldest = now.addingTimeInterval(-600)
    let newest = now.addingTimeInterval(-60)
    try write(record, to: fixture.codex.appendingPathComponent("first.jsonl"), modifiedAt: oldest)
    try write(record, to: fixture.codex.appendingPathComponent("second.jsonl"), modifiedAt: newest)
    var discovery = fixture.discovery
    discovery.activityCheckout = { path, _, _ in
      GitCheckout(path: path, branch: "main", headChangedAt: now.addingTimeInterval(-1_000), verifiedAt: now)
    }

    let scan = discovery.scan(in: [fixture.workspace], since: now.addingTimeInterval(-1_000))
    let activities = scan.items

    XCTAssertEqual(activities.count, 1)
    XCTAssertEqual(activities[0].id, "codex:same-session")
    XCTAssertTrue(scan.diagnostics.isEmpty)
    XCTAssertEqual(activities[0].activityAt, newest)
  }

  func testFinalUnterminatedMetadataRecordIsRead() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("unterminated.jsonl")
    let record = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"unterminated\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try Data(record.utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: fixtureRuntime.now()], ofItemAtPath: file.path)
    let scan = fixture.discovery.scan(in: [fixture.workspace], since: fixtureRuntime.now().addingTimeInterval(-60))
    XCTAssertEqual(scan.items.map(\.sessionID), ["unterminated"])
    XCTAssertTrue(scan.diagnostics.isEmpty)
  }

  func testMalformedRecordBeforeValidMetadataKeepsTheScanIncomplete() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("recovered.jsonl")
    try write(
      """
      not json
      {"type":"session_meta","payload":{"id":"recovered","cwd":"\(fixture.repository.path)"}}
      """, to: file, modifiedAt: fixtureRuntime.now())

    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(scan.items.map(\.sessionID), ["recovered"])
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Malformed") && $0.contains("recovered.jsonl") })
  }

  func testMalformedPrefixBeforeUnterminatedMetadataRecoversExactSessionAndDiagnostic() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("recovered-eof.jsonl")
    let record = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"recovered-eof\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try (Data([0xFF, 0x0A]) + Data(record.utf8)).write(to: file)

    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(scan.items.map(\.sessionID), ["recovered-eof"])
    XCTAssertEqual(scan.diagnostics, ["Malformed harness session metadata in recovered-eof.jsonl"])
  }

  func testFinalUndecodableUnterminatedRecordReportsExactMalformedDiagnostic() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("undecodable-eof.jsonl")
    try Data([0xFF]).write(to: file)

    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertEqual(scan.diagnostics, ["Malformed harness session metadata in undecodable-eof.jsonl"])
  }

  func testValidRecordsWithoutSessionMetadataKeepTheScanIncomplete() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("unknown.jsonl")
    try write("{\"type\":\"response_item\",\"payload\":{\"type\":\"message\"}}", to: file, modifiedAt: fixtureRuntime.now())

    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("No recognizable") && $0.contains("unknown.jsonl") })
  }

  func testMetadataBeyondReadLimitIsOmittedWithDiagnostic() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("oversized.jsonl")
    let metadata = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"late\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try Data((String(repeating: "x", count: 2 * 1_024 * 1_024) + "\n" + metadata).utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: fixtureRuntime.now()], ofItemAtPath: file.path)
    let scan = fixture.discovery.scan(in: [fixture.workspace], since: fixtureRuntime.now().addingTimeInterval(-60))
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("read limit") })
  }

  func testAbsentSessionStoreIsSilentButInaccessibleRootIsReported() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let absent = fixture.directory.appendingPathComponent("absent")
    let missingScan = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: absent, claudeProjectsURL: fixture.claude).scan(
      in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(missingScan.diagnostics.isEmpty)

    let inaccessible = fixture.directory.appendingPathComponent("broken-sessions")
    try FileManager.default.createSymbolicLink(at: inaccessible, withDestinationURL: absent)
    let inaccessibleScan = HarnessActivityDiscovery(
      runtime: fixtureRuntime, codexSessionsURL: inaccessible, claudeProjectsURL: fixture.claude
    ).scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(
      inaccessibleScan.issues,
      [
        ScanDiagnostic(
          message: "Refusing redirected harness session store at \(inaccessible.path)", kind: .activity,
          scope: .harnessStore(inaccessible.path))
      ])
  }

  func testSessionStoreDisappearingAfterMetadataCheckIsDiagnosed() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    var discovery = fixture.discovery
    discovery.storeWillOpen = { store in
      guard store.path == fixture.codex.path else { return }
      try? FileManager.default.removeItem(at: store)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(
      scan.diagnostics.contains { $0.contains("Could not inspect or refusing redirected harness sessions at \(fixture.codex.path)") })
  }

  func testRedirectedSessionStoreRootAndAncestorAreRefused() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let transcript = fixture.codex.appendingPathComponent("valid.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"valid\",\"cwd\":\"\(fixture.repository.path)\"}}", to: transcript,
      modifiedAt: fixtureRuntime.now())
    XCTAssertEqual(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["valid"])

    let rootAlias = fixture.directory.appendingPathComponent("root-alias")
    try FileManager.default.createSymbolicLink(at: rootAlias, withDestinationURL: fixture.codex)
    let ancestorAlias = fixture.directory.appendingPathComponent("ancestor-alias")
    let targetParent = fixture.directory.appendingPathComponent("target-parent", isDirectory: true)
    try FileManager.default.createDirectory(at: targetParent, withIntermediateDirectories: true)
    let ancestorStore = targetParent.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: ancestorStore, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: transcript, to: ancestorStore.appendingPathComponent("valid.jsonl"))
    try FileManager.default.createSymbolicLink(at: ancestorAlias, withDestinationURL: targetParent)
    for redirected in [rootAlias, ancestorAlias.appendingPathComponent("sessions")] {
      let scan = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: redirected, claudeProjectsURL: fixture.claude).scan(
        in: [fixture.workspace], since: .distantPast)
      XCTAssertTrue(scan.items.isEmpty)
      XCTAssertEqual(
        scan.issues,
        [
          ScanDiagnostic(
            message: "Refusing redirected harness session store at \(redirected.path)", kind: .activity,
            scope: .harnessStore(redirected.path))
        ])
    }
  }

  func testHarnessChildReplacementAfterClassificationNeverReadsOutsideTranscript() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let child = fixture.codex.appendingPathComponent("year")
    let outside = fixture.directory.appendingPathComponent("outside-transcripts")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: outside.appendingPathComponent("outside.jsonl"), modifiedAt: fixtureRuntime.now())
    var discovery = fixture.discovery
    discovery.childClassified = { candidate in
      guard candidate.path == child.path else { return }
      try? FileManager.default.moveItem(at: child, to: fixture.directory.appendingPathComponent("moved-year"))
      try? FileManager.default.createSymbolicLink(at: child, withDestinationURL: outside)
    }
    discovery.modificationDate = { file in
      XCTFail("Read metadata for \(file.path)")
      return nil
    }
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { _ in
        XCTFail("Queried outside checkout")
        return SubprocessOutput(status: 1, standardOutput: Data(), standardError: Data())
      })
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Could not inspect harness sessions") }, "\(scan.diagnostics)")
  }

  func testReplacedOpenedHarnessStoreRejectsPublication() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let outside = fixture.directory.appendingPathComponent("outside-store")
    let moved = fixture.directory.appendingPathComponent("moved-store")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"inside\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("inside.jsonl"), modifiedAt: fixtureRuntime.now())
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: outside.appendingPathComponent("outside.jsonl"), modifiedAt: fixtureRuntime.now())
    var discovery = fixture.discovery
    discovery.directoryOpened = { opened in
      guard opened.path == fixture.codex.path else { return }
      try? FileManager.default.moveItem(at: fixture.codex, to: moved)
      try? FileManager.default.createSymbolicLink(at: fixture.codex, withDestinationURL: outside)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Harness session store changed during scan") }, "\(scan.diagnostics)")
  }

  func testReplacedHarnessStoreAncestorRejectsPublication() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let parent = fixture.directory.appendingPathComponent("parent")
    let store = parent.appendingPathComponent("sessions")
    let moved = fixture.directory.appendingPathComponent("moved-parent")
    let outside = fixture.directory.appendingPathComponent("outside-parent")
    let outsideStore = outside.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideStore, withIntermediateDirectories: true)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"inside\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: store.appendingPathComponent("inside.jsonl"), modifiedAt: fixtureRuntime.now())
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"outside\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: outsideStore.appendingPathComponent("outside.jsonl"), modifiedAt: fixtureRuntime.now())
    var discovery = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: store, claudeProjectsURL: fixture.claude)
    discovery.directoryOpened = { opened in
      guard opened.path == store.path else { return }
      try? FileManager.default.moveItem(at: parent, to: moved)
      try? FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Harness session store changed during scan") }, "\(scan.diagnostics)")
  }

  func testCleanDefaultCheckoutUsesVerifiedCurrentBranchDespiteDisplayOmission() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try runGit(["checkout", "-b", "feature/old"], at: fixture.repository)
    let (store, databaseDirectory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: databaseDirectory) }
    let old = try registerWork(in: store, sessionID: "old", repositoryPath: fixture.repository.path, branch: "feature/old")
    let current = try registerWork(in: store, sessionID: "current", repositoryPath: fixture.repository.path, branch: "main")
    try runGit(["checkout", "main"], at: fixture.repository)
    let date = fixtureRuntime.now()
    for session in ["old", "current"] {
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(session)\",\"cwd\":\"\(fixture.repository.path)\"}}",
        to: fixture.codex.appendingPathComponent("\(session).jsonl"), modifiedAt: date)
    }
    let display = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [fixture.workspace])
    XCTAssertFalse(display.items.contains { $0.worktreePath == fixture.repository.path && $0.branch == "main" })
    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(scan.items.count, 2)
    XCTAssertTrue(scan.items.allSatisfy { $0.verifiedCheckout?.path == fixture.repository.path && $0.verifiedCheckout?.branch == "main" })
    let merged = ActivityReconciler().merge(
      items: [old, current], discoveries: display.items, harnessActivity: scan.items, workspaces: [fixture.workspace],
      evaluatedAt: fixtureRuntime.now())
    XCTAssertNil(merged.first { $0.id == old.id }?.observedActivityAt)
    XCTAssertEqual(
      try XCTUnwrap(merged.first { $0.id == current.id }?.observedActivityAt).timeIntervalSince1970, date.timeIntervalSince1970,
      accuracy: 0.000_001)
  }

  func testNestedCheckoutUsesVerifiedNearestRepositoryDespiteDisplayOmission() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let nested = fixture.repository.appendingPathComponent("nested")
    try initializeRepository(at: nested)
    try runGit(["config", "status.showUntrackedFiles", "no"], at: fixture.repository)
    let (store, databaseDirectory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: databaseDirectory) }
    let parent = try registerWork(in: store, sessionID: "parent", repositoryPath: fixture.repository.path, branch: "main")
    let child = try registerWork(in: store, sessionID: "child", repositoryPath: nested.path, branch: "main")
    let date = fixtureRuntime.now()
    for session in ["parent", "child"] {
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(session)\",\"cwd\":\"\(nested.path)\"}}",
        to: fixture.codex.appendingPathComponent("\(session).jsonl"), modifiedAt: date)
    }
    let display = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [fixture.workspace])
    XCTAssertFalse(display.items.contains { $0.repositoryPath == nested.path })
    let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(scan.items.count, 2)
    XCTAssertTrue(scan.items.allSatisfy { $0.verifiedCheckout?.path == nested.path && $0.verifiedCheckout?.branch == "main" })
    let merged = ActivityReconciler().merge(
      items: [parent, child], discoveries: [], harnessActivity: scan.items, workspaces: [fixture.workspace],
      evaluatedAt: fixtureRuntime.now())
    XCTAssertNil(merged.first { $0.id == parent.id }?.observedActivityAt)
    XCTAssertEqual(
      try XCTUnwrap(merged.first { $0.id == child.id }?.observedActivityAt).timeIntervalSince1970, date.timeIntervalSince1970,
      accuracy: 0.000001)
  }

  func testCheckoutVerificationQueriesAndRejectsUnavailableOrMalformedResults() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let log = QueryLog()
    let valid = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        return SubprocessOutput(
          status: 0,
          standardOutput: Data((query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main").appending("\n").utf8),
          standardError: Data())
      })
    XCTAssertEqual(
      try valid.checkout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
      GitCheckout(path: fixture.repository.path, branch: "main"))
    XCTAssertEqual(log.queries.map(\.arguments), [["rev-parse", "--show-toplevel"], ["symbolic-ref", "--quiet", "HEAD"]])
    XCTAssertTrue(
      log.queries.allSatisfy {
        $0.directory == fixture.repository && $0.timeout > 0 && $0.timeout <= 3 - SubprocessCapture.readerCleanupReserve
      })

    for (rootStatus, rootPath, branchStatus, branch) in [
      (Int32(1), fixture.repository.path, Int32(0), "refs/heads/main"), (Int32(0), fixture.workspace.path, Int32(0), "refs/heads/main"),
      (Int32(0), fixture.repository.path, Int32(1), "refs/heads/main"), (Int32(0), fixture.repository.path, Int32(0), ""),
    ] {
      let discovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          let root = query.arguments.first == "rev-parse"
          return SubprocessOutput(
            status: root ? rootStatus : branchStatus, standardOutput: Data("\(root ? rootPath : branch)\n".utf8), standardError: Data())
        })
      XCTAssertNil(
        try discovery.checkout(
          at: fixture.repository.path, inside: fixture.workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    }
  }

  func testRedirectedGitMarkerIsRejectedBeforeAnyGitQuery() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let checkout = fixture.repository.deletingLastPathComponent().appendingPathComponent("redirected")
    let external = fixture.directory.appendingPathComponent("external", isDirectory: true)
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent(".git"), withDestinationURL: external)
    let log = QueryLog()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/main\n".utf8), standardError: Data())
      })
    XCTAssertNil(
      try discovery.checkout(
        at: checkout.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertNil(
      try discovery.activityCheckout(
        at: checkout.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertTrue(log.queries.isEmpty)
  }

  func testStableHeadProofAndMissingNonregularOrRedirectedHeadAreWithheld() throws {
    for headState in ["stable", "missing", "directory", "symlink"] {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let head = fixture.repository.appendingPathComponent(".git/HEAD")
      if headState != "stable" {
        try FileManager.default.removeItem(at: head)
        switch headState {
        case "directory": try FileManager.default.createDirectory(at: head, withIntermediateDirectories: false)
        case "symlink":
          let external = fixture.directory.appendingPathComponent("external-head")
          try Data("ref: refs/heads/main\n".utf8).write(to: external)
          try FileManager.default.createSymbolicLink(at: head, withDestinationURL: external)
        default: break
        }
      }
      let log = QueryLog()
      let discovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          log.append(query)
          let output =
            query.arguments == ["rev-parse", "--absolute-git-dir"]
            ? fixture.repository.appendingPathComponent(".git").path
            : query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main"
          return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
        })
      let checkout = try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      if headState == "stable" {
        XCTAssertEqual(checkout?.branch, "main")
        XCTAssertNotNil(checkout?.headChangedAt)
        XCTAssertNotNil(checkout?.verifiedAt)
        XCTAssertEqual(log.queries.count, 5)
      } else {
        XCTAssertNil(checkout, "\(headState) HEAD must not prove historical activity")
      }
    }
  }

  func testHistoricalCheckoutProofRejectsFailedGitDirectoryAndRepeatedBranchQueries() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    for failure in ["git-directory-status", "repeated-branch-status", "repeated-branch-mismatch"] {
      let log = QueryLog()
      let discovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          log.append(query)
          let isAdministration = query.arguments == ["rev-parse", "--absolute-git-dir"]
          let isRepeatedBranch = log.queries.count == 4
          let output =
            isAdministration
            ? fixture.repository.appendingPathComponent(".git").path
            : query.arguments.first == "rev-parse"
              ? fixture.repository.path
              : failure == "repeated-branch-mismatch" && isRepeatedBranch ? "refs/heads/feature/other" : "refs/heads/main"
          let status: Int32 =
            failure == "git-directory-status" && isAdministration || failure == "repeated-branch-status" && isRepeatedBranch ? 1 : 0
          return SubprocessOutput(status: status, standardOutput: Data("\(output)\n".utf8), standardError: Data())
        })
      let checkout = try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      XCTAssertNil(checkout, failure)
      let claim = WorkItem(
        id: "claim", sessionID: "session", harness: "codex", theme: "Theme", repositoryPath: fixture.repository.path,
        repositoryName: "repo", branch: "main", summary: "Work", worktreePath: nil, pullRequestURL: nil, pullRequestState: nil,
        checkStatus: .unknown, status: .active, createdAt: .distantPast, updatedAt: .distantPast, heartbeatAt: .distantPast,
        harnessActivityAt: nil, closedAt: nil)
      let activity = DetectedHarnessActivity(
        sessionID: "session", harness: "codex", workingDirectory: fixture.repository.path, activityAt: fixtureRuntime.now(),
        verifiedCheckout: checkout)
      XCTAssertNil(
        ActivityReconciler().merge(
          items: [claim], discoveries: [], harnessActivity: [activity], workspaces: [fixture.workspace], evaluatedAt: fixtureRuntime.now()
        ).first?.observedActivityAt)
    }
  }

  func testHeadSnapshotChangeWithMatchingBranchIsWithheld() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let head = fixture.repository.appendingPathComponent(".git/HEAD")
    let log = QueryLog()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        if log.queries.count == 4 {
          try Data("ref: refs/heads/main\n".utf8).write(to: head)
          try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: head.path)
        }
        let output =
          query.arguments == ["rev-parse", "--absolute-git-dir"]
          ? fixture.repository.appendingPathComponent(".git").path
          : query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
      })
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(log.queries.count, 5)
  }

  func testStableHeadCtimeAloneSetsHistoricalTranscriptLowerBound() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let activityAt = Date(timeIntervalSince1970: 200)
    let metadata = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try write(metadata, to: fixture.codex.appendingPathComponent("isolated-ctime.jsonl"), modifiedAt: activityAt)
    let ctime = TestDateProvider(Date(timeIntervalSince1970: 100))
    var discovery = fixture.discovery
    discovery.checkoutDiscovery.headInformation = { directory in
      guard var information = try directory.information(named: "HEAD") else { return nil }
      information.st_mtimespec = timespec(tv_sec: 100, tv_nsec: 0)
      information.st_ctimespec = timespec(tv_sec: Int(ctime().timeIntervalSince1970), tv_nsec: 0)
      return information
    }
    discovery.checkoutDiscovery.markerInformation = { directory in
      guard var information = try directory.information(named: ".git") else { return nil }
      information.st_mtimespec = timespec(tv_sec: 100, tv_nsec: 0)
      information.st_ctimespec = information.st_mtimespec
      return information
    }
    let checkout = {
      try discovery.checkoutDiscovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    }
    XCTAssertEqual(try XCTUnwrap(checkout()).headChangedAt, Date(timeIntervalSince1970: 100))
    XCTAssertEqual(discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["owner"])
    ctime.set(Date(timeIntervalSince1970: 300))
    XCTAssertEqual(try XCTUnwrap(checkout()).headChangedAt, Date(timeIntervalSince1970: 300))
    XCTAssertTrue(
      discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty,
      "Stable HEAD ctime after transcript must withhold historical credit independently of marker and mtime")
  }

  func testHeadCtimeChangeWithRestoredMtimeRejectsProofAndOlderTranscript() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let head = fixture.repository.appendingPathComponent(".git/HEAD")
    let nativeHeadDate = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: head.path)[.modificationDate] as? Date)
    let oldMtime = nativeHeadDate.addingTimeInterval(-120)
    try FileManager.default.setAttributes([.modificationDate: oldMtime], ofItemAtPath: head.path)
    let metadata = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try write(metadata, to: fixture.codex.appendingPathComponent("ctime.jsonl"), modifiedAt: nativeHeadDate.addingTimeInterval(-30))
    let log = QueryLog()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        if log.queries.count == 4 {
          try Data("ref: refs/heads/main\n".utf8).write(to: head)
          try FileManager.default.setAttributes([.modificationDate: oldMtime], ofItemAtPath: head.path)
        }
        let output =
          query.arguments == ["rev-parse", "--absolute-git-dir"]
          ? fixture.repository.appendingPathComponent(".git").path
          : query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
      })
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(log.queries.count, 5)
    let stable = try XCTUnwrap(
      fixture.discovery.checkoutDiscovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertGreaterThan(try XCTUnwrap(stable.headChangedAt), oldMtime.addingTimeInterval(30))
    XCTAssertTrue(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty)
  }

  func testScannerWithholdsTranscriptOutsideEitherHeadProofBound() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("bounds.jsonl")
    let metadata = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"bounded\",\"cwd\":\"\(fixture.repository.path)\"}}"
    try write(metadata, to: file, modifiedAt: fixtureRuntime.now())
    let proof = try XCTUnwrap(
      fixture.discovery.checkoutDiscovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    for date in [try XCTUnwrap(proof.headChangedAt).addingTimeInterval(-1), fixtureRuntime.now().addingTimeInterval(3_600)] {
      var discovery = fixture.discovery
      discovery.modificationDate = { _ in date }
      XCTAssertTrue(discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty)
    }
    var discovery = fixture.discovery
    discovery.modificationDate = { _ in fixtureRuntime.now() }
    XCTAssertEqual(discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["bounded"])
  }

  func testScannerRequiresBothHistoricalProofDatesWithFixedTranscript() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"fixed-proof\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("fixed-proof.jsonl"), modifiedAt: date)
    for (label, headChangedAt, verifiedAt) in [
      ("complete", date.addingTimeInterval(-10), date.addingTimeInterval(10)), ("missing headChangedAt", nil, date.addingTimeInterval(10)),
      ("missing verifiedAt", date.addingTimeInterval(-10), nil),
    ] as [(String, Date?, Date?)] {
      var discovery = fixture.discovery
      discovery.activityCheckout = { path, root, _ in
        XCTAssertEqual(path, canonicalPath(fixture.repository))
        XCTAssertEqual(root, fixture.workspace.path)
        return GitCheckout(path: path, branch: "main", headChangedAt: headChangedAt, verifiedAt: verifiedAt)
      }
      let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-60))
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(label): \(scan.diagnostics)")
      if label == "complete" {
        XCTAssertEqual(scan.items.map(\.id), ["codex:fixed-proof"])
        XCTAssertEqual(scan.items.map(\.workingDirectory), [canonicalPath(fixture.repository)])
        XCTAssertEqual(scan.items.map(\.activityAt), [date])
        XCTAssertEqual(scan.items.first?.verifiedCheckout?.branch, "main")
      } else {
        XCTAssertTrue(scan.items.isEmpty, label)
      }
    }
  }

  func testBranchlessTranscriptBeforeCheckoutSwitchCannotCreditNewBranch() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let transcript = fixture.codex.appendingPathComponent("branchless.jsonl")
    let metadata = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.repository.path)\"}}"
    let oldDate = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: fixture.repository.appendingPathComponent(".git/HEAD").path)[.modificationDate] as? Date
    ).addingTimeInterval(-60)
    try write(metadata, to: transcript, modifiedAt: oldDate)
    try runGit(["checkout", "-b", "feature/new"], at: fixture.repository)
    let (store, databaseDirectory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: databaseDirectory) }
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: fixture.repository.path, branch: "feature/new")
    let prior = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(prior.items.isEmpty)
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [claim], discoveries: [], harnessActivity: prior.items, workspaces: [fixture.workspace], evaluatedAt: fixtureRuntime.now())[
          0
        ].observedActivityAt)
    let proof = try XCTUnwrap(
      fixture.discovery.checkoutDiscovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let currentDate = try XCTUnwrap(proof.headChangedAt).addingTimeInterval(1)
    XCTAssertLessThan(currentDate, try XCTUnwrap(proof.verifiedAt))
    try write(metadata, to: transcript, modifiedAt: currentDate)
    let current = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(current.items.map(\.sessionID), ["owner"])
    XCTAssertEqual(current.items.first?.verifiedCheckout?.branch, "feature/new")
    XCTAssertEqual(
      try XCTUnwrap(
        ActivityReconciler().merge(
          items: [claim], discoveries: [], harnessActivity: current.items, workspaces: [fixture.workspace],
          evaluatedAt: fixtureRuntime.now())[0].observedActivityAt
      ).timeIntervalSince1970, currentDate.timeIntervalSince1970, accuracy: 0.000001)
  }

  func testRepeatedSessionPathsReuseVerifiedCheckoutAndUnavailableResult() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    for session in ["first", "second"] {
      try write(
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(session)\",\"cwd\":\"\(fixture.repository.path)\"}}",
        to: fixture.codex.appendingPathComponent("\(session).jsonl"), modifiedAt: fixtureRuntime.now())
    }
    let log = QueryLog()
    var discovery = fixture.discovery
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        log.append(query)
        let output =
          query.arguments == ["rev-parse", "--absolute-git-dir"]
          ? fixture.repository.appendingPathComponent(".git").path
          : query.arguments.first == "rev-parse" ? fixture.repository.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
      })
    XCTAssertEqual(discovery.scan(in: [fixture.workspace], since: .distantPast).items.count, 2)
    XCTAssertEqual(
      log.queries.map(\.arguments),
      [
        ["rev-parse", "--show-toplevel"], ["symbolic-ref", "--quiet", "HEAD"], ["rev-parse", "--absolute-git-dir"],
        ["symbolic-ref", "--quiet", "HEAD"], ["rev-parse", "--absolute-git-dir"],
      ])

    let unavailableLog = QueryLog()
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        unavailableLog.append(query)
        return SubprocessOutput(status: 1, standardOutput: Data(), standardError: Data())
      })
    let unavailable = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(unavailable.items.isEmpty)
    XCTAssertEqual(unavailableLog.queries.count, 1)
    XCTAssertEqual(
      Set(unavailable.diagnostics),
      ["No verifiable Git checkout for harness session first.jsonl", "No verifiable Git checkout for harness session second.jsonl"])
    XCTAssertTrue(unavailable.issues.allSatisfy { $0.kind == .activity })
    XCTAssertTrue(unavailable.issues.allSatisfy { $0.scope == .repository(canonicalPath(fixture.repository)) })
  }

  func testNewerTranscriptReverifiesCachedCheckoutAfterInScanBranchChange() throws {
    try newerTranscriptReverifiesCachedCheckout(advanceMetadata: false)
  }

  func testNewerTranscriptReverifiesCachedCheckoutAfterAdvancedNativeMetadata() throws {
    try newerTranscriptReverifiesCachedCheckout(advanceMetadata: true)
  }

  private func newerTranscriptReverifiesCachedCheckout(advanceMetadata: Bool) throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let checkout: @Sendable () throws -> GitCheckout = {
      try XCTUnwrap(
        fixture.discovery.checkoutDiscovery.activityCheckout(
          at: fixture.repository.path, inside: fixture.workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    }
    if advanceMetadata {
      let lowerBound = try XCTUnwrap(checkout().headChangedAt)
      try FileManager.default.setAttributes(
        [.modificationDate: lowerBound.addingTimeInterval(60)], ofItemAtPath: fixture.repository.appendingPathComponent(".git").path)
    }
    let oldDate = try XCTUnwrap(checkout().headChangedAt).addingTimeInterval(1)
    let clock = TestDateProvider(oldDate.addingTimeInterval(1))
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"old\",\"cwd\":\"\(fixture.repository.path)\"}}",
      to: fixture.codex.appendingPathComponent("old.jsonl"), modifiedAt: oldDate)
    try write(
      "{\"type\":\"user\",\"sessionId\":\"new\",\"cwd\":\"\(fixture.repository.path)\"}",
      to: fixture.claude.appendingPathComponent("new.jsonl"), modifiedAt: oldDate)
    let dates = CheckoutChangeDates(
      head: fixture.repository.appendingPathComponent(".git/HEAD"), oldDate: oldDate, clock: clock, advanceMetadata: advanceMetadata,
      checkout: checkout)
    let log = QueryLog()
    var discovery = fixture.discovery
    discovery.modificationDate = dates.next
    discovery.checkoutDiscovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction),
      capture: { query in
        log.append(query)
        let output: String
        if query.arguments == ["rev-parse", "--show-toplevel"] {
          output = fixture.repository.path
        } else if query.arguments == ["rev-parse", "--absolute-git-dir"] {
          output = fixture.repository.appendingPathComponent(".git").path
        } else {
          let head = try String(contentsOf: fixture.repository.appendingPathComponent(".git/HEAD"), encoding: .utf8)
          output = head.contains("feature/new") ? "refs/heads/feature/new" : "refs/heads/main"
        }
        return SubprocessOutput(status: 0, standardOutput: Data("\(output)\n".utf8), standardError: Data())
      })

    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)

    XCTAssertEqual(scan.items.count, 2)
    XCTAssertEqual(scan.items.first { $0.sessionID == "old" }?.verifiedCheckout?.branch, "main")
    XCTAssertEqual(scan.items.first { $0.sessionID == "new" }?.verifiedCheckout?.branch, "feature/new")
    XCTAssertEqual(log.queries.count, 10)
  }

  func testCheckoutVerificationFailureReportsErrorAndSessionFilename() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("checkout-failure.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"failed\",\"cwd\":\"\(fixture.repository.path)\"}}", to: file,
      modifiedAt: fixtureRuntime.now())
    let failure = NSError(domain: "HarnessCheckout", code: 7, userInfo: [NSLocalizedDescriptionKey: "injected checkout failure"])
    var discovery = fixture.discovery
    discovery.checkoutDiscovery = GitCheckoutDiscovery(runtime: fixtureRuntime, capture: { _ in throw failure })

    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)

    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertEqual(
      scan.diagnostics, ["Could not verify Git checkout: injected checkout failure for harness session checkout-failure.jsonl"])
  }

  func testMissingModificationDateIsReportedDuringFilteringAndActivityReading() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("undated.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"undated\",\"cwd\":\"\(fixture.repository.path)\"}}", to: file,
      modifiedAt: fixtureRuntime.now())

    var discovery = fixture.discovery
    discovery.modificationDate = { _ in nil }
    let filteringScan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(filteringScan.items.isEmpty)
    XCTAssertTrue(filteringScan.diagnostics.contains { $0.contains("Missing harness session date for undated.jsonl") })

    let dates = DateSequence([fixtureRuntime.now(), nil])
    discovery.modificationDate = dates.next
    let activityScan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(activityScan.items.isEmpty)
    XCTAssertTrue(activityScan.diagnostics.contains { $0.contains("Missing harness session date for undated.jsonl") })
  }

  func testThrowingModificationDateIsReportedDuringFilteringAndActivityReading() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.codex.appendingPathComponent("throwing-date.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"throwing\",\"cwd\":\"\(fixture.repository.path)\"}}", to: file,
      modifiedAt: fixtureRuntime.now())
    let failure = NSError(domain: "HarnessDateLookup", code: 7, userInfo: [NSLocalizedDescriptionKey: "injected date failure"])
    var discovery = fixture.discovery
    discovery.modificationDate = { _ in throw failure }
    let filtering = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(filtering.items.isEmpty)
    XCTAssertTrue(
      filtering.diagnostics.contains { $0.contains("Could not read harness session date for throwing-date.jsonl: injected date failure") })

    let dates = DateSequence([fixtureRuntime.now(), nil])
    discovery.modificationDate = { url in
      if dates.next(url) == nil { throw failure }
      return fixtureRuntime.now()
    }
    let reading = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(reading.items.isEmpty)
    XCTAssertTrue(
      reading.diagnostics.contains { $0.contains("Could not read harness session date for throwing-date.jsonl: injected date failure") })
  }

  func testRecordedWorkingDirectoryNeedsSelectedLexicalRootAndResolvedContainment() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let externalAlias = fixture.directory.appendingPathComponent("external-alias")
    let escapingAlias = fixture.repository.deletingLastPathComponent().appendingPathComponent("escaping-alias")
    let outside = fixture.directory.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: externalAlias, withDestinationURL: fixture.repository)
    try FileManager.default.createSymbolicLink(at: escapingAlias, withDestinationURL: outside)
    let file = fixture.codex.appendingPathComponent("external.jsonl")
    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"external\",\"cwd\":\"\(externalAlias.path)\"}}", to: file,
      modifiedAt: fixtureRuntime.now())
    XCTAssertTrue(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty)

    let selectedAlias = WorkspaceRoot(id: "alias", path: externalAlias.path, name: "external-alias", addedAt: fixtureRuntime.now())
    let selected = fixture.discovery.scan(in: [selectedAlias], since: .distantPast)
    XCTAssertTrue(selected.items.isEmpty)
    XCTAssertTrue(selected.diagnostics.contains { $0.contains("unavailable or redirected") })

    let (store, databaseDirectory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: databaseDirectory) }
    _ = try store.addWorkspace(path: externalAlias.path)
    XCTAssertEqual(fixture.discovery.scan(in: try store.listWorkspaces(), since: .distantPast).items.map(\.sessionID), ["external"])

    try write(
      "{\"type\":\"session_meta\",\"payload\":{\"id\":\"escaping\",\"cwd\":\"\(escapingAlias.path)\"}}",
      to: fixture.codex.appendingPathComponent("escaping.jsonl"), modifiedAt: fixtureRuntime.now())
    XCTAssertTrue(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty)
  }

  private struct Fixture {
    let directory: URL
    let repository: URL
    let codex: URL
    let claude: URL
    let workspace: WorkspaceRoot
    let discovery: HarnessActivityDiscovery
  }

  private func makeFixture() throws -> Fixture {
    let directory = try makeTemporaryDirectory(prefix: "HarnessActivityDiscovery")
    let workspaceURL = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspaceURL.appendingPathComponent("repo", isDirectory: true)
    let codex = directory.appendingPathComponent("codex-sessions", isDirectory: true)
    let claude = directory.appendingPathComponent("claude-projects", isDirectory: true)
    for url in [repository, codex, claude] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    try initializeRepository(at: repository)
    return Fixture(
      directory: directory, repository: repository, codex: codex, claude: claude,
      workspace: WorkspaceRoot(id: "workspace", path: workspaceURL.path, name: "workspace", addedAt: fixtureRuntime.now()),
      discovery: HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude))
  }

  private func write(_ contents: String, to url: URL, modifiedAt: Date) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((contents + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
  }
}
