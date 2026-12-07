import Darwin
import Foundation
import XCTest
import os

@testable import LogbookCore

private struct AncestryFixture: Sendable {
  let temporary: URL
  let root: URL
  let parent: URL
  let checkout: URL
  let rootDirectory: OwnedDirectory
  let parentDirectory: OwnedDirectory
  let checkoutDirectory: OwnedDirectory
  let administration: OwnedDirectory
  let head: [Int64]
  let branch: Data
  let commit: Data

  init(deep: Bool = false, temporaryDirectory: URL? = nil) throws {
    temporary = try temporaryDirectory ?? makeTemporaryDirectory(prefix: "CompleteAncestry")
    root = URL(fileURLWithPath: canonicalPath(temporary)).appendingPathComponent("workspace")
    parent = root.appendingPathComponent("a-parent")
    checkout = parent.appendingPathComponent(deep ? "narrow/deep/repo" : "repo")
    try initializeRepository(at: checkout, branch: "feature/work")
    rootDirectory = try OwnedDirectory.open(path: root.path)
    parentDirectory = try OwnedDirectory.open(path: parent.path)
    checkoutDirectory = try OwnedDirectory.open(path: checkout.path)
    administration = try OwnedDirectory.open(path: checkout.appendingPathComponent(".git").path)
    head = Self.headIdentity(try XCTUnwrap(administration.information(named: "HEAD")))
    branch = try Self.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: checkoutDirectory)
    commit = try Self.query(["rev-parse", "HEAD"], directory: checkoutDirectory)
  }

  func replaceParent(retaining child: String = "repo") throws {
    let moved = temporary.appendingPathComponent("moved-parent")
    try FileManager.default.moveItem(at: parent, to: moved)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    try FileManager.default.moveItem(at: moved.appendingPathComponent(child), to: parent.appendingPathComponent(child))
  }

  func assertOnlyParentChanged(file: StaticString = #filePath, line: UInt = #line) throws {
    XCTAssertTrue(rootDirectory.matchesCurrentPath, file: file, line: line)
    XCTAssertFalse(parentDirectory.matchesCurrentPath, file: file, line: line)
    XCTAssertFalse(parentDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: parent.path)), file: file, line: line)
    XCTAssertTrue(checkoutDirectory.matchesCurrentPath, file: file, line: line)
    XCTAssertTrue(administration.matchesCurrentPath, file: file, line: line)
    XCTAssertTrue(rootDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: root.path)), file: file, line: line)
    XCTAssertTrue(checkoutDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: checkout.path)), file: file, line: line)
    XCTAssertTrue(administration.hasSameIdentity(as: try OwnedDirectory.open(path: administration.url.path)), file: file, line: line)
    XCTAssertEqual(Self.headIdentity(try XCTUnwrap(administration.information(named: "HEAD"))), head, file: file, line: line)
    XCTAssertEqual(
      try Self.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: checkoutDirectory), branch, file: file, line: line)
    XCTAssertEqual(try Self.query(["rev-parse", "HEAD"], directory: checkoutDirectory), commit, file: file, line: line)
    XCTAssertEqual(
      canonicalWorkspacePath(
        try XCTUnwrap(String(data: Self.query(["rev-parse", "--absolute-git-dir"], directory: checkoutDirectory), encoding: .utf8))
          .trimmingCharacters(in: .newlines)), canonicalPath(administration.url), file: file, line: line)
  }

  static func headIdentity(_ information: stat) -> [Int64] {
    [
      Int64(information.st_dev), Int64(information.st_ino), Int64(information.st_mtimespec.tv_sec), Int64(information.st_mtimespec.tv_nsec),
      Int64(information.st_ctimespec.tv_sec), Int64(information.st_ctimespec.tv_nsec),
    ]
  }

  static func query(_ arguments: [String], directory: OwnedDirectory) throws -> Data {
    let output = try captureFixtureGit(arguments, directory: directory)
    XCTAssertEqual(output.status, 0)
    return output.standardOutput
  }

  func workspaces(narrow: URL, narrowFirst: Bool) -> [WorkspaceRoot] {
    let broad = WorkspaceRoot(id: "broad", path: root.path, name: "broad", addedAt: .distantPast)
    let selected = WorkspaceRoot(id: "narrow", path: narrow.path, name: "narrow", addedAt: .distantPast)
    return narrowFirst ? [selected, broad] : [broad, selected]
  }
}

