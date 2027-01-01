import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

// The lock serializes every increment of the counter shared with Git query callbacks.
private final class ScanQueryCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func next() -> Int {
    lock.withLock {
      value += 1;
      return value
    }
  }
}

final class ScanOmissionTests: XCTestCase {
  func testRenameAndCopyConsumeStatusLookingCompanionAndKeepDestinationDate() throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let repository = owned.url.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let decoy = repository.appendingPathComponent("decoy")
    try Data("decoy".utf8).write(to: decoy)
    try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(100)], ofItemAtPath: decoy.path)
    for status in ["R ", "C "] {
      let destination = status.first == "R" ? "renamed" : "copied"
      let path = repository.appendingPathComponent(destination)
      try Data("destination".utf8).write(to: path)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
      var discovery = folderDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "status" {
          return SubprocessOutput(
            status: 0, standardOutput: Data((status + " " + destination + "\0 M decoy\0").utf8), standardError: Data())
        }
        return try capture(query)
      }
      let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: owned.url.path, name: "root", addedAt: .distantPast)])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
      XCTAssertEqual(item.workingTreeActivityAt, date, "Valid rename/copy must credit only its destination modification date")
      XCTAssertTrue(item.isDirty)
      XCTAssertEqual(scan.diagnostics, [], "Valid rename/copy companion must cause zero omissions")
    }
  }

  func testSuccessfulWrongToplevelWithholdsCheckoutAtInitialAndPublicationProof() throws {
    for failingQuery in [1, 3] {
      let fixture = try UnicodeGitFixture()
      let owned = try OwnedDirectory.open(path: fixture.directory.path)
      defer {
        XCTAssertTrue(owned.matchesCurrentPath)
        fixture.remove()
      }
      let attached = fixture.directory.appendingPathComponent("linked")
      let sibling = fixture.directory.appendingPathComponent("sibling")
      try UnicodeGitFixture.git(["worktree", "add", "-b", "feature/proof", attached.path], at: fixture.repository)
      try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
      try UnicodeGitFixture.git(["init", "-b", "feature/sibling"], at: sibling)
      try UnicodeGitFixture.git(
        ["-c", "user.name=Tests", "-c", "user.email=tests@logbook.local", "commit", "--allow-empty", "-m", "Sibling"], at: sibling)
      try fixture.dirty(attached, at: fixture.evaluatedAt.addingTimeInterval(-60))
      let ancestry = try owned.descendantAncestry(to: attached.path)
      let proofPath = try XCTUnwrap(ancestry.last).url.path
      let nativeProof = try checkoutProofBytes(at: attached)
      var baseline = fixtureDiscovery(fixture, excluding: attached)
      let control = try XCTUnwrap(baseline.scan(in: [fixture.workspace]).items.first { $0.branch == "feature/proof" })
      XCTAssertEqual(control.worktreePath, attached.path)
      XCTAssertTrue(control.isDirty)
      XCTAssertNotNil(control.workingTreeActivityAt)
      let queries = ScanQueryCounter()
      let capture = baseline.capture
      baseline.capture = { query in
        let output = try capture(query)
        if macOSRootAlias(query.directory.url.path) == attached.path && query.arguments == ["rev-parse", "--show-toplevel"] {
          XCTAssertEqual(output.status, 0)
          XCTAssertEqual(output.standardOutput, Data((attached.path + "\n").utf8))
          if queries.next() == failingQuery {
            return SubprocessOutput(status: 0, standardOutput: Data((sibling.path + "\n").utf8), standardError: Data())
          }
        }
        return output
      }
      let scan = baseline.scan(in: [fixture.workspace])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "feature/proof" })
      XCTAssertNil(item.worktreePath, "Successful wrong toplevel must withhold checkout")
      XCTAssertFalse(item.isDirty)
      XCTAssertNil(item.workingTreeActivityAt)
      XCTAssertEqual(item.lastCommitAt, control.lastCommitAt)
      XCTAssertEqual(item.lastCommitSubject, control.lastCommitSubject)
      XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.worktreePath == sibling.path })
      XCTAssertEqual(
        scan.diagnostics,
        failingQuery == 1
          ? ["Worktree no longer matches its repository inventory: \(proofPath)"]
          : [
            "Worktree no longer matches its repository inventory: \(proofPath)",
            "Working tree changed before scan publication: \(proofPath)",
          ])
      XCTAssertEqual(queries.next(), failingQuery + 1)
      XCTAssertEqual(try checkoutProofBytes(at: attached), nativeProof)
      XCTAssertTrue(ancestry.allSatisfy { $0.matchesCurrentPath })
    }
  }

  func testInventoryOnlyAndPublicationSymlinkMarkerToSameAdministrationWithholdCheckout() throws {
    for late in [false, true] {
      let fixture = try UnicodeGitFixture()
      let owned = try OwnedDirectory.open(path: fixture.directory.path)
      defer {
        XCTAssertTrue(owned.matchesCurrentPath)
        fixture.remove()
      }
      let attached = fixture.directory.appendingPathComponent("linked")
      let sibling = fixture.directory.appendingPathComponent("sibling")
      try UnicodeGitFixture.git(["worktree", "add", "-b", "feature/proof", attached.path], at: fixture.repository)
      try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
      try UnicodeGitFixture.git(["init", "-b", "feature/sibling"], at: sibling)
      try UnicodeGitFixture.git(
        ["-c", "user.name=Tests", "-c", "user.email=tests@logbook.local", "commit", "--allow-empty", "-m", "Sibling"], at: sibling)
      try fixture.dirty(attached, at: fixture.evaluatedAt.addingTimeInterval(-60))
      let ancestry = try owned.descendantAncestry(to: attached.path)
      let proofPath = try XCTUnwrap(ancestry.last).url.path
      let nativeProof = try checkoutProofBytes(at: attached)
      let administrationPath = try XCTUnwrap(GitOutput.line(from: nativeProof[4]))
      let administration = try OwnedDirectory.open(path: administrationPath)
      var discovery = fixtureDiscovery(fixture, excluding: attached)
      let control = try XCTUnwrap(discovery.scan(in: [fixture.workspace]).items.first { $0.branch == "feature/proof" })
      XCTAssertTrue(control.isDirty)
      XCTAssertEqual(control.worktreePath, attached.path)
      XCTAssertNotNil(control.workingTreeActivityAt)
      let marker = attached.appendingPathComponent(".git")
      let replaceMarker: @Sendable () throws -> Void = {
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createSymbolicLink(atPath: marker.path, withDestinationPath: administrationPath)
        var information = stat()
        XCTAssertEqual(lstat(marker.path, &information), 0)
        XCTAssertEqual(information.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: marker.path), administrationPath)
      }
      let branches = ScanQueryCounter()
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if macOSRootAlias(query.directory.url.path) == attached.path && query.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
          XCTAssertEqual(output.status, 0)
          XCTAssertEqual(output.standardOutput, Data("refs/heads/feature/proof\n".utf8))
          if branches.next() == 2 && late { try replaceMarker() }
        }
        return output
      }
      if !late { try replaceMarker() }
      let scan = discovery.scan(in: [fixture.workspace])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "feature/proof" })
      XCTAssertNil(item.worktreePath, "Same-admin symlink marker must withhold checkout")
      XCTAssertFalse(item.isDirty)
      XCTAssertNil(item.workingTreeActivityAt)
      XCTAssertEqual(item.lastCommitAt, control.lastCommitAt)
      XCTAssertEqual(item.lastCommitSubject, control.lastCommitSubject)
      XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.worktreePath == sibling.path })
      XCTAssertEqual(
        scan.diagnostics,
        late
          ? [
            "Worktree no longer matches its repository inventory: \(proofPath)",
            "Working tree changed before scan publication: \(proofPath)",
          ] : ["Worktree no longer matches its repository inventory: \(proofPath)"])
      XCTAssertEqual(branches.next(), late ? 3 : 1, "Inventory-only checkout bypasses repository traversal")
      XCTAssertEqual(try checkoutProofBytes(at: attached), nativeProof)
      XCTAssertTrue(administration.matchesCurrentPath)
      XCTAssertTrue(administration.hasSameIdentity(as: try OwnedDirectory.open(path: administrationPath)))
      XCTAssertTrue(ancestry.allSatisfy { $0.matchesCurrentPath })
    }
  }

  private func fixtureDiscovery(_ fixture: UnicodeGitFixture, excluding checkout: URL) -> GitDiscovery {
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    discovery.now = { fixture.evaluatedAt }
    discovery.enumerateDirectory = { directory in
      try directory.entries().filter { macOSRootAlias(directory.url.path) != fixture.directory.path || $0 != checkout.lastPathComponent }
    }
    discovery.directoryOpened = { directory in
      XCTAssertNotEqual(macOSRootAlias(directory.path), checkout.path, "Inventory-only checkout must not be visited")
    }
    return discovery
  }

  private func checkoutProofBytes(at checkout: URL) throws -> [Data] {
    try [
      ["rev-parse", "--show-toplevel"], ["rev-parse", "HEAD"], ["symbolic-ref", "--quiet", "--short", "HEAD"],
      ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["rev-parse", "--absolute-git-dir"],
    ].map { try UnicodeGitFixture.git($0, at: checkout) }
  }

  @MainActor func testCancellationAfterReturnedStatusWithManyFlatDirtyPathsWithholdsScan() async throws {
    let base = try makeTemporaryDirectory(prefix: "CancelledFlatStatus")
    defer { try? FileManager.default.removeItem(at: base) }
    try initializeRepository(at: base, branch: "feature/work")
    for index in 0..<256 { try Data("dirty\n".utf8).write(to: base.appendingPathComponent("dirty-\(index).txt")) }
    let root = WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())
    let baseline = folderDiscovery(runtime: fixtureRuntime).scan(in: [root])
    XCTAssertTrue(baseline.items.contains { $0.isDirty && $0.workingTreeActivityAt != nil })
    let queries = ScanQueryCounter()
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if query.arguments.first == "status" {
        XCTAssertEqual(output.standardOutput.split(separator: 0).count, 256)
        _ = queries.next()
        withUnsafeCurrentTask { $0?.cancel() }
      }
      return output
    }
    let cancelledDiscovery = discovery
    let scan = await Task.detached { cancelledDiscovery.scan(in: [root]) }.value
    XCTAssertTrue(scan.items.isEmpty, "Cancelled status must not publish inferred activity")
    XCTAssertEqual(queries.next(), 2, "Cancelled status must not retry Git status")
    let (store, storage) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
    defer { try? FileManager.default.removeItem(at: storage) }
    _ = try store.addWorkspace(path: base.path)
    _ = try registerWork(in: store, repositoryPath: base.path, branch: "feature/work")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: cancelledDiscovery,
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: storage.appendingPathComponent("codex"),
        claudeProjectsURL: storage.appendingPathComponent("claude")))
    await model.refresh()
    XCTAssertNil(model.lastDiscoveryAt, "Cancelled returned status must not publish an app scan")
    XCTAssertTrue(model.discoveredWork.isEmpty)
    XCTAssertNil(model.visibleItems.first?.observedActivityAt)
    XCTAssertNil(try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces().first?.lastScannedAt)
    XCTAssertFalse(model.isDiscovering)
    XCTAssertEqual(queries.next(), 4, "App scan must issue one status without retry")
  }

  func testNativeMetadataOperationsPreserveCancellationError() async throws {
    let base = try makeTemporaryDirectory(prefix: "CancelledNativeMetadata")
    let directory = try OwnedDirectory.open(path: base.path)
    defer { removeOwnedDirectoryFixture(directory) }
    try Data("regular\n".utf8).write(to: base.appendingPathComponent("regular"))
    let childURL = base.appendingPathComponent("ordinary")
    try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: false)
    XCTAssertTrue(try directory.child(named: "ordinary").hasSameIdentity(as: OwnedDirectory.open(path: childURL.path)))
    let regular = try directory.openRegularFile(named: "regular")
    defer { try? regular.close() }
    XCTAssertEqual(try regular.readToEnd(), Data("regular\n".utf8))
    XCTAssertFalse(try directory.isPackageOrBundle())
    XCTAssertEqual(try directory.descendantAncestry(to: directory.url.path).count, 1)
    XCTAssertTrue(try OwnedDirectory.open(path: base.path).hasSameIdentity(as: directory))
    XCTAssertNotNil(try directory.information(named: "regular"))
    XCTAssertNotNil(try directory.modificationDate(relativePath: "regular"))
    try await Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      XCTAssertThrowsError(try directory.child(named: "ordinary"), "child must preserve cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.openRegularFile(named: "regular"), "openRegularFile must preserve cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.isPackageOrBundle(), "isPackageOrBundle must preserve cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.descendantAncestry(to: directory.url.path), "equal-root ancestry must preserve entry cancellation")
      { XCTAssertTrue($0 is CancellationError) }
      XCTAssertThrowsError(try OwnedDirectory.open(path: base.path), "non-root absolute open must preserve component-loop cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.information(named: "regular"), "information must preserve cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.modificationDate(relativePath: "regular"), "modificationDate must preserve cancellation") {
        XCTAssertTrue($0 is CancellationError)
      }
      XCTAssertThrowsError(try directory.modificationDate(relativePath: "/regular"), "cancellation precedes path rejection") {
        XCTAssertTrue($0 is CancellationError)
      }
    }.value
  }

  func testUntrackedAndDirtySubmoduleDirectoriesOmitDatesWhileRegularFileSurvives() throws {
    let base = try makeTemporaryDirectory(prefix: "DirtyDirectoryDates")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("repo")
    let moduleSource = base.appendingPathComponent("module-source")
    try initializeRepository(at: repository)
    try initializeRepository(at: moduleSource)
    try runGit(["-c", "protocol.file.allow=always", "submodule", "add", moduleSource.path, "module"], at: repository)
    try runGit(["commit", "-am", "Add local module"], at: repository)
    try Data("dirty module\n".utf8).write(to: repository.appendingPathComponent("module/README.md"))
    let untracked = repository.appendingPathComponent("untracked")
    try FileManager.default.createDirectory(at: untracked, withIntermediateDirectories: true)
    try Data("untracked\n".utf8).write(to: untracked.appendingPathComponent("file"))
    let root = WorkspaceRoot(id: "root", path: repository.path, name: "root", addedAt: fixtureRuntime.now())
    let scan = folderDiscovery(runtime: fixtureRuntime).scan(in: [root])
    let item = try XCTUnwrap(scan.items.first { $0.repositoryPath == canonicalPath(repository) && $0.branch == "main" })
    XCTAssertTrue(item.isDirty)
    XCTAssertNil(item.workingTreeActivityAt, "Directories cannot infer a regular dirty-file date")
    XCTAssertTrue(scan.diagnostics.contains("Could not read modification dates for 2 dirty paths in \(repository.path)"))
    let regular = repository.appendingPathComponent("regular.txt")
    let date = Date(timeIntervalSince1970: 1_000)
    try Data("regular\n".utf8).write(to: regular)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: regular.path)
    let control = folderDiscovery(runtime: fixtureRuntime).scan(in: [root])
    XCTAssertEqual(
      control.items.first { $0.repositoryPath == canonicalPath(repository) && $0.branch == "main" }?.workingTreeActivityAt, date)
    XCTAssertTrue(control.diagnostics.contains("Could not read modification dates for 2 dirty paths in \(repository.path)"))
  }

  func testDirtyDetachedProofRejectsUnexpectedStatusUnreadableOutputAndCaptureFailureAtPublication() throws {
    let base = try makeTemporaryDirectory(prefix: "DetachedBranchProof")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("a-repo")
    let detached = base.appendingPathComponent("b-detached")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "--detach", detached.path, "HEAD"], at: repository)
    try Data("dirty\n".utf8).write(to: detached.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())
    var baseline = folderDiscovery(runtime: fixtureRuntime)
    baseline.enumerateDirectory = { directory in try directory.entries().filter { directory.url.path != base.path || $0 != "b-detached" } }
    let control = baseline.scan(in: [workspace])
    let positive = try XCTUnwrap(control.items.first { $0.branch.hasPrefix("detached@") })
    XCTAssertTrue(positive.isDirty)
    XCTAssertEqual(positive.worktreePath, canonicalPath(detached))
    XCTAssertNotNil(positive.workingTreeActivityAt)
    for failure in ["status", "stdout", "capture"] {
      for failingQuery in [1, 3] {
        let queries = ScanQueryCounter()
        var discovery = baseline
        let capture = discovery.capture
        discovery.capture = { query in
          let output = try capture(query)
          if query.directory.url.path == detached.path && query.arguments == ["symbolic-ref", "--quiet", "HEAD"]
            && queries.next() >= failingQuery
          {
            if failure == "capture" {
              throw NSError(domain: "DetachedProof", code: 7, userInfo: [NSLocalizedDescriptionKey: "injected detached capture failure"])
            }
            return SubprocessOutput(
              status: failure == "status" ? 2 : 1, standardOutput: failure == "stdout" ? Data([0xff]) : Data(), standardError: Data())
          }
          return output
        }
        let scan = discovery.scan(in: [workspace])
        let items = scan.items.filter { $0.branch.hasPrefix("detached@") }
        XCTAssertTrue(
          items.allSatisfy { !$0.isDirty && $0.worktreePath == nil && $0.workingTreeActivityAt == nil },
          "detached evidence withheld: \(failure), query \(failingQuery)")
        XCTAssertTrue(
          scan.diagnostics.contains { $0.contains(detached.path) && ($0.contains("verify worktree") || $0.contains("no longer matches")) },
          "\(scan.diagnostics)")
        if failingQuery == 3 {
          XCTAssertGreaterThanOrEqual(queries.next(), 4)
          XCTAssertTrue(scan.diagnostics.contains { $0.contains("Working tree changed before scan publication: \(detached.path)") })
        }
      }
    }
  }

  func testAttachedProofRejectsFailedStatusAndMalformedMatchingBranchAtInitialAndFinalVerification() throws {
    let base = try makeTemporaryDirectory(prefix: "AttachedBranchProof")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("a-repo")
    let attached = base.appendingPathComponent("b-attached")
    let branch = "feature/\u{FFFD}"
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", branch, attached.path], at: repository)
    try Data("dirty\n".utf8).write(to: attached.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())
    var baseline = folderDiscovery(runtime: fixtureRuntime)
    baseline.enumerateDirectory = { directory in try directory.entries().filter { directory.url.path != base.path || $0 != "b-attached" } }
    let positive = try XCTUnwrap(baseline.scan(in: [workspace]).items.first { $0.branch == branch })
    XCTAssertTrue(positive.isDirty)
    XCTAssertEqual(positive.worktreePath, canonicalPath(attached))
    XCTAssertNotNil(positive.workingTreeActivityAt)
    for failure in ["status", "utf8"] {
      for failingQuery in [1, 3] {
        let queries = ScanQueryCounter()
        var discovery = baseline
        let capture = discovery.capture
        discovery.capture = { query in
          let output = try capture(query)
          if query.directory.url.path == attached.path && query.arguments == ["symbolic-ref", "--quiet", "HEAD"]
            && queries.next() == failingQuery
          {
            return SubprocessOutput(
              status: failure == "status" ? 2 : 0,
              standardOutput: failure == "status" ? output.standardOutput : Data("refs/heads/feature/".utf8) + Data([0xff, 0x0a]),
              standardError: Data())
          }
          return output
        }
        let scan = discovery.scan(in: [workspace])
        let item = try XCTUnwrap(scan.items.first { $0.branch == branch })
        XCTAssertFalse(item.isDirty, "\(failure), query \(failingQuery)")
        XCTAssertNil(item.worktreePath, "\(failure), query \(failingQuery)")
        XCTAssertNil(item.workingTreeActivityAt, "\(failure), query \(failingQuery)")
        XCTAssertTrue(scan.diagnostics.contains { $0.contains("no longer matches its repository inventory: \(attached.path)") })
        if failingQuery == 3 {
          XCTAssertEqual(queries.next(), 4)
          XCTAssertTrue(scan.diagnostics.contains("Working tree changed before scan publication: \(attached.path)"))
        }
      }
    }
  }

  func testSymlinkedGitMarkerOmitsRepositoryBeforeAnyQueryAndKeepsSibling() throws {
    let base = try makeTemporaryDirectory(prefix: "SymlinkedGitMarker")
    defer { try? FileManager.default.removeItem(at: base) }
    let failed = base.appendingPathComponent("a-failed")
    let valid = base.appendingPathComponent("z-valid")
    let outside = try makeTemporaryDirectory(prefix: "OutsideGitMarker")
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
    try initializeRepository(at: outside)
    try initializeRepository(at: valid, branch: "feature/valid")
    try FileManager.default.createSymbolicLink(
      at: failed.appendingPathComponent(".git"), withDestinationURL: outside.appendingPathComponent(".git"))
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.directory.url.path == failed.path { XCTFail("Symlinked marker reached Git") }
      return try capture(query)
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertEqual(scan.diagnostics, ["Skipped symlinked Git marker in \(failed.path)"])
    XCTAssertEqual(scan.items.map(\.branch), ["feature/valid"])
  }

  func testShortMalformedStatusReportsOmittedDateAndKeepsSibling() throws {
    let base = try makeTemporaryDirectory(prefix: "MalformedStatus")
    defer { try? FileManager.default.removeItem(at: base) }
    let failed = base.appendingPathComponent("a-failed")
    let valid = base.appendingPathComponent("z-valid")
    try initializeRepository(at: failed)
    try initializeRepository(at: valid, branch: "feature/valid")
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.directory.url.path == failed.path && query.arguments.first == "status" {
        return SubprocessOutput(status: 0, standardOutput: Data(" M\0".utf8), standardError: Data())
      }
      return try capture(query)
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertEqual(scan.diagnostics, ["Could not read modification dates for 1 dirty paths in \(failed.path)"])
    XCTAssertTrue(scan.items.contains { $0.branch == "main" && $0.isDirty })
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/valid" })
  }
  func testGitMarkerMetadataFailureReportsExactOmissionAndKeepsSibling() throws {
    let base = try makeTemporaryDirectory(prefix: "MarkerMetadataFailure")
    defer { try? FileManager.default.removeItem(at: base) }
    let failed = base.appendingPathComponent("a-failed")
    let valid = base.appendingPathComponent("z-valid")
    try FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
    try initializeRepository(at: valid)
    try runGit(["checkout", "-b", "feature/valid"], at: valid)
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    discovery.markerInformation = { directory in
      if directory.url.path == failed.path {
        throw NSError(domain: "ScanOmissionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "injected marker failure"])
      }
      return try directory.information(named: ".git")
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertEqual(scan.diagnostics, ["Could not inspect Git marker in \(failed.path): injected marker failure"])
    XCTAssertEqual(scan.items.map(\.branch), ["feature/valid"])
  }

  func testGitEnumerationFailureReportsExactOmissionAndKeepsSibling() throws {
    let fixture = try NativeOwnershipFixture(prefix: "GitEnumerationFailure")
    let base = fixture.directory
    defer { fixture.clean() }
    let failed = base.appendingPathComponent("a-failed")
    let valid = base.appendingPathComponent("z-valid")
    try FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
    try Data("entry".utf8).write(to: failed.appendingPathComponent("entry"))
    try initializeRepository(at: valid)
    try runGit(["checkout", "-b", "feature/valid"], at: valid)
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let probe = NativeEnumerationProbe(.errorAtEOF)
    discovery.enumerateDirectory = { directory in
      if directory.url.path == failed.path {
        do {
          let entries = try directory.entries(operations: probe.operations)
          probe.assertStreamClosed()
          return entries
        } catch {
          probe.assertStreamClosed()
          assertNativePOSIXRefusal(error, code: EIO, operation: "Read directory entries in \(directory.url.path)")
          throw error
        }
      }
      return try directory.entries()
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
    XCTAssertEqual(
      scan.diagnostics,
      ["Could not enumerate workspace directory \(failed.path): Read directory entries in \(failed.path): \(cause.localizedDescription)"],
      "Native Git enumeration error must report its exact omission")
    XCTAssertEqual(probe.nativeNames, ["entry"])
    XCTAssertTrue(probe.nativeEOF)
    XCTAssertEqual(scan.items.map(\.branch), ["feature/valid"])
  }

  func testHarnessEnumerationFailureReportsExactOmissionAndKeepsSibling() throws {
    let fixture = try harnessFixture(nested: true)
    let creation = try NativeDirectoryCreationIdentity(at: fixture.base)
    defer { XCTAssertNoThrow(try creation.remove(at: fixture.base)) }
    let failed = fixture.codex.appendingPathComponent("a-failed")
    try FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
    try Data("entry".utf8).write(to: failed.appendingPathComponent("entry"))
    var discovery = fixture.discovery
    let probe = NativeEnumerationProbe(.errorAtEOF)
    discovery.enumerateDirectory = { directory in
      if directory.url.path == failed.path {
        do {
          let entries = try directory.entries(operations: probe.operations)
          probe.assertStreamClosed()
          return entries
        } catch {
          probe.assertStreamClosed()
          assertNativePOSIXRefusal(error, code: EIO, operation: "Read directory entries in \(directory.url.path)")
          throw error
        }
      }
      return try directory.entries()
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
    XCTAssertEqual(
      scan.diagnostics,
      ["Could not enumerate harness sessions at \(failed.path): Read directory entries in \(failed.path): \(cause.localizedDescription)"],
      "Native harness enumeration error must report its exact omission")
    XCTAssertEqual(probe.nativeNames, ["entry"])
    XCTAssertTrue(probe.nativeEOF)
    XCTAssertEqual(scan.items.map(\.sessionID), ["owner"])
  }
  func testCheckoutRejectsReplacedDirectoryWithStableWorkspace() throws {
    let base = try makeTemporaryDirectory(prefix: "CheckoutIdentity")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    let checkout = workspace.appendingPathComponent("repo")
    let replacement = base.appendingPathComponent("replacement")
    try initializeRepository(at: checkout)
    try initializeRepository(at: replacement)
    let output: @Sendable (_ query: GitCheckoutQuery) -> SubprocessOutput = { query in
      let value = query.arguments.first == "rev-parse" ? checkout.path : "refs/heads/main"
      return SubprocessOutput(status: 0, standardOutput: Data("\(value)\n".utf8), standardError: Data())
    }
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime, capture: output).checkout(
        at: checkout.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let changed = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        if query.arguments.first == "symbolic-ref" {
          try? FileManager.default.moveItem(at: checkout, to: base.appendingPathComponent("old-repo"))
          try? FileManager.default.moveItem(at: replacement, to: checkout)
        }
        return output(query)
      })
    XCTAssertNil(
      try changed.checkout(
        at: checkout.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertTrue(try OwnedDirectory.open(path: workspace.path).matchesCurrentPath)
  }

  func testHistoricalCheckoutRejectsReplacedAdministrationDirectoryWithIdenticalOpenedHead() throws {
    let base = try makeTemporaryDirectory(prefix: "AdminIdentity")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    let checkout = workspace.appendingPathComponent("repo")
    let replacement = base.appendingPathComponent("replacement-admin")
    try initializeRepository(at: checkout)
    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: checkout.appendingPathComponent(".git/HEAD"), to: replacement.appendingPathComponent("HEAD"))
    let counter = ScanQueryCounter()
    let output: @Sendable (_ query: GitCheckoutQuery) -> SubprocessOutput = { query in
      let value: String
      if query.arguments == ["rev-parse", "--absolute-git-dir"] {
        value = checkout.appendingPathComponent(".git").path
      } else if query.arguments.first == "rev-parse" {
        value = checkout.path
      } else {
        value = "refs/heads/main"
      }
      return SubprocessOutput(status: 0, standardOutput: Data("\(value)\n".utf8), standardError: Data())
    }
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime, capture: output).activityCheckout(
        at: checkout.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let changed = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        if counter.next() == 4 {
          try? FileManager.default.moveItem(at: checkout.appendingPathComponent(".git"), to: base.appendingPathComponent("old-admin"))
          try? FileManager.default.moveItem(at: replacement, to: checkout.appendingPathComponent(".git"))
        }
        return output(query)
      })
    XCTAssertNil(
      try changed.activityCheckout(
        at: checkout.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertTrue(try OwnedDirectory.open(path: checkout.path).matchesCurrentPath)
  }

  func testHistoricalCheckoutRejectsLateAdministrationReplacementAfterSuccessfulRequeryWithIdenticalHeadSamples() throws {
    for retainMarker in [false, true] {
      let base = try makeTemporaryDirectory(prefix: "LateAdminIdentity")
      defer { try? FileManager.default.removeItem(at: base) }
      let workspace = base.appendingPathComponent("workspace")
      let checkout = workspace.appendingPathComponent("repo")
      let administration = checkout.appendingPathComponent(".git")
      let replacement = base.appendingPathComponent("replacement-admin")
      try initializeRepository(at: checkout)
      try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
      let originalMarker = try XCTUnwrap(OwnedDirectory.open(path: checkout.path).information(named: ".git"))
      let oldAdministration = try OwnedDirectory.open(path: administration.path)
      let originalBytes = try Data(contentsOf: administration.appendingPathComponent("HEAD"))
      let originalHead = try XCTUnwrap(OwnedDirectory.open(path: administration.path).information(named: "HEAD"))
      let output: @Sendable (_ query: GitCheckoutQuery) -> SubprocessOutput = { query in
        let value =
          query.arguments == ["rev-parse", "--absolute-git-dir"]
          ? administration.path : query.arguments == ["rev-parse", "--show-toplevel"] ? checkout.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(value)\n".utf8), standardError: Data())
      }
      var control = GitCheckoutDiscovery(runtime: fixtureRuntime, capture: output)
      control.headInformation = { _ in originalHead }
      if retainMarker { control.markerInformation = { _ in originalMarker } }
      XCTAssertNotNil(
        try control.activityCheckout(
          at: checkout.path, inside: workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      let headSamples = ScanQueryCounter()
      let adminQueries = ScanQueryCounter()
      var changed = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        capture: { query in
          if query.arguments == ["rev-parse", "--absolute-git-dir"] { _ = adminQueries.next() }
          return output(query)
        })
      if retainMarker { changed.markerInformation = { _ in originalMarker } }
      changed.headInformation = { directory in
        XCTAssertEqual(directory.url.path, administration.path)
        if headSamples.next() == 2 {
          XCTAssertEqual(adminQueries.next(), 3, "Both admin queries succeeded before replacement")
          try FileManager.default.moveItem(at: administration, to: base.appendingPathComponent("old-admin"))
          try FileManager.default.moveItem(at: replacement, to: administration)
        }
        return originalHead
      }
      XCTAssertNil(
        try changed.activityCheckout(
          at: checkout.path, inside: workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      XCTAssertEqual(headSamples.next(), 3)
      XCTAssertFalse(oldAdministration.matchesCurrentPath)
      let openedHead = try oldAdministration.openRegularFile(named: "HEAD")
      defer { try? openedHead.close() }
      XCTAssertEqual(try openedHead.readToEnd(), originalBytes)
      XCTAssertTrue(try OwnedDirectory.open(path: checkout.path).matchesCurrentPath)
      XCTAssertTrue(try OwnedDirectory.open(path: workspace.path).matchesCurrentPath)
    }
  }

  func testWorkingTreeRejectsLinkedCheckoutReplacementDuringStatus() throws {
    let base = try makeTemporaryDirectory(prefix: "LinkedIdentity")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    let repository = workspace.appendingPathComponent("repo")
    let linked = workspace.appendingPathComponent("z-linked")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", "feature", linked.path], at: repository)
    try Data("dirty\n".utf8).write(to: linked.appendingPathComponent("dirty.txt"))
    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
    let control = folderDiscovery(runtime: fixtureRuntime).scan(in: [root])
    XCTAssertTrue(control.items.contains { $0.branch == "feature" && $0.isDirty })
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let result = try capture(query)
      if query.directory.url.path == linked.path && query.arguments.first == "status" {
        try FileManager.default.moveItem(at: linked, to: base.appendingPathComponent("old-linked"))
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
      }
      return result
    }
    let scan = discovery.scan(in: [root])
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Working tree changed during scan") }, "\(scan.diagnostics)")
    XCTAssertFalse(scan.items.contains { $0.branch == "feature" && $0.isDirty })
    XCTAssertNil(try XCTUnwrap(scan.items.first { $0.branch == "feature" }).workingTreeActivityAt)
  }

  func testHarnessFinalRootGuardRejectsReplacementAfterVerifiedTranscript() throws {
    let fixture = try harnessFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    XCTAssertEqual(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["owner"])
    var discovery = fixture.discovery
    discovery.directoryOpened = { opened in
      guard opened.path == fixture.claude.path else { return }
      try? FileManager.default.moveItem(at: fixture.root, to: fixture.base.appendingPathComponent("old-workspace"))
      try? FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains("Workspace changed during harness scan"), "\(scan.diagnostics)")
  }

  func testHarnessNestedChildGuardRejectsReplacementAfterValidTranscript() throws {
    let fixture = try harnessFixture(nested: true)
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    XCTAssertEqual(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["owner"])
    let child = fixture.codex.appendingPathComponent("year")
    try Data("marker".utf8).write(to: child.appendingPathComponent("z-marker"))
    var discovery = fixture.discovery
    discovery.entryWillInspect = { entry in
      guard entry.path == child.appendingPathComponent("z-marker").path else { return }
      try? FileManager.default.moveItem(at: child, to: fixture.base.appendingPathComponent("old-year"))
      try? FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Harness session directory changed during scan") }, "\(scan.diagnostics)")
  }

  func testRemovedEnumeratedEntryReportsOmissionAndKeepsValidSibling() throws {
    let base = try makeTemporaryDirectory(prefix: "RemovedEntry")
    defer { try? FileManager.default.removeItem(at: base) }
    let missing = base.appendingPathComponent("a-missing")
    let valid = base.appendingPathComponent("z-valid")
    try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
    try initializeRepository(at: valid)
    try runGit(["checkout", "-b", "feature/valid"], at: valid)
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    discovery.entryWillInspect = { entry in if entry.path == missing.path { try? FileManager.default.removeItem(at: missing) } }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Entry changed during workspace scan: \(missing.path)") })
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/valid" })
  }

  func testChildDirectoryPreservesNonENOENTPosixError() throws {
    let base = try makeTemporaryDirectory(prefix: "InformationError")
    defer { try? FileManager.default.removeItem(at: base) }
    try Data("file".utf8).write(to: base.appendingPathComponent("regular"))
    let owned = try OwnedDirectory.open(path: base.path)
    XCTAssertThrowsError(try owned.child(named: "regular")) { error in
      let error = error as NSError
      XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(error.code, Int(ENOTDIR))
      XCTAssertTrue(error.localizedDescription.contains("Open child directory regular"))
      let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
      XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(cause?.code, Int(ENOTDIR))
    }
  }

  func testOwnedChildRejectsEveryMalformedComponentAndTraversesValidChild() throws {
    let base = try makeTemporaryDirectory(prefix: "OwnedComponents")
    defer { try? FileManager.default.removeItem(at: base) }
    let folder = base.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let owned = try OwnedDirectory.open(path: base.path)
    for name in ["", ".", "..", "/absolute", "folder/file", "nul\u{0}suffix"] {
      XCTAssertThrowsError(try owned.child(named: name), "Accepted \(name.debugDescription)") { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong component error: \(error)") }
        XCTAssertEqual(message, "Expected one child path component in \(base.path)")
      }
    }
    XCTAssertEqual(try owned.child(named: "folder").url.path, folder.path)
    try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: folder)
    XCTAssertThrowsError(try owned.child(named: "link")) {
      assertNativePOSIXRefusal($0, code: ENOTDIR, operation: "Open child directory link in \(base.path)")
    }
  }

  func testOwnedInformationRejectsEveryMalformedComponentAndReadsValidChild() throws {
    let base = try makeTemporaryDirectory(prefix: "OwnedInformationComponents")
    defer { try? FileManager.default.removeItem(at: base) }
    let file = base.appendingPathComponent("file")
    try Data("content".utf8).write(to: file)
    let owned = try OwnedDirectory.open(path: base.path)
    for name in ["", ".", "..", "/absolute", "file/child", "nul\u{0}suffix"] {
      XCTAssertThrowsError(try owned.information(named: name), "Accepted \(name.debugDescription)") { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong component error: \(error)") }
        XCTAssertEqual(message, "Expected one child path component in \(base.path)")
      }
    }
    XCTAssertEqual(try XCTUnwrap(owned.information(named: "file")).st_mode & S_IFMT, S_IFREG)
    XCTAssertNil(try owned.information(named: "missing"))
  }

  func testOwnedRegularFileRejectsEveryMalformedComponentAndReadsValidChild() throws {
    let base = try makeTemporaryDirectory(prefix: "OwnedFileComponents")
    defer { try? FileManager.default.removeItem(at: base) }
    let file = base.appendingPathComponent("file")
    try Data("content".utf8).write(to: file)
    let owned = try OwnedDirectory.open(path: base.path)
    for name in ["", ".", "..", "/absolute", "file/child", "nul\u{0}suffix"] {
      XCTAssertThrowsError(try owned.openRegularFile(named: name), "Accepted \(name.debugDescription)") { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong component error: \(error)") }
        XCTAssertEqual(message, "Expected one child path component in \(base.path)")
      }
    }
    let handle = try owned.openRegularFile(named: "file")
    XCTAssertEqual(try handle.readToEnd(), Data("content".utf8))
    try handle.close()
    try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: file)
    XCTAssertThrowsError(try owned.openRegularFile(named: "link")) {
      assertNativePOSIXRefusal($0, code: ELOOP, operation: "Open regular file link in \(base.path)")
    }
  }

  func testOwnedMetadataAndOpenFailuresPreservePosixContext() throws {
    let base = try makeTemporaryDirectory(prefix: "OwnedOperationContext")
    defer { try? FileManager.default.removeItem(at: base) }
    let owned = try OwnedDirectory.open(path: base.path)
    XCTAssertThrowsError(try owned.openRegularFile(named: "missing")) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(wrapped.code, Int(ENOENT))
      XCTAssertTrue(wrapped.localizedDescription.contains("Open regular file missing in \(base.path)"))
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(ENOENT))
    }
    let overlongComponent = String(repeating: "x", count: Int(NAME_MAX) + 1)
    XCTAssertThrowsError(try owned.information(named: overlongComponent)) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(wrapped.code, Int(ENAMETOOLONG))
      XCTAssertTrue(wrapped.localizedDescription.contains("Inspect child \(overlongComponent) in \(base.path)"))
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(ENAMETOOLONG))
    }
  }

  func testHarnessWorkspaceOpenFailureAfterStableCheckHasDiagnostic() throws {
    let fixture = try harnessFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    XCTAssertEqual(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.map(\.sessionID), ["owner"])
    var discovery = fixture.discovery
    discovery.workspaceWillOpen = { root in
      try? FileManager.default.moveItem(at: root, to: fixture.base.appendingPathComponent("old-workspace"))
    }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Could not open workspace for harness scan") }, "\(scan.diagnostics)")
  }

  func testGitWorkspaceOpenFailureAfterStableCheckHasExactDiagnostic() throws {
    let base = try makeTemporaryDirectory(prefix: "GitRootOpenFailure")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    try initializeRepository(at: workspace.appendingPathComponent("repo"))
    let root = WorkspaceRoot(id: "root", path: workspace.path, name: "root", addedAt: fixtureRuntime.now())
    XCTAssertTrue(root.hasStablePath)
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    discovery.workspaceWillOpen = { selected in
      try? FileManager.default.moveItem(at: selected, to: base.appendingPathComponent("moved-workspace"))
    }
    let scan = discovery.scan(in: [root])
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertThrowsError(try OwnedDirectory.open(path: workspace.path)) { error in
      XCTAssertEqual(scan.diagnostics, ["Could not open workspace \(workspace.path): \(error.localizedDescription)"])
    }
  }

  func testMissingBranchAndDetachedWorktreesRemainUnresolved() throws {
    let base = try makeTemporaryDirectory(prefix: "MissingWorktrees")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let missingDefault = base.appendingPathComponent("missing-default")
    let missingDetached = base.appendingPathComponent("missing-detached")
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.arguments == ["worktree", "list", "--porcelain"] {
        let output =
          "worktree \(missingDefault.path)\nHEAD \(String(repeating: "a", count: 40))\nbranch refs/heads/main\n\nworktree \(missingDetached.path)\nHEAD \(String(repeating: "1", count: 40))\ndetached\n\n"
        return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
      }
      return try capture(query)
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertEqual(
      Set(scan.diagnostics),
      Set([
        "Could not inspect working tree \(missingDefault.path): its reported path could not be resolved inside a selected workspace.",
        "Could not inspect working tree \(missingDetached.path): its reported path could not be resolved inside a selected workspace.",
      ]))
    XCTAssertTrue(scan.items.contains { $0.branch == "main" && !$0.isDirty })
    XCTAssertTrue(scan.items.contains { $0.branch == "detached@11111111" })
  }

  func testAttachedAndDetachedWorktreeOpenFailuresAfterAuthorizationHaveExactDiagnostics() throws {
    let base = try makeTemporaryDirectory(prefix: "ReportedWorktreeOpenFailure")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("repo")
    let attached = base.appendingPathComponent("attached")
    let detached = base.appendingPathComponent("detached")
    try initializeRepository(at: repository)
    for path in [attached, detached] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.arguments == ["worktree", "list", "--porcelain"] {
        let output =
          "worktree \(attached.path)\nHEAD \(String(repeating: "a", count: 40))\nbranch refs/heads/main\n\nworktree \(detached.path)\nHEAD \(String(repeating: "1", count: 40))\ndetached\n\n"
        return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
      }
      return try capture(query)
    }
    discovery.workingTreeWillOpen = { path in try? FileManager.default.removeItem(at: path) }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    var expected: [String] = []
    let selectedRoot = try OwnedDirectory.open(path: base.path)
    for path in [attached, detached] {
      XCTAssertThrowsError(try selectedRoot.child(named: path.lastPathComponent)) { error in
        expected.append("Could not inspect working tree \(path.path): \(error.localizedDescription)")
      }
    }
    XCTAssertEqual(Set(scan.diagnostics), Set(expected))
    XCTAssertTrue(scan.items.contains { $0.branch == "main" })
    XCTAssertTrue(scan.items.contains { $0.branch == "detached@11111111" })
  }

  func testInvalidWorktreeStatesKeepBranchMetadataWithExactOmission() throws {
    let base = try makeTemporaryDirectory(prefix: "InvalidWorktreeStates")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/merged"], at: repository)
    let head = String(repeating: "a", count: 40)
    let valid = "worktree \(repository.path)\nHEAD \(head)\nbranch refs/heads/main\n\n"
    let malformed = [
      "", "worktree relative\nHEAD \(head)\nbranch refs/heads/main\n\n", "worktree \(repository.path)\nbranch refs/heads/main\n\n",
      "worktree \(repository.path)\nHEAD abc\nbranch refs/heads/main\n\n",
      "worktree \(repository.path)\nHEAD \(String(repeating: "z", count: 40))\nbranch refs/heads/main\n\n",
      "worktree \(repository.path)\nHEAD \(head)\n\n", "worktree \(repository.path)\nHEAD \(head)\nbranch refs/heads/main\ndetached\n\n",
      "worktree \(repository.path)\nHEAD \(head)\nbranch refs/heads/main\nbare\n\n", "worktree \(repository.path)\nbare\ndetached\n\n",
      "worktree \(repository.path)\nHEAD \(head)\nbare\n\n", "worktree \(repository.path)\nbranch refs/heads/main\nbare\n\n",
      valid + "unexpected field\n\n",
    ]
    let expectedDiagnostic = "Git returned an empty or malformed worktree inventory in \(repository.path)."
    for output in malformed {
      var discovery = folderDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        if query.arguments == ["worktree", "list", "--porcelain"] {
          return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
        }
        return try capture(query)
      }
      let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
      XCTAssertEqual(scan.diagnostics, [expectedDiagnostic], "\(output): \(scan.diagnostics)")
      XCTAssertEqual(Set(scan.items.map(\.branch)), Set(["main", "feature/merged"]), output)
      XCTAssertTrue(scan.items.allSatisfy { !$0.isDirty && $0.workingTreeActivityAt == nil }, output)
    }
  }

  func testValidAttachedDetachedBareAndOptionalWorktreeStates() throws {
    let base = try makeTemporaryDirectory(prefix: "ValidWorktreeStates")
    defer { try? FileManager.default.removeItem(at: base) }
    let repository = base.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("dirty.txt"))
    let outside = base.deletingLastPathComponent().appendingPathComponent("external-worktree-metadata")
    let headOutput = try folderDiscovery(runtime: fixtureRuntime).capture(
      GitDiscoveryQuery(directory: try OwnedDirectory.open(path: repository.path), arguments: ["rev-parse", "HEAD"]))
    XCTAssertEqual(headOutput.status, 0)
    let head = try XCTUnwrap(String(data: headOutput.standardOutput, encoding: .utf8)).trimmingCharacters(in: .newlines)
    let detachedHead = String(repeating: "b", count: 64)
    let output = """
      worktree \(repository.path)
      HEAD \(head)
      branch refs/heads/main
      locked maintenance

      worktree \(outside.path)
      HEAD \(detachedHead)
      detached
      prunable missing gitdir

      worktree \(outside.path)/bare
      bare

      """
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.arguments == ["worktree", "list", "--porcelain"] {
        return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
      }
      return try capture(query)
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: base.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
    XCTAssertTrue(scan.items.contains { $0.branch == "main" && $0.isDirty })
    XCTAssertTrue(scan.items.contains { $0.branch == "detached@bbbbbbbb" && $0.isOutsideWorkspace })
    XCTAssertEqual(scan.items.count, 2)
  }

  func testInventoryToOpenBranchSubstitutionRetainsBranchMetadataAndValidSibling() throws {
    let base = try makeTemporaryDirectory(prefix: "InventoryBranchSubstitution")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    let repository = workspace.appendingPathComponent("repo")
    let reported = workspace.appendingPathComponent("reported")
    let replacement = workspace.appendingPathComponent("replacement")
    let moved = base.appendingPathComponent("moved")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/reported", "main"], at: repository)
    try runGit(["branch", "feature/replacement", "main"], at: repository)
    try runGit(["worktree", "add", reported.path, "feature/reported"], at: repository)
    try runGit(["worktree", "add", replacement.path, "feature/replacement"], at: repository)
    try Data("main dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try Data("reported dirty\n".utf8).write(to: reported.appendingPathComponent("README.md"))
    try Data("replacement dirty\n".utf8).write(to: replacement.appendingPathComponent("README.md"))
    let root = WorkspaceRoot(id: "root", path: workspace.path, name: "root", addedAt: fixtureRuntime.now())
    let control = folderDiscovery(runtime: fixtureRuntime).scan(in: [root])
    XCTAssertTrue(control.items.contains { $0.branch == "feature/reported" && $0.isDirty })
    XCTAssertTrue(control.items.contains { $0.branch == "main" && $0.isDirty })
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if query.directory.url.path == repository.path && query.arguments == ["worktree", "list", "--porcelain"] {
        try FileManager.default.moveItem(at: reported, to: moved)
        try FileManager.default.moveItem(at: replacement, to: reported)
      }
      return output
    }
    let scan = discovery.scan(in: [root])
    let metadata = try XCTUnwrap(scan.items.first { $0.branch == "feature/reported" })
    XCTAssertNil(metadata.worktreePath)
    XCTAssertFalse(metadata.isDirty)
    XCTAssertNil(metadata.workingTreeActivityAt)
    XCTAssertTrue(scan.items.contains { $0.branch == "main" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Worktree no longer matches its repository inventory") }, "\(scan.diagnostics)")
  }

  func testEscapingSymlinkWithMissingDescendantRetainsUnresolvedDefault() throws {
    let base = try makeTemporaryDirectory(prefix: "UnresolvedExternalPrefix")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = base.appendingPathComponent("workspace")
    let repository = workspace.appendingPathComponent("repo")
    let external = base.appendingPathComponent("external")
    try initializeRepository(at: repository)
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    let link = workspace.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
    let reported = link.appendingPathComponent("missing/checkout")
    XCTAssertFalse(pathIsInsideWorkspace(reported.path, workspaces: [workspace.path]))
    let output = "worktree \(reported.path)\nHEAD \(String(repeating: "a", count: 40))\nbranch refs/heads/main\n\n"
    var discovery = folderDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.arguments == ["worktree", "list", "--porcelain"] {
        return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
      }
      return try capture(query)
    }
    let scan = discovery.scan(in: [WorkspaceRoot(id: "root", path: workspace.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertEqual(
      scan.diagnostics,
      ["Could not inspect working tree \(reported.path): its reported path could not be resolved inside a selected workspace."])
    let main = try XCTUnwrap(scan.items.first { $0.branch == "main" })
    XCTAssertEqual(main.worktreePath, reported.path)
    XCTAssertTrue(main.isOutsideWorkspace)
    XCTAssertFalse(main.isDirty)
    XCTAssertNil(main.workingTreeActivityAt)
  }

  private struct HarnessFixture {
    let base: URL
    let root: URL
    let codex: URL
    let claude: URL
    let workspace: WorkspaceRoot
    let discovery: HarnessActivityDiscovery
  }

  private func harnessFixture(nested: Bool = false) throws -> HarnessFixture {
    let base = try makeTemporaryDirectory(prefix: "HarnessIdentity")
    let root = base.appendingPathComponent("workspace")
    let repository = root.appendingPathComponent("repo")
    let codex = base.appendingPathComponent("codex")
    let claude = base.appendingPathComponent("claude")
    try initializeRepository(at: repository)
    try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
    let sessions = nested ? codex.appendingPathComponent("year") : codex
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"owner\",\"cwd\":\"\(repository.path)\"}}\n".utf8).write(
      to: sessions.appendingPathComponent("a-owner.jsonl"))
    return HarnessFixture(
      base: base, root: root, codex: codex, claude: claude,
      workspace: WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: fixtureRuntime.now()),
      discovery: HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude))
  }
}