final class CompleteAncestryTests: XCTestCase {
  func testInitialInventoryOnlyAncestryRefusesSecondCommonDirectoryCapture() throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let fixture = try AncestryFixture(temporaryDirectory: owned.url)
    let main = fixture.root.appendingPathComponent("b-main")
    let linked = fixture.parent.appendingPathComponent("linked")
    try initializeRepository(at: main, branch: "feature/base")
    try runGit(["worktree", "add", "-b", "feature/linked", linked.path], at: main)
    let leaf = try OwnedDirectory.open(path: linked.path)
    let administrationPath = try XCTUnwrap(
      GitOutput.line(from: AncestryFixture.query(["rev-parse", "--absolute-git-dir"], directory: leaf)))
    let administration = try OwnedDirectory.open(path: administrationPath)
    let head = AncestryFixture.headIdentity(try XCTUnwrap(administration.information(named: "HEAD")))
    let branch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf)
    let commit = try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf)
    let workspace = WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { directory in
      try directory.entries().filter { !directory.hasSameIdentity(as: fixture.rootDirectory) || $0 != "a-parent" }
    }
    discovery.directoryOpened = { path in
      XCTAssertFalse(macOSRootAlias(path.path).hasPrefix(fixture.parent.path + "/"), "Checkout must be inventory-only")
    }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    XCTAssertEqual(control.items.first { $0.branch == "feature/linked" }?.worktreePath, linked.path)
    let captures = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if query.directory.hasSameIdentity(as: leaf), query.arguments == ["rev-parse", "--path-format=absolute", "--git-common-dir"],
        captures.next() == 1
      {
        try fixture.replaceParent(retaining: "linked")
        try FileManager.default.moveItem(at: fixture.temporary.appendingPathComponent("moved-parent/repo"), to: fixture.checkout)
        try fixture.assertOnlyParentChanged()
        XCTAssertTrue(leaf.matchesCurrentPath)
        XCTAssertTrue(leaf.hasSameIdentity(as: try OwnedDirectory.open(path: linked.path)))
        XCTAssertTrue(administration.matchesCurrentPath)
        XCTAssertTrue(administration.hasSameIdentity(as: try OwnedDirectory.open(path: administrationPath)))
        XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(administration.information(named: "HEAD"))), head)
        XCTAssertEqual(try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf), branch)
        XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf), commit)
      }
      return output
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(captures.count, 1, "Initial inventory ancestry must refuse the second common-directory capture")
    let metadata = try XCTUnwrap(scan.items.first { $0.branch == "feature/linked" })
    XCTAssertNil(metadata.worktreePath)
    XCTAssertNil(metadata.workingTreeActivityAt)
    XCTAssertFalse(metadata.isDirty)
    XCTAssertTrue(scan.diagnostics.contains { $0.hasPrefix("Worktree no longer matches its repository inventory: ") })
    try fixture.assertOnlyParentChanged()
  }

  func testInitialCheckoutAncestryRefusesCurrentHookBeforeGitCapture() throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let fixture = try AncestryFixture(temporaryDirectory: owned.url)
    let database = owned.url.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: fixture.root.path)
    let owner = try registerWork(in: store, sessionID: "owner", repositoryPath: fixture.checkout.path)
    XCTAssertEqual(
      try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: fixture.checkout.path).map(\.id), [owner.id])
    let before = try store.list()
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    let captures = AncestryQueryCounter()
    let entered = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { request in
      _ = captures.next()
      return try capture(request)
    }
    discovery.ancestryWillVerify = {
      _ = entered.next()
      try fixture.replaceParent()
      try fixture.assertOnlyParentChanged()
    }
    var options = ActivityObservationOptions(
      runtime: fixtureRuntime, timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)
    options.checkoutDiscovery = discovery
    let observing = LogbookStore(runtime: fixtureRuntime, databaseURL: database, observationOptions: options)
    XCTAssertTrue(try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: fixture.checkout.path).isEmpty)
    XCTAssertEqual(entered.count, 1)
    XCTAssertEqual(captures.count, 0, "Initial checkout ancestry must refuse current hook before Git capture")
    XCTAssertEqual(try store.list(), before)
    try fixture.assertOnlyParentChanged()
  }

  func testInitialCheckoutAncestryDiagnosesHistoricalFallbackBeforeGitCapture() throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let fixture = try AncestryFixture(temporaryDirectory: owned.url)
    let codex = owned.url.appendingPathComponent(".codex/sessions")
    let claude = owned.url.appendingPathComponent(".claude/projects")
    for path in [codex, claude] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    let transcript = codex.appendingPathComponent("owner.jsonl")
    try Data("{\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.checkout.path)\"}}\n".utf8).write(to: transcript)
    let workspaces = [WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)]
    var discovery = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    let control = discovery.scan(in: workspaces, since: .distantPast)
    XCTAssertEqual(control.items.map(\.sessionID), ["owner"])
    XCTAssertEqual(control.items.first?.verifiedCheckout?.branch, "feature/work")
    XCTAssertTrue(control.diagnostics.isEmpty)
    let captures = AncestryQueryCounter()
    let entered = AncestryQueryCounter()
    let capture = discovery.checkoutDiscovery.capture
    discovery.checkoutDiscovery.capture = { request in
      _ = captures.next()
      return try capture(request)
    }
    discovery.checkoutDiscovery.ancestryWillVerify = {
      _ = entered.next()
      try fixture.replaceParent()
      try fixture.assertOnlyParentChanged()
    }
    let scan = discovery.scan(in: workspaces, since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertEqual(entered.count, 1)
    XCTAssertEqual(captures.count, 0, "Initial checkout ancestry must refuse historical fallback before Git capture")
    XCTAssertEqual(scan.diagnostics, ["No verifiable Git checkout for harness session owner.jsonl"])
    try fixture.assertOnlyParentChanged()
  }

  func testInitialWorkingTreeAncestryGuardRejectsRenamedRootBeforeCommonDirectoryQuery() throws {
    let fixture = try AncestryFixture()
    let ownedFixture = try OwnedDirectory.open(path: fixture.temporary.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let sibling = URL(fileURLWithPath: canonicalPath(fixture.temporary)).appendingPathComponent("independent")
    try initializeRepository(at: sibling, branch: "feature/independent")
    let workspaces = [
      WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast),
      WorkspaceRoot(id: "sibling", path: sibling.path, name: "sibling", addedAt: .distantPast),
    ]
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let control = discovery.scan(in: workspaces)
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    XCTAssertTrue(control.items.contains { $0.worktreePath == fixture.checkout.path })
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    let expectedDiagnostic = OSAllocatedUnfairLock(initialState: Optional<String>.none)
    let changed = AncestryQueryCounter()
    let subsequentCommonQueries = AncestryQueryCounter()
    discovery.workingTreeWillOpen = { path in
      guard path.path == fixture.checkout.path else { return }
      do {
        XCTAssertTrue(fixture.rootDirectory.matchesCurrentPath)
        try FileManager.default.moveItem(at: fixture.root, to: fixture.temporary.appendingPathComponent("moved-root"))
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        let ancestry = try fixture.rootDirectory.descendantAncestry(to: fixture.checkout.path)
        XCTAssertTrue(ancestry.last?.hasSameIdentity(as: fixture.checkoutDirectory) == true)
        XCTAssertFalse(ancestry.allSatisfy { $0.matchesCurrentPath })
        XCTAssertEqual(
          try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: fixture.checkoutDirectory), fixture.branch)
        XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: fixture.checkoutDirectory), fixture.commit)
        _ = changed.next()
      } catch { XCTFail("Native renamed-root control failed: \(error)") }
    }
    let capture = discovery.capture
    discovery.capture = { request in
      if changed.count > 0, request.directory.hasSameIdentity(as: fixture.checkoutDirectory),
        request.arguments == ["rev-parse", "--path-format=absolute", "--git-common-dir"]
      {
        _ = subsequentCommonQueries.next()
      }
      let output = try capture(request)
      if request.directory.hasSameIdentity(as: fixture.checkoutDirectory), request.arguments == ["worktree", "list", "--porcelain"] {
        let inventory = try XCTUnwrap(GitOutput.line(from: output.standardOutput))
        let record = try XCTUnwrap(inventory.split(separator: "\n").first)
        XCTAssertTrue(record.hasPrefix("worktree "))
        let reportedPath = URL(fileURLWithPath: String(record.dropFirst("worktree ".count))).standardizedFileURL.path
        expectedDiagnostic.withLock {
          XCTAssertNil($0)
          $0 = "Working tree ancestry changed during scan: \(reportedPath)"
        }
      }
      return output
    }
    let scan = discovery.scan(in: workspaces)
    XCTAssertEqual(changed.count, 1)
    let diagnostic = try XCTUnwrap(expectedDiagnostic.withLock { $0 })
    XCTAssertEqual(subsequentCommonQueries.count, 0, "Initial ancestry refusal must precede the affected checkout common-directory query")
    XCTAssertTrue(scan.diagnostics.contains(diagnostic), "Initial ancestry refusal must emit its exact diagnostic: \(scan.diagnostics)")
    XCTAssertEqual(scan.items, [safe])
  }

  func testFinalCheckoutOnlyFallbackWithholdsActivityAfterLaterSiblingReplacesLinkedParent() throws {
    let fixture = try AncestryFixture()
    let ownedFixture = try OwnedDirectory.open(path: fixture.temporary.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let main = fixture.root.appendingPathComponent("b-main")
    let linked = fixture.parent.appendingPathComponent("linked")
    let sibling = fixture.root.appendingPathComponent("c-sibling")
    try initializeRepository(at: main, branch: "feature/base")
    try runGit(["worktree", "add", "-b", "feature/linked", linked.path], at: main)
    try initializeRepository(at: sibling, branch: "feature/sibling")
    for path in [linked, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
    let leaf = try OwnedDirectory.open(path: linked.path)
    let mainDirectory = try OwnedDirectory.open(path: main.path)
    let siblingDirectory = try OwnedDirectory.open(path: sibling.path)
    let administrationPath = try XCTUnwrap(
      String(data: AncestryFixture.query(["rev-parse", "--absolute-git-dir"], directory: leaf), encoding: .utf8)
    ).trimmingCharacters(in: .newlines)
    let administration = try OwnedDirectory.open(path: administrationPath)
    let head = AncestryFixture.headIdentity(try XCTUnwrap(administration.information(named: "HEAD")))
    let branch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf)
    let commit = try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf)
    let workspace = WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    // The linked checkout is inspected only through the main repository's inventory.
    discovery.enumerateDirectory = { directory in
      try directory.entries().filter { !directory.hasSameIdentity(as: fixture.rootDirectory) || $0 != "a-parent" }
    }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    let positive = try XCTUnwrap(control.items.first { $0.branch == "feature/linked" })
    XCTAssertEqual(positive.worktreePath, linked.path)
    XCTAssertTrue(positive.isDirty)
    XCTAssertNotNil(positive.workingTreeActivityAt)
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    let mainMetadata = control.items.filter { $0.repositoryPath == main.path && $0.branch != "feature/linked" }
    let targetQueries = AncestryQueryCounter()
    let siblingQueries = AncestryQueryCounter()
    let changed = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { request in
      let output = try capture(request)
      guard request.arguments == ["symbolic-ref", "--quiet", "HEAD"] else { return output }
      if request.directory.hasSameIdentity(as: leaf) {
        _ = targetQueries.next()
      } else if request.directory.hasSameIdentity(as: siblingDirectory), siblingQueries.next() == 3 {
        XCTAssertEqual(targetQueries.count, 3, "Replacement must follow the target's final branch verification")
        try fixture.replaceParent(retaining: "linked")
        try FileManager.default.moveItem(at: fixture.temporary.appendingPathComponent("moved-parent/repo"), to: fixture.checkout)
        _ = changed.next()
      }
      return output
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(changed.count, 1)
    XCTAssertEqual(targetQueries.count, 3)
    XCTAssertEqual(siblingQueries.count, 3)
    try fixture.assertOnlyParentChanged()
    XCTAssertTrue(mainDirectory.matchesCurrentPath)
    XCTAssertTrue(leaf.matchesCurrentPath)
    XCTAssertTrue(administration.matchesCurrentPath)
    XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(administration.information(named: "HEAD"))), head)
    XCTAssertEqual(try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf), branch)
    XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf), commit)
    let metadata = try XCTUnwrap(scan.items.first { $0.branch == "feature/linked" })
    XCTAssertNil(metadata.worktreePath, "Final checkout-only fallback must remove the linked checkout")
    XCTAssertFalse(metadata.isDirty)
    XCTAssertNil(metadata.workingTreeActivityAt, "Final checkout-only fallback must withhold activity")
    XCTAssertEqual(metadata.lastCommitAt, positive.lastCommitAt)
    XCTAssertEqual(metadata.lastCommitSubject, positive.lastCommitSubject)
    XCTAssertEqual(scan.items.first { $0.repositoryPath == sibling.path }, safe)
    XCTAssertEqual(scan.items.filter { $0.repositoryPath == main.path && $0.branch != "feature/linked" }, mainMetadata)
    XCTAssertEqual(scan.items.count, control.items.count)
    XCTAssertEqual(scan.diagnostics, ["Working tree changed before scan publication: \(leaf.url.path)"])
  }

  func testFirstPublicationFailureIsRetainedWhenAttachedAndDetachedThirdQueriesSucceed() throws {
    for detached in [false, true] {
      let temporary = try makeTemporaryDirectory(prefix: "FirstPublicationFailure")
      let ownedFixture = try OwnedDirectory.open(path: temporary.path)
      defer { removeOwnedDirectoryFixture(ownedFixture) }
      let root = URL(fileURLWithPath: canonicalPath(temporary))
      let target = root.appendingPathComponent("a-target")
      let sibling = root.appendingPathComponent("b-sibling")
      try initializeRepository(at: target, branch: "feature/target")
      if detached { try runGit(["checkout", "--detach"], at: target) }
      try initializeRepository(at: sibling, branch: "feature/sibling")
      for path in [target, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
      let targetDirectory = try OwnedDirectory.open(path: target.path)
      let workspace = WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: .distantPast)
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let control = discovery.scan(in: [workspace])
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      let positive = try XCTUnwrap(control.items.first { $0.worktreePath == target.path })
      XCTAssertTrue(positive.isDirty)
      XCTAssertNotNil(positive.workingTreeActivityAt)
      let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
      let queries = AncestryQueryCounter()
      let recovered = AncestryQueryCounter()
      let capture = discovery.capture
      let failure = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), operation: "First publication branch query")
      discovery.capture = { request in
        if request.directory.hasSameIdentity(as: targetDirectory), request.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
          let number = queries.next()
          if number == 2 { throw failure }
          let output = try capture(request)
          if number == 3 {
            XCTAssertEqual(output.status, detached ? 1 : 0)
            _ = recovered.next()
          }
          return output
        }
        return try capture(request)
      }
      let scan = discovery.scan(in: [workspace])
      XCTAssertEqual(queries.count, 3)
      XCTAssertEqual(recovered.count, 1)
      XCTAssertEqual(scan.items.first { $0.repositoryPath == sibling.path }, safe)
      if detached {
        XCTAssertFalse(scan.items.contains { $0.branch == positive.branch }, "Failed first verification must omit detached checkout")
      } else {
        let metadata = try XCTUnwrap(scan.items.first { $0.branch == positive.branch })
        XCTAssertNil(metadata.worktreePath, "Failed first verification must retain attached branch-only metadata")
        XCTAssertFalse(metadata.isDirty)
        XCTAssertNil(metadata.workingTreeActivityAt)
        XCTAssertEqual(metadata.lastCommitAt, positive.lastCommitAt)
        XCTAssertEqual(metadata.lastCommitSubject, positive.lastCommitSubject)
      }
      XCTAssertEqual(scan.diagnostics, ["Could not verify worktree \(targetDirectory.url.path): \(failure.localizedDescription)"])
    }
  }

  func testUnselectedOwnedAliasRefusesBeforeNativeResolutionWhileSelectedAliasResolves() throws {
    let temporary = try makeTemporaryDirectory(prefix: "LexicalResolutionRefusal")
    let ownedFixture = try OwnedDirectory.open(path: temporary.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let root = URL(fileURLWithPath: canonicalPath(temporary))
    let selected = root.appendingPathComponent("selected")
    try initializeRepository(at: selected.appendingPathComponent("repo"))
    let alias = root.appendingPathComponent("selected-alias")
    let unselected = root.appendingPathComponent("unselected-alias")
    for link in [alias, unselected] { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: selected) }
    let grants = [
      WorkspacePathGrant(lexicalPath: selected.path, canonicalRoot: selected.path),
      WorkspacePathGrant(lexicalPath: alias.path, canonicalRoot: selected.path),
    ]
    let positive = AncestryQueryCounter()
    let resolved = workspacePathResolution(alias.appendingPathComponent("repo").path, grants: grants) { path in
      XCTAssertEqual(path, alias.appendingPathComponent("repo").standardizedFileURL.path)
      _ = positive.next()
    }
    XCTAssertEqual(positive.count, 1, "Selected alias must use native realpath")
    XCTAssertEqual(resolved.authorization, .inside)
    XCTAssertEqual(resolved.path, selected.appendingPathComponent("repo").path)
    XCTAssertEqual(resolved.authorizedRoot, selected.path)
    let negative = AncestryQueryCounter()
    let refused = workspacePathResolution(unselected.appendingPathComponent("repo").path, grants: grants) { _ in _ = negative.next() }
    XCTAssertEqual(negative.count, 0, "Unselected alias must not begin native resolution")
    XCTAssertEqual(refused.authorization, .unselected)
    XCTAssertEqual(refused.path, unselected.appendingPathComponent("repo").standardizedFileURL.path)
    XCTAssertNil(refused.authorizedRoot)
  }

  func testPreparationAncestryConjunctRejectsReplacedBroadGrantWithRetainedNarrowLeaf() throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture()
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let independent = URL(fileURLWithPath: canonicalPath(fixture.temporary)).appendingPathComponent("independent")
      try initializeRepository(at: independent, branch: "feature/independent")
      try Data("dirty\n".utf8).write(to: independent.appendingPathComponent("README.md"))
      let independentDirectory = try OwnedDirectory.open(path: independent.path)
      let independentAdministration = try OwnedDirectory.open(path: independent.appendingPathComponent(".git").path)
      let independentHead = AncestryFixture.headIdentity(try XCTUnwrap(independentAdministration.information(named: "HEAD")))
      let independentBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: independentDirectory)
      let independentCommit = try AncestryFixture.query(["rev-parse", "HEAD"], directory: independentDirectory)
      let overlapping = fixture.workspaces(narrow: fixture.parent, narrowFirst: narrowFirst)
      let workspaces = overlapping + [WorkspaceRoot(id: "independent", path: independent.path, name: "independent", addedAt: .distantPast)]
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      // Only the narrow grant inspects this checkout in the unchanged control.
      discovery.enumerateDirectory = { directory in
        try directory.entries().filter { !directory.hasSameIdentity(as: fixture.rootDirectory) || $0 != "a-parent" }
      }
      let control = discovery.scan(in: workspaces)
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      XCTAssertTrue(control.items.contains { $0.repositoryPath == fixture.checkout.path })
      let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == independent.path })
      XCTAssertTrue(safe.isDirty)
      XCTAssertNotNil(safe.workingTreeActivityAt)
      let openedGrants = AncestryQueryCounter()
      let changed = AncestryQueryCounter()
      let rejectedTraversal = AncestryQueryCounter()
      let rejectedQueries = AncestryQueryCounter()
      let moved = fixture.temporary.appendingPathComponent("moved-workspace")
      discovery.workspaceWillOpen = { workspace in
        guard workspace.path == independent.path else {
          _ = openedGrants.next()
          return
        }
        XCTAssertEqual(openedGrants.count, 2)
        XCTAssertTrue(fixture.rootDirectory.matchesCurrentPath)
        XCTAssertTrue(fixture.parentDirectory.matchesCurrentPath)
        do {
          try FileManager.default.moveItem(at: fixture.root, to: moved)
          try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
          let ancestry = try fixture.rootDirectory.descendantAncestry(to: fixture.parent.path)
          XCTAssertTrue(ancestry.last?.hasSameIdentity(as: fixture.parentDirectory) == true, "The leaf identity conjunct must pass")
          XCTAssertFalse(ancestry.allSatisfy { $0.matchesCurrentPath }, "Only preparation's ancestry conjunct rejects this retained leaf")
          _ = changed.next()
        } catch { XCTFail("Could not replace broad grant before ancestry preparation: \(error)") }
      }
      discovery.directoryOpened = { directory in
        let path = macOSRootAlias(directory.path)
        if path == fixture.root.path || path.hasPrefix(fixture.root.path + "/") { _ = rejectedTraversal.next() }
      }
      let capture = discovery.capture
      discovery.capture = { request in
        let path = macOSRootAlias(request.directory.url.path)
        if path == fixture.root.path || path.hasPrefix(fixture.root.path + "/") { _ = rejectedQueries.next() }
        return try capture(request)
      }
      let scan = discovery.scan(in: workspaces)
      XCTAssertEqual(changed.count, 1)
      XCTAssertEqual(rejectedTraversal.count, 0, "Preparation must reject affected traversal before it begins")
      XCTAssertEqual(rejectedQueries.count, 0, "Preparation must reject affected Git queries before they begin")
      XCTAssertEqual(scan.items, [safe])
      XCTAssertEqual(scan.diagnostics, overlapping.map { "Workspace ancestry changed during scan: \($0.path)" })
      XCTAssertFalse(fixture.rootDirectory.matchesCurrentPath)
      XCTAssertFalse(fixture.rootDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: fixture.root.path)))
      XCTAssertTrue(fixture.rootDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: moved.path)))
      XCTAssertTrue(fixture.parentDirectory.hasSameIdentity(as: try fixture.rootDirectory.child(named: "a-parent")))
      XCTAssertTrue(
        fixture.parentDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: moved.appendingPathComponent("a-parent").path)))
      XCTAssertTrue(fixture.checkoutDirectory.hasSameIdentity(as: try fixture.parentDirectory.child(named: "repo")))
      XCTAssertTrue(fixture.administration.hasSameIdentity(as: try fixture.checkoutDirectory.child(named: ".git")))
      XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(fixture.administration.information(named: "HEAD"))), fixture.head)
      XCTAssertEqual(
        try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: fixture.checkoutDirectory), fixture.branch)
      XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: fixture.checkoutDirectory), fixture.commit)
      XCTAssertTrue(independentDirectory.matchesCurrentPath)
      XCTAssertTrue(independentAdministration.matchesCurrentPath)
      XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(independentAdministration.information(named: "HEAD"))), independentHead)
      XCTAssertEqual(
        try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: independentDirectory), independentBranch)
      XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: independentDirectory), independentCommit)
    }
  }

  func testPreparationRejectsOverlappingRootIdentityReplacementBeforeTraversal() throws {
    try assertPreparationRejectsChangedGrant(removing: false)
  }

  func testPreparationDiagnosesRemovedOverlappingRootBeforeTraversal() throws { try assertPreparationRejectsChangedGrant(removing: true) }

  private func assertPreparationRejectsChangedGrant(removing: Bool) throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture()
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let independent = URL(fileURLWithPath: canonicalPath(fixture.temporary)).appendingPathComponent("independent")
      try initializeRepository(at: independent, branch: "feature/independent")
      try Data("dirty\n".utf8).write(to: independent.appendingPathComponent("README.md"))
      let independentDirectory = try OwnedDirectory.open(path: independent.path)
      let independentAdministration = try OwnedDirectory.open(path: independent.appendingPathComponent(".git").path)
      let independentHead = AncestryFixture.headIdentity(try XCTUnwrap(independentAdministration.information(named: "HEAD")))
      let workspaces =
        fixture.workspaces(narrow: fixture.parent, narrowFirst: narrowFirst) + [
          WorkspaceRoot(id: "independent", path: independent.path, name: "independent", addedAt: .distantPast)
        ]
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      // The broad grant omits the overlap so only the narrow grant can inspect the affected checkout.
      discovery.enumerateDirectory = { directory in
        try directory.entries().filter { !directory.hasSameIdentity(as: fixture.rootDirectory) || $0 != "a-parent" }
      }
      let control = discovery.scan(in: workspaces)
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      XCTAssertTrue(control.items.contains { $0.repositoryPath == fixture.checkout.path })
      let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == independent.path })
      XCTAssertTrue(safe.isDirty)
      XCTAssertNotNil(safe.workingTreeActivityAt)
      let openedGrants = AncestryQueryCounter()
      let changed = AncestryQueryCounter()
      let rejectedTraversal = AncestryQueryCounter()
      let rejectedQueries = AncestryQueryCounter()
      discovery.workspaceWillOpen = { workspace in
        guard workspace.path == independent.path else {
          _ = openedGrants.next()
          return
        }
        XCTAssertEqual(openedGrants.count, 2)
        XCTAssertTrue(fixture.rootDirectory.matchesCurrentPath)
        XCTAssertTrue(fixture.parentDirectory.matchesCurrentPath)
        do {
          if removing {
            try FileManager.default.moveItem(at: fixture.parent, to: fixture.temporary.appendingPathComponent("moved-parent"))
          } else {
            try fixture.replaceParent()
          }
          _ = changed.next()
        } catch { XCTFail("Could not change overlapping grant before preparation: \(error)") }
      }
      discovery.directoryOpened = { directory in
        let path = macOSRootAlias(directory.path)
        if path == fixture.parent.path || path.hasPrefix(fixture.parent.path + "/") { _ = rejectedTraversal.next() }
      }
      let capture = discovery.capture
      discovery.capture = { request in
        let path = macOSRootAlias(request.directory.url.path)
        if path == fixture.parent.path || path.hasPrefix(fixture.parent.path + "/") { _ = rejectedQueries.next() }
        return try capture(request)
      }
      let scan = discovery.scan(in: workspaces)
      XCTAssertEqual(changed.count, 1)
      XCTAssertEqual(rejectedTraversal.count, 0)
      XCTAssertEqual(rejectedQueries.count, 0)
      XCTAssertEqual(scan.items, [safe])
      if removing {
        let native = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        XCTAssertEqual(
          scan.diagnostics,
          [
            "Could not open workspace ancestry \(fixture.parent.path): Open child directory a-parent in \(fixture.rootDirectory.url.path): \(native.localizedDescription)"
          ])
        let moved = fixture.temporary.appendingPathComponent("moved-parent")
        XCTAssertTrue(fixture.parentDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: moved.path)))
        XCTAssertTrue(
          fixture.checkoutDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: moved.appendingPathComponent("repo").path)))
        XCTAssertTrue(
          fixture.administration.hasSameIdentity(as: try OwnedDirectory.open(path: moved.appendingPathComponent("repo/.git").path)))
        XCTAssertFalse(fixture.parentDirectory.matchesCurrentPath)
        XCTAssertFalse(fixture.checkoutDirectory.matchesCurrentPath)
        XCTAssertTrue(fixture.rootDirectory.matchesCurrentPath)
        XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(fixture.administration.information(named: "HEAD"))), fixture.head)
        XCTAssertEqual(
          try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: fixture.checkoutDirectory), fixture.branch)
        XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: fixture.checkoutDirectory), fixture.commit)
      } else {
        XCTAssertEqual(scan.diagnostics, ["Workspace ancestry changed during scan: \(fixture.parent.path)"])
        try fixture.assertOnlyParentChanged()
      }
      XCTAssertTrue(independentDirectory.matchesCurrentPath)
      XCTAssertTrue(independentAdministration.matchesCurrentPath)
      XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(independentAdministration.information(named: "HEAD"))), independentHead)
    }
  }

  func testFirstPublicationAncestryGuardOmitsReplacedParentBeforeCheckoutVerification() throws {
    let fixture = try AncestryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.temporary) }
    let sibling = fixture.root.appendingPathComponent("b-sibling")
    try runGit(["branch", "feature/metadata"], at: fixture.checkout)
    try initializeRepository(at: sibling, branch: "feature/sibling")
    for path in [fixture.checkout, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
    let workspace = WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    XCTAssertEqual(control.items.filter { $0.repositoryPath == fixture.checkout.path }.count, 2)
    let target = try XCTUnwrap(control.items.first { $0.repositoryPath == fixture.checkout.path && $0.branch == "feature/work" })
    XCTAssertTrue(target.isDirty)
    XCTAssertNotNil(target.workingTreeActivityAt)
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    XCTAssertTrue(safe.isDirty)
    XCTAssertNotNil(safe.workingTreeActivityAt)
    let targetQueries = AncestryQueryCounter()
    let changed = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { request in
      if request.directory.hasSameIdentity(as: fixture.checkoutDirectory), request.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
        _ = targetQueries.next()
      }
      return try capture(request)
    }
    // Opening the later sibling follows the completed parent traversal, before either publication pass.
    discovery.directoryOpened = { directory in
      guard directory.lastPathComponent == "b-sibling" else { return }
      XCTAssertEqual(targetQueries.count, 1)
      XCTAssertTrue(fixture.parentDirectory.matchesCurrentPath)
      do {
        try fixture.replaceParent()
        _ = changed.next()
      } catch { XCTFail("Could not replace parent before first publication: \(error)") }
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(changed.count, 1)
    XCTAssertEqual(targetQueries.count, 1)
    try fixture.assertOnlyParentChanged()
    XCTAssertEqual(scan.items, [safe])
    XCTAssertEqual(scan.diagnostics, ["Directory changed before scan publication: \(fixture.checkoutDirectory.url.path)"])
  }

  func testFinalAncestryCheckWithholdsWholeVerifiedSubtreeAfterSiblingFirstPassParentReplacement() throws {
    let fixture = try AncestryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.temporary) }
    let second = fixture.parent.appendingPathComponent("second")
    let sibling = fixture.root.appendingPathComponent("b-sibling")
    try runGit(["branch", "feature/metadata"], at: fixture.checkout)
    try initializeRepository(at: second, branch: "feature/second")
    try initializeRepository(at: sibling, branch: "feature/sibling")
    for path in [fixture.checkout, second, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
    let secondDirectory = try OwnedDirectory.open(path: second.path)
    let secondAdministration = try OwnedDirectory.open(path: second.appendingPathComponent(".git").path)
    let secondHead = AncestryFixture.headIdentity(try XCTUnwrap(secondAdministration.information(named: "HEAD")))
    let secondBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: secondDirectory)
    let secondCommit = try AncestryFixture.query(["rev-parse", "HEAD"], directory: secondDirectory)
    let workspace = WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    XCTAssertEqual(control.items.filter { $0.repositoryPath.hasPrefix(fixture.parent.path + "/") }.count, 3)
    let metadata = try XCTUnwrap(control.items.first { $0.repositoryPath == fixture.checkout.path && $0.branch == "feature/metadata" })
    XCTAssertNil(metadata.worktreePath)
    let target = try XCTUnwrap(control.items.first { $0.repositoryPath == fixture.checkout.path && $0.branch == "feature/work" })
    XCTAssertEqual(target.worktreePath, fixture.checkout.path)
    XCTAssertTrue(target.isDirty)
    XCTAssertNotNil(target.workingTreeActivityAt)
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    XCTAssertTrue(safe.isDirty)
    XCTAssertNotNil(safe.workingTreeActivityAt)
    let targetQueries = AncestryQueryCounter()
    let secondQueries = AncestryQueryCounter()
    let siblingQueries = AncestryQueryCounter()
    let capture = discovery.capture
    // Each checkout's second branch query is its first publication verification, after traversal has finished.
    discovery.capture = { request in
      let output = try capture(request)
      guard request.arguments == ["symbolic-ref", "--quiet", "HEAD"] else { return output }
      if request.directory.hasSameIdentity(as: fixture.checkoutDirectory) {
        _ = targetQueries.next()
      } else if request.directory.hasSameIdentity(as: secondDirectory) {
        _ = secondQueries.next()
      } else if request.directory.url.lastPathComponent == sibling.lastPathComponent, siblingQueries.next() == 2 {
        XCTAssertEqual(targetQueries.count, 2)
        XCTAssertEqual(secondQueries.count, 2)
        XCTAssertTrue(fixture.parentDirectory.matchesCurrentPath)
        try fixture.replaceParent()
        try FileManager.default.moveItem(at: fixture.temporary.appendingPathComponent("moved-parent/second"), to: second)
      }
      return output
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(targetQueries.count, 2)
    XCTAssertEqual(secondQueries.count, 2)
    XCTAssertEqual(siblingQueries.count, 3)
    try fixture.assertOnlyParentChanged()
    XCTAssertTrue(secondDirectory.matchesCurrentPath)
    XCTAssertTrue(secondDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: second.path)))
    XCTAssertTrue(secondAdministration.matchesCurrentPath)
    XCTAssertTrue(secondAdministration.hasSameIdentity(as: try OwnedDirectory.open(path: secondAdministration.url.path)))
    XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(secondAdministration.information(named: "HEAD"))), secondHead)
    XCTAssertEqual(try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: secondDirectory), secondBranch)
    XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: secondDirectory), secondCommit)
    XCTAssertFalse(
      scan.items.contains {
        $0.repositoryPath.hasPrefix(fixture.parent.path + "/") || $0.worktreePath?.hasPrefix(fixture.parent.path + "/") == true
      }, "The entire changed subtree, including fallback branch metadata, must be absent")
    XCTAssertEqual(scan.items, [safe])
    XCTAssertEqual(
      scan.diagnostics,
      [
        "Directory changed before scan publication: \(fixture.checkoutDirectory.url.path)",
        "Directory changed before scan publication: \(fixture.checkoutDirectory.url.path)",
        "Directory changed before scan publication: \(secondDirectory.url.path)",
      ])
  }

  func testLateThirdQueryParentReplacementWithholdsAllEarlierSubtreeOutcomes() throws {
    let fixture = try AncestryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.temporary) }
    let second = fixture.parent.appendingPathComponent("second")
    let sibling = fixture.root.appendingPathComponent("b-sibling")
    try runGit(["branch", "feature/metadata"], at: fixture.checkout)
    try initializeRepository(at: second, branch: "feature/second")
    try initializeRepository(at: sibling, branch: "feature/sibling")
    for path in [fixture.checkout, second, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
    let secondDirectory = try OwnedDirectory.open(path: second.path)
    let secondAdministration = try OwnedDirectory.open(path: second.appendingPathComponent(".git").path)
    let secondHead = AncestryFixture.headIdentity(try XCTUnwrap(secondAdministration.information(named: "HEAD")))
    let secondBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: secondDirectory)
    let secondCommit = try AncestryFixture.query(["rev-parse", "HEAD"], directory: secondDirectory)
    let siblingDirectory = try OwnedDirectory.open(path: sibling.path)
    let siblingAdministration = try OwnedDirectory.open(path: sibling.appendingPathComponent(".git").path)
    let siblingHead = AncestryFixture.headIdentity(try XCTUnwrap(siblingAdministration.information(named: "HEAD")))
    let workspace = WorkspaceRoot(id: "root", path: fixture.root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    let affected = control.items.filter { $0.repositoryPath.hasPrefix(fixture.parent.path + "/") }
    XCTAssertEqual(affected.count, 3)
    let metadata = try XCTUnwrap(affected.first { $0.branch == "feature/metadata" })
    XCTAssertNil(metadata.worktreePath)
    XCTAssertTrue(affected.filter { $0.branch != "feature/metadata" }.allSatisfy { $0.isDirty && $0.workingTreeActivityAt != nil })
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    XCTAssertTrue(safe.isDirty)
    XCTAssertNotNil(safe.workingTreeActivityAt)
    let targetQueries = AncestryQueryCounter()
    let secondQueries = AncestryQueryCounter()
    let siblingQueries = AncestryQueryCounter()
    let changed = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { request in
      let output = try capture(request)
      guard request.arguments == ["symbolic-ref", "--quiet", "HEAD"] else { return output }
      if request.directory.hasSameIdentity(as: fixture.checkoutDirectory) {
        _ = targetQueries.next()
      } else if request.directory.hasSameIdentity(as: secondDirectory), secondQueries.next() == 3 {
        XCTAssertEqual(targetQueries.count, 3)
        XCTAssertEqual(siblingQueries.count, 2)
        XCTAssertTrue(fixture.parentDirectory.matchesCurrentPath)
        try fixture.replaceParent()
        try FileManager.default.moveItem(at: fixture.temporary.appendingPathComponent("moved-parent/second"), to: second)
        _ = changed.next()
      } else if request.directory.hasSameIdentity(as: siblingDirectory) {
        _ = siblingQueries.next()
      }
      return output
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(changed.count, 1)
    XCTAssertEqual(targetQueries.count, 3)
    XCTAssertEqual(secondQueries.count, 3)
    XCTAssertEqual(siblingQueries.count, 3)
    try fixture.assertOnlyParentChanged()
    XCTAssertTrue(secondDirectory.matchesCurrentPath)
    XCTAssertTrue(secondDirectory.hasSameIdentity(as: try OwnedDirectory.open(path: second.path)))
    XCTAssertTrue(secondAdministration.matchesCurrentPath)
    XCTAssertTrue(secondAdministration.hasSameIdentity(as: try OwnedDirectory.open(path: secondAdministration.url.path)))
    XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(secondAdministration.information(named: "HEAD"))), secondHead)
    XCTAssertEqual(try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: secondDirectory), secondBranch)
    XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: secondDirectory), secondCommit)
    XCTAssertTrue(siblingDirectory.matchesCurrentPath)
    XCTAssertTrue(siblingAdministration.matchesCurrentPath)
    XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(siblingAdministration.information(named: "HEAD"))), siblingHead)
    XCTAssertFalse(
      scan.items.contains { $0.repositoryPath.hasPrefix(fixture.parent.path + "/") },
      "Late ancestry replacement must withhold earlier activity and branch metadata")
    XCTAssertEqual(scan.items, [safe], "Late ancestry replacement must preserve only the independent sibling")
    XCTAssertEqual(
      scan.diagnostics,
      [
        "Worktree no longer matches its repository inventory: \(secondDirectory.url.path)",
        "Working tree changed before scan publication: \(secondDirectory.url.path)",
        "Directory changed before scan publication: \(fixture.checkoutDirectory.url.path)",
        "Directory changed before scan publication: \(fixture.checkoutDirectory.url.path)",
        "Directory changed before scan publication: \(secondDirectory.url.path)",
      ])
  }

  func testSuppressedCleanDefaultFinalPassDetectsLaterSiblingHeadRetarget() throws { try assertSuppressedDefaultFinalPass(retarget: .head) }

  func testSuppressedCleanDefaultFinalPassDetectsLaterSiblingRegularGitRetarget() throws {
    try assertSuppressedDefaultFinalPass(retarget: .marker)
  }

  func testSuppressedCleanDefaultFinalPassDetectsLaterSiblingBranchRetarget() throws {
    try assertSuppressedDefaultFinalPass(retarget: .branch)
  }

  private enum DefaultRetarget: Sendable { case head, marker, branch }

  private func assertSuppressedDefaultFinalPass(retarget: DefaultRetarget) throws {
    let temporary = try makeTemporaryDirectory(prefix: "SuppressedDefault")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let root = URL(fileURLWithPath: canonicalPath(temporary)).appendingPathComponent("workspace")
    let checkout = root.appendingPathComponent("a-default")
    let sibling = root.appendingPathComponent("b-sibling")
    let main = URL(fileURLWithPath: canonicalPath(temporary)).appendingPathComponent("main")
    try initializeRepository(at: main, branch: "feature/base")
    try runGit(["commit", "--allow-empty", "-m", "Later commit"], at: main)
    let mainDirectory = try OwnedDirectory.open(path: main.path)
    let laterHead = try XCTUnwrap(String(data: AncestryFixture.query(["rev-parse", "HEAD"], directory: mainDirectory), encoding: .utf8))
      .trimmingCharacters(in: .newlines)
    try runGit(["reset", "--hard", "HEAD~1"], at: main)
    try runGit(["worktree", "add", "-b", "main", checkout.path], at: main)
    let checkoutDirectory = try OwnedDirectory.open(path: checkout.path)
    try runGit(["branch", "feature/retargeted"], at: checkout)
    let administrationPath = main.appendingPathComponent(".git/worktrees/a-default")
    let marker = checkout.appendingPathComponent(".git")
    let originalMarker = try Data(contentsOf: marker)
    let alternate = temporary.appendingPathComponent("alternate-administration")
    try FileManager.default.copyItem(at: main.appendingPathComponent(".git"), to: alternate)
    try Data("ref: refs/heads/main\n".utf8).write(to: alternate.appendingPathComponent("HEAD"))
    try runGit(["--git-dir", alternate.path, "config", "core.worktree", checkout.path], at: main)
    let administration = try OwnedDirectory.open(path: administrationPath.path)
    let originalHead = try AncestryFixture.query(["rev-parse", "HEAD"], directory: checkoutDirectory)
    let originalBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: checkoutDirectory)
    XCTAssertEqual(try XCTUnwrap(checkoutDirectory.information(named: ".git")).st_mode & S_IFMT, S_IFREG)
    try initializeRepository(at: sibling, branch: "feature/sibling")
    try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
    let siblingDirectory = try OwnedDirectory.open(path: sibling.path)
    let workspace = WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    try Data("dirty\n".utf8).write(to: checkout.appendingPathComponent("README.md"))
    let visible = discovery.scan(in: [workspace])
    XCTAssertTrue(visible.diagnostics.isEmpty, "\(visible.diagnostics)")
    let positive = try XCTUnwrap(visible.items.first { $0.worktreePath == checkout.path && $0.branch == "main" })
    XCTAssertTrue(positive.isDirty)
    XCTAssertNotNil(positive.workingTreeActivityAt)
    try runGit(["checkout", "--", "README.md"], at: checkout)
    let expectedMetadata = DiscoveredWork(
      workspaceID: positive.workspaceID, repositoryPath: positive.repositoryPath, repositoryName: positive.repositoryName,
      branch: positive.branch, upstream: positive.upstream, lastCommitSubject: positive.lastCommitSubject,
      lastCommitAt: positive.lastCommitAt)
    let controlQueries = AncestryQueryCounter()
    let capture = discovery.capture
    discovery.capture = { request in
      if request.directory.hasSameIdentity(as: checkoutDirectory), request.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
        _ = controlQueries.next()
      }
      return try capture(request)
    }
    let control = discovery.scan(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
    XCTAssertFalse(control.items.contains { $0.branch == "main" }, "Stable clean default must remain suppressed")
    XCTAssertEqual(controlQueries.count, 3, "Suppressed clean default must retain both publication verifications")
    let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
    let baseMetadata = try XCTUnwrap(control.items.first { $0.repositoryPath == positive.repositoryPath && $0.branch == "feature/base" })
    XCTAssertTrue(baseMetadata.isOutsideWorkspace)
    XCTAssertNil(baseMetadata.workingTreeActivityAt)
    XCTAssertEqual(control.items.count, 2)
    let targetQueries = AncestryQueryCounter()
    let siblingQueries = AncestryQueryCounter()
    let changed = AncestryQueryCounter()
    discovery.capture = { request in
      let output = try capture(request)
      guard request.arguments == ["symbolic-ref", "--quiet", "HEAD"] else { return output }
      if request.directory.hasSameIdentity(as: checkoutDirectory) {
        _ = targetQueries.next()
      } else if request.directory.hasSameIdentity(as: siblingDirectory), siblingQueries.next() == 2 {
        XCTAssertEqual(targetQueries.count, 2, "Retarget must follow the suppressed default's first publication verification")
        switch retarget {
        case .head: try runGit(["update-ref", "HEAD", laterHead], at: checkout)
        case .marker: try Data("gitdir: \(alternate.path)\n".utf8).write(to: marker)
        case .branch: try runGit(["symbolic-ref", "HEAD", "refs/heads/feature/retargeted"], at: checkout)
        }
        _ = changed.next()
      }
      return output
    }
    let scan = discovery.scan(in: [workspace])
    XCTAssertEqual(changed.count, 1)
    XCTAssertEqual(siblingQueries.count, 3)
    XCTAssertEqual(targetQueries.count, retarget == .branch ? 3 : 2)
    XCTAssertTrue(checkoutDirectory.matchesCurrentPath)
    XCTAssertTrue(administration.matchesCurrentPath)
    XCTAssertTrue(siblingDirectory.matchesCurrentPath)
    XCTAssertEqual(try XCTUnwrap(checkoutDirectory.information(named: ".git")).st_mode & S_IFMT, S_IFREG)
    let currentHead = try AncestryFixture.query(["rev-parse", "HEAD"], directory: checkoutDirectory)
    let currentBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: checkoutDirectory)
    if retarget == .head {
      XCTAssertNotEqual(currentHead, originalHead)
      XCTAssertEqual(currentBranch, originalBranch)
    } else {
      XCTAssertEqual(currentHead, originalHead)
      if retarget == .branch { XCTAssertNotEqual(currentBranch, originalBranch) } else { XCTAssertEqual(currentBranch, originalBranch) }
    }
    XCTAssertEqual(try Data(contentsOf: marker) == originalMarker, retarget != .marker)
    XCTAssertEqual(
      scan.items.first { $0.repositoryPath == positive.repositoryPath && $0.branch == "main" }, expectedMetadata,
      "Retargeted suppressed default must publish its original safe branch metadata")
    XCTAssertEqual(scan.items.count, 3)
    XCTAssertEqual(scan.items.first { $0.repositoryPath == sibling.path }, safe)
    XCTAssertEqual(scan.items.first { $0.repositoryPath == positive.repositoryPath && $0.branch == "feature/base" }, baseMetadata)
    XCTAssertTrue(
      scan.items.allSatisfy { $0.branch != "main" || ($0.worktreePath == nil && !$0.isDirty && $0.workingTreeActivityAt == nil) })
    XCTAssertEqual(
      scan.diagnostics,
      [
        "Worktree no longer matches its repository inventory: \(checkoutDirectory.url.path)",
        "Working tree changed before scan publication: \(checkoutDirectory.url.path)",
      ])
  }

  func testInventoryUsesWidestGrantInBothOrdersAndWithholdsMovedLeafActivity() throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture()
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let main = fixture.root.appendingPathComponent("b-main")
      let linked = fixture.parent.appendingPathComponent("linked")
      let sibling = fixture.root.appendingPathComponent("c-sibling")
      try initializeRepository(at: main)
      try runGit(["worktree", "add", "-b", "feature/linked", linked.path], at: main)
      try initializeRepository(at: sibling, branch: "feature/sibling")
      for path in [linked, sibling] { try Data("dirty\n".utf8).write(to: path.appendingPathComponent("README.md")) }
      let leaf = try OwnedDirectory.open(path: linked.path)
      let common = try OwnedDirectory.open(path: main.appendingPathComponent(".git").path)
      let linkedHead = try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf)
      let linkedBranch = try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf)
      let linkedAdminPath = try XCTUnwrap(
        String(data: AncestryFixture.query(["rev-parse", "--absolute-git-dir"], directory: leaf), encoding: .utf8)
      ).trimmingCharacters(in: .newlines)
      let linkedAdmin = try OwnedDirectory.open(path: canonicalWorkspacePath(linkedAdminPath))
      let linkedHeadIdentity = AncestryFixture.headIdentity(try XCTUnwrap(linkedAdmin.information(named: "HEAD")))
      let workspaces = fixture.workspaces(narrow: linked, narrowFirst: narrowFirst)
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.enumerateDirectory = { directory in
        try directory.entries().filter { directory.url.lastPathComponent != "workspace" || $0 != "a-parent" }
      }
      let control = discovery.scan(in: workspaces)
      let positive = try XCTUnwrap(control.items.first { $0.repositoryPath == main.path && $0.branch == "feature/linked" })
      XCTAssertEqual(positive.worktreePath, linked.path)
      XCTAssertTrue(positive.isDirty)
      XCTAssertNotNil(positive.workingTreeActivityAt)
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      discovery.directoryOpened = { directory in
        guard directory.lastPathComponent == "c-sibling" else { return }
        do {
          try fixture.replaceParent(retaining: "linked")
          try FileManager.default.moveItem(at: fixture.temporary.appendingPathComponent("moved-parent/repo"), to: fixture.checkout)
        } catch { XCTFail("Could not replace inventory ancestry: \(error)") }
      }
      let scan = discovery.scan(in: workspaces)
      try fixture.assertOnlyParentChanged()
      XCTAssertTrue(leaf.matchesCurrentPath)
      XCTAssertTrue(leaf.hasSameIdentity(as: try OwnedDirectory.open(path: linked.path)))
      XCTAssertTrue(common.matchesCurrentPath)
      XCTAssertTrue(linkedAdmin.matchesCurrentPath)
      XCTAssertTrue(linkedAdmin.hasSameIdentity(as: try OwnedDirectory.open(path: canonicalWorkspacePath(linkedAdminPath))))
      XCTAssertEqual(try AncestryFixture.query(["rev-parse", "HEAD"], directory: leaf), linkedHead)
      XCTAssertEqual(try AncestryFixture.query(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: leaf), linkedBranch)
      XCTAssertEqual(AncestryFixture.headIdentity(try XCTUnwrap(linkedAdmin.information(named: "HEAD"))), linkedHeadIdentity)
      let metadata = try XCTUnwrap(scan.items.first { $0.repositoryPath == main.path && $0.branch == "feature/linked" })
      XCTAssertNil(metadata.worktreePath)
      XCTAssertFalse(metadata.isDirty)
      XCTAssertNil(metadata.workingTreeActivityAt)
      XCTAssertEqual(metadata.lastCommitAt, positive.lastCommitAt)
      XCTAssertEqual(metadata.lastCommitSubject, positive.lastCommitSubject)
      XCTAssertTrue(scan.items.filter { $0.branch == "feature/linked" }.allSatisfy { $0.worktreePath == nil && !$0.isDirty })
      XCTAssertTrue(scan.items.contains { $0.repositoryPath == sibling.path && $0.isDirty && $0.workingTreeActivityAt != nil })
      XCTAssertTrue(scan.diagnostics.contains { $0.contains("a-parent/linked") && $0.contains("no longer matches") }, "\(scan.diagnostics)")
    }
  }

  func testCurrentCheckoutUsesWidestGrantAndRejectsAboveRepositoryParentReplacement() throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture()
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let workspaces = fixture.workspaces(narrow: fixture.checkout, narrowFirst: narrowFirst)
      let database = fixture.temporary.appendingPathComponent("current.sqlite3")
      let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
      for workspace in workspaces { _ = try store.addWorkspace(path: workspace.path) }
      let owner = try registerWork(in: store, sessionID: "owner", repositoryPath: fixture.checkout.path)
      XCTAssertEqual(
        try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: fixture.checkout.path).map(\.id), [owner.id])
      let before = try store.item(id: owner.id)
      var checkout = GitCheckoutDiscovery(runtime: fixtureRuntime)
      let capture = checkout.capture
      checkout.capture = { request in
        let output = try capture(request)
        if request.arguments == ["symbolic-ref", "--quiet", "HEAD"] { try fixture.replaceParent() }
        return output
      }
      var options = ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)
      options.checkoutDiscovery = checkout
      let observing = LogbookStore(runtime: fixtureRuntime, databaseURL: database, observationOptions: options)
      XCTAssertTrue(try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: fixture.checkout.path).isEmpty)
      XCTAssertEqual(try observing.item(id: owner.id), before)
      try fixture.assertOnlyParentChanged()
    }
  }

  func testHistoricalCheckoutUsesWidestGrantAndDiagnosesAboveRepositoryParentReplacement() throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture()
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let codex = fixture.temporary.appendingPathComponent(".codex/sessions")
      let claude = fixture.temporary.appendingPathComponent(".claude/projects")
      for directory in [codex, claude] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
      let transcript = codex.appendingPathComponent("owner.jsonl")
      try Data("{\"payload\":{\"id\":\"owner\",\"cwd\":\"\(fixture.checkout.path)\"}}\n".utf8).write(to: transcript)
      let workspaces = fixture.workspaces(narrow: fixture.checkout, narrowFirst: narrowFirst)
      var discovery = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
      let control = discovery.scan(in: workspaces, since: .distantPast)
      XCTAssertEqual(control.items.map(\.sessionID), ["owner"])
      XCTAssertEqual(control.items.first?.verifiedCheckout?.branch, "feature/work")
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      let capture = discovery.checkoutDiscovery.capture
      // The second administrative binding query follows the repeated branch query and first native HEAD sample.
      let queries = AncestryQueryCounter()
      discovery.checkoutDiscovery.capture = { request in
        let output = try capture(request)
        if request.arguments == ["rev-parse", "--absolute-git-dir"], queries.next() == 2 { try fixture.replaceParent() }
        return output
      }
      let scan = discovery.scan(in: workspaces, since: .distantPast)
      XCTAssertTrue(scan.items.isEmpty)
      XCTAssertEqual(queries.count, 2)
      XCTAssertTrue(
        scan.diagnostics.contains { $0.contains("No verifiable Git checkout") && $0.contains("owner.jsonl") }, "\(scan.diagnostics)")
      try fixture.assertOnlyParentChanged()
    }
  }

  func testNarrowTraversalKeepsOwnDepthButCannotPublishAfterCapturedWiderParentChanges() throws {
    for narrowFirst in [false, true] {
      let fixture = try AncestryFixture(deep: true)
      defer { try? FileManager.default.removeItem(at: fixture.temporary) }
      let narrow = fixture.parent.appendingPathComponent("narrow")
      let trigger = narrow.appendingPathComponent("z-trigger")
      let sibling = fixture.root.appendingPathComponent("b-sibling")
      try FileManager.default.createDirectory(at: trigger, withIntermediateDirectories: false)
      try initializeRepository(at: sibling, branch: "feature/sibling")
      try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
      let narrowDirectory = try OwnedDirectory.open(path: narrow.path)
      let workspaces = fixture.workspaces(narrow: narrow, narrowFirst: narrowFirst)
      var discovery = GitDiscovery(runtime: fixtureRuntime, maximumDepth: 2)
      let broadOnly = discovery.scan(in: workspaces.filter { $0.id == "broad" })
      XCTAssertFalse(broadOnly.items.contains { $0.repositoryPath == fixture.checkout.path })
      let control = discovery.scan(in: workspaces)
      XCTAssertTrue(control.items.contains { $0.repositoryPath == fixture.checkout.path && $0.workspaceID == "narrow" })
      let safe = try XCTUnwrap(control.items.first { $0.repositoryPath == sibling.path })
      discovery.directoryOpened = { directory in
        guard directory.lastPathComponent == "z-trigger" else { return }
        do { try fixture.replaceParent(retaining: "narrow") } catch { XCTFail("Could not replace wider traversal ancestry: \(error)") }
      }
      let scan = discovery.scan(in: workspaces)
      try fixture.assertOnlyParentChanged()
      XCTAssertTrue(narrowDirectory.matchesCurrentPath)
      XCTAssertFalse(scan.items.contains { $0.repositoryPath == fixture.checkout.path })
      XCTAssertEqual(scan.items.first { $0.repositoryPath == sibling.path }, safe)
      XCTAssertTrue(
        scan.diagnostics.contains { $0.contains("a-parent/narrow/deep/repo") && $0.contains("changed before scan publication") },
        "\(scan.diagnostics)")
    }
  }
}

struct OwnedFixtureCleanupOperations {
  var fstat: (_ descriptor: Int32, _ information: UnsafeMutablePointer<stat>) -> Int32 = { Darwin.fstat($0, $1) }
  var afterPathMatch: ((_ directory: OwnedDirectory) -> Void)?
  var removal = NativeFixtureRemovalOperations()
}

func removeOwnedDirectoryFixture(
  _ directory: OwnedDirectory, operations: OwnedFixtureCleanupOperations = OwnedFixtureCleanupOperations(), file: StaticString = #filePath,
  line: UInt = #line
) {
  var information = stat()
  let result = operations.fstat(directory.descriptor, &information)
  let errorNumber = errno
  guard result == 0 else {
    let error = contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)),
      operation: "Inspect owned fixture cleanup descriptor \(directory.url.path)")
    return XCTFail("Owned fixture cleanup failed: \(error)", file: file, line: line)
  }
  XCTAssertEqual(information.st_uid, getuid(), file: file, line: line)
  guard directory.matchesCurrentPath else { return XCTFail("Owned fixture identity changed before cleanup", file: file, line: line) }
  operations.afterPathMatch?(directory)
  do {
    let current = try NativeDirectoryCreationIdentity(at: directory.url)
    XCTAssertEqual(current.device, information.st_dev, file: file, line: line)
    XCTAssertEqual(current.inode, information.st_ino, file: file, line: line)
    XCTAssertEqual(current.uid, information.st_uid, file: file, line: line)
    guard current.device == information.st_dev, current.inode == information.st_ino, current.uid == information.st_uid else {
      return XCTFail("Native fixture identity changed before cleanup", file: file, line: line)
    }
    try current.remove(at: directory.url, operations: operations.removal)
    print("OWNED_FIXTURE_REMOVED \(directory.url.path) \(information.st_dev) \(information.st_ino) \(information.st_uid)")
  } catch { XCTFail("Owned fixture cleanup failed: \(error)", file: file, line: line) }
}

// The lock protects numbering observed inside the Sendable Git capture callback.
private final class AncestryQueryCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func next() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }
  var count: Int { lock.withLock { value } }
}
