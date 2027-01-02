import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

// The lock serializes query numbering shared by injected Git callbacks.
private final class GitQueryCount: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func next() -> Int {
    lock.withLock {
      count += 1;
      return count
    }
  }
}

private struct PublicationDiagnosticDiscovery: WorkDiscovering {
  let result: DiscoveryScan<DiscoveredWork>
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { result }
}

private struct PublicationDiagnosticHarness: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

final class GitDiscoveryCoverageTests: XCTestCase {
  @MainActor func testDetachedUnreadableDirtyParentIsOmittedAsIncompleteInventory() async throws {
    try await assertDetachedDirtyPublication(changedAncestry: false)
  }

  @MainActor func testDetachedChangedDirtyAncestryIsOmittedAsIncompleteInventory() async throws {
    try await assertDetachedDirtyPublication(changedAncestry: true)
  }

  @MainActor private func assertDetachedDirtyPublication(changedAncestry: Bool) async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.resolvingSymlinksInPath().appendingPathComponent("a-repo")
    let sibling = directory.resolvingSymlinksInPath().appendingPathComponent("z-sibling")
    try initializeRepository(at: repository)
    try runGit(["checkout", "--detach"], at: repository)
    try initializeRepository(at: sibling)
    let parent = repository.appendingPathComponent("sources")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    try Data("dirty".utf8).write(to: parent.appendingPathComponent("file.swift"))
    try runGit(["add", "sources/file.swift"], at: repository)
    let workspace = try store.addWorkspace(path: directory.path)
    let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertTrue(control.items.contains { $0.isDetachedCheckout && $0.isDirty && $0.workingTreeActivityAt != nil })
    XCTAssertTrue(control.issues.isEmpty)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    if changedAncestry {
      let capture = discovery.capture
      discovery.capture = { query in
        if query.directory.url.path == sibling.path && query.arguments == ["rev-parse", "--is-inside-work-tree"] {
          try FileManager.default.moveItem(at: parent, to: repository.appendingPathComponent("moved-sources"))
        }
        return try capture(query)
      }
    } else {
      discovery.dirtyDirectoryOpening = DirectoryChildOpeningOperations(open: { _, _, _ in
        errno = EACCES
        return -1
      })
    }
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertFalse(scan.items.contains { $0.isDetachedCheckout }, "Unproven detached metadata must remain omitted")
    let prefix =
      changedAncestry ? "Dirty path ancestry changed before scan publication:" : "Dirty path proof unavailable before scan publication:"
    let issue = try XCTUnwrap(scan.issues.first { $0.message == "\(prefix) \(repository.path)" })
    XCTAssertEqual(issue.kind, .inventory)
    XCTAssertEqual(issue.scope, .repository(canonicalPath(repository)))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: PublicationDiagnosticDiscovery(result: scan),
      harnessActivityDiscovery: PublicationDiagnosticHarness())
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .incomplete(scan.diagnostics))
    XCTAssertEqual(model.sidebarScanStatus.title, "Scan incomplete")
  }

  func testDirtyInspectionRestoresInventoryKindAndRepositoryScopeBeforeLaterFailure() throws {
    let directory = try makeTemporaryDirectory(prefix: "DiagnosticCategoryRestoration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.resolvingSymlinksInPath().appendingPathComponent("a-repo")
    let second = directory.resolvingSymlinksInPath().appendingPathComponent("z-repo")
    try initializeRepository(at: first)
    try initializeRepository(at: second)
    let inspected = DispatchSemaphore(value: 0)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.enumerateDirectory = { try $0.entries().sorted() }
    discovery.dirtyRecordWillInspect = { _ in inspected.signal() }
    let capture = discovery.capture
    discovery.capture = { query in
      if query.directory.url.path == first.path && query.arguments.first == "status" {
        return SubprocessOutput(status: 0, standardOutput: Data(" M missing.txt\0".utf8), standardError: Data())
      }
      if query.directory.url.path == second.path && query.arguments.first == "worktree" {
        XCTAssertEqual(inspected.wait(timeout: .now()), .success, "Dirty inspection must precede the inventory failure")
        return SubprocessOutput(status: 19, standardOutput: Data(), standardError: Data())
      }
      return try capture(query)
    }
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    let scan = discovery.scanFolders(in: [workspace])
    let activity = try XCTUnwrap(scan.issues.first { $0.message.contains("Could not read modification dates") })
    XCTAssertEqual(activity.kind, .activity)
    XCTAssertEqual(activity.scope, .repository(canonicalPath(first)))
    let inventory = try XCTUnwrap(scan.issues.first { $0.message.contains("Git worktree failed") })
    XCTAssertEqual(inventory.kind, .inventory)
    XCTAssertEqual(inventory.scope, .repository(canonicalPath(second)))
  }

  func testRealDirtyFileDateSurvivesFutureCandidateThroughReconciliation() throws {
    let (store, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try runGit(["init", "-b", "feature/work"], at: repository)
    try runGit(["config", "user.name", "Logbook Tests"], at: repository)
    try runGit(["config", "user.email", "tests@logbook.local"], at: repository)
    try Data("initial\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try runGit(["add", "README.md"], at: repository)
    let commit = try captureFixtureGit(
      ["commit", "-m", "Initial commit"], directory: OwnedDirectory.open(path: repository.path),
      options: FixtureGitOptions(commitDate: "2000-01-01T00:00:00Z", timeout: 20))
    XCTAssertEqual(commit.status, 0, String(decoding: commit.standardError, as: UTF8.self))
    let root = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/work")
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let recent = evaluatedAt.addingTimeInterval(-60)
    let future = evaluatedAt.addingTimeInterval(60)
    for (name, date) in [("valid.txt", recent), ("future.txt", future)] {
      let file = repository.appendingPathComponent(name)
      try Data("dirty\n".utf8).write(to: file)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }
    let rawCommit = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root]).items.first?.lastCommitAt)
    XCTAssertEqual(rawCommit, Date(timeIntervalSince1970: 946_684_800), "Raw Git timestamp must use the fixture's explicit commit date")
    XCTAssertLessThan(rawCommit, evaluatedAt.addingTimeInterval(-WorkItem.staleInterval))
    XCTAssertEqual(claim.activityState(at: evaluatedAt), .stale)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { evaluatedAt }
    let scan = discovery.scanFolders(in: [root])
    let item = try XCTUnwrap(scan.items.first)
    XCTAssertEqual(item.lastCommitAt, rawCommit, "Raw displayed commit date must survive scan evaluation")
    XCTAssertEqual(item.workingTreeActivityAt, recent, "Valid dirty date survives a future candidate before max")
    let merged = try XCTUnwrap(
      ActivityReconciler().merge(items: [claim], discoveries: scan.items, harnessActivity: [], workspaces: [root], evaluatedAt: evaluatedAt)
        .first)
    XCTAssertEqual(merged.observedActivityAt, recent, "Scanner must retain the valid dirty candidate for reconciliation")
    XCTAssertEqual(merged.activityState(at: evaluatedAt), .drifted)
    XCTAssertEqual(merged.heartbeatAt, claim.heartbeatAt)
    discovery.now = { Date(timeIntervalSince1970: 50) }
    XCTAssertEqual(discovery.scanFolders(in: [root]).items.first?.lastCommitAt, rawCommit, "Even future commit dates remain displayed raw")
  }

  func testLaterSiblingRetargetsSameDirectoryBranchHeadOrCommonDirectoryBeforeFinalPublication() throws {
    for change in ["branch", "head", "common-directory"] {
      let directory = try makeTemporaryDirectory(prefix: "LateWorktreeRetarget")
      defer { try? FileManager.default.removeItem(at: directory) }
      let repository = directory.appendingPathComponent("a-repo")
      let worktree = directory.appendingPathComponent("b-worktree")
      let sibling = directory.appendingPathComponent("z-sibling")
      let replacementAdministration = directory.appendingPathComponent(".replacement-administration")
      try initializeRepository(at: repository)
      try runGit(["branch", "feature/target", "main"], at: repository)
      try runGit(["branch", "feature/other", "main"], at: repository)
      try runGit(["worktree", "add", worktree.path, "feature/target"], at: repository)
      try FileManager.default.copyItem(at: repository.appendingPathComponent(".git"), to: replacementAdministration)
      try Data("ref: refs/heads/feature/target\n".utf8).write(to: replacementAdministration.appendingPathComponent("HEAD"))
      try Data("dirty\n".utf8).write(to: worktree.appendingPathComponent("README.md"))
      try initializeRepository(at: sibling)
      try createCommittedFeature(in: sibling, name: "feature/sibling")
      try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
      let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
      let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
      let original = try XCTUnwrap(control.items.first { $0.branch == "feature/target" })
      XCTAssertTrue(original.isDirty)
      XCTAssertNotNil(original.workingTreeActivityAt)
      let ownedWorktree = try OwnedDirectory.open(path: worktree.path)
      let ownedAdministration = try OwnedDirectory.open(path: repository.appendingPathComponent(".git").path)
      let queries = GitQueryCount()
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if query.directory.url.path == sibling.path && query.arguments == ["rev-parse", "HEAD"] && queries.next() == 2 {
          switch change {
          case "branch": try runGit(["symbolic-ref", "HEAD", "refs/heads/feature/other"], at: worktree)
          case "head": try runGit(["commit", "--allow-empty", "-m", "Retarget HEAD"], at: worktree)
          default: try Data("gitdir: \(replacementAdministration.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
          }
        }
        return output
      }
      let scan = discovery.scanFolders(in: [workspace])
      let target = try XCTUnwrap(scan.items.first { $0.branch == "feature/target" && $0.repositoryPath == canonicalPath(repository) })
      XCTAssertNil(target.worktreePath, "late \(change) path withheld")
      XCTAssertFalse(target.isDirty, "late \(change) dirty withheld")
      XCTAssertNil(target.workingTreeActivityAt, "late \(change) activity withheld")
      XCTAssertEqual(target.lastCommitAt, original.lastCommitAt)
      XCTAssertEqual(target.lastCommitSubject, original.lastCommitSubject)
      XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.isDirty && $0.workingTreeActivityAt != nil })
      XCTAssertTrue(scan.diagnostics.contains { $0.contains("Working tree changed before scan publication: \(worktree.path)") }, change)
      XCTAssertTrue(ownedWorktree.matchesCurrentPath)
      XCTAssertTrue(ownedAdministration.matchesCurrentPath)
    }
  }

  func testEachMalformedInventoryGuardKeepsExactDiagnosticAndSafeBranchMetadata() throws {
    let folder = try makeTemporaryDirectory(prefix: "MalformedInventoryGuards")
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appendingPathComponent("repository")
    try initializeRepository(at: directory)
    let head = String(repeating: "a", count: 40)
    let path = "worktree \(directory.path)"
    let attached = "\(path)\nHEAD \(head)\nbranch refs/heads/main"
    let cases = [
      ("duplicate worktree", "\(attached)\n\(path)"), ("duplicate HEAD", "\(attached)\nHEAD \(head)"),
      ("duplicate branch", "\(attached)\nbranch refs/heads/main"), ("duplicate detached", "\(path)\nHEAD \(head)\ndetached\ndetached"),
      ("duplicate bare", "\(path)\nbare\nbare"), ("HEAD before worktree", "HEAD \(head)\n\(path)\nbranch refs/heads/main"),
      ("branch before worktree", "branch refs/heads/main\n\(path)\nHEAD \(head)"),
      ("detached before worktree", "detached\n\(path)\nHEAD \(head)"), ("bare before worktree", "bare\n\(path)"),
      ("locked before worktree", "locked\n\(attached)"), ("prunable before worktree", "prunable\n\(attached)"),
      ("empty branch", "\(path)\nHEAD \(head)\nbranch refs/heads/"),
    ]
    let evaluatedAt = Date(timeIntervalSince1970: 200)
    let workspace = WorkspaceRoot(id: "root", path: folder.path, name: "root", addedAt: evaluatedAt)
    for (name, inventory) in cases {
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.now = { evaluatedAt }
      let nativeCapture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "worktree" {
          return SubprocessOutput(status: 0, standardOutput: Data((inventory + "\n\n").utf8), standardError: Data())
        }
        if query.arguments.first == "for-each-ref" {
          return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/main\t\t\t100\tSafe subject\n".utf8), standardError: Data())
        }
        return try nativeCapture(query)
      }
      let scan = discovery.scanFolders(in: [workspace])
      XCTAssertEqual(scan.diagnostics, ["Git returned an empty or malformed worktree inventory in \(directory.path)."], name)
      XCTAssertEqual(scan.items.count, 1, name)
      let item = try XCTUnwrap(scan.items.first, name)
      XCTAssertEqual(item.repositoryPath, canonicalPath(directory), name)
      XCTAssertEqual(item.branch, "main", name)
      XCTAssertEqual(item.lastCommitSubject, "Safe subject", name)
      XCTAssertEqual(item.lastCommitAt, Date(timeIntervalSince1970: 100), name)
      XCTAssertNil(item.worktreePath, name)
      XCTAssertNil(item.workingTreeActivityAt, name)
      XCTAssertFalse(item.isDirty, name)
      let status = try XCTUnwrap(scan.repositories.first, name)
      XCTAssertEqual(status.condition, .unreadable, name)
      XCTAssertEqual(status.checkouts, [], name)
    }
  }

  func testInventoryHeadChangeWithSameBranchWithholdsCheckoutEvidence() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitInventoryHeadChange")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("a-repo")
    let sibling = directory.appendingPathComponent("z-sibling")
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/target")
    try initializeRepository(at: sibling)
    try createCommittedFeature(in: sibling, name: "feature/sibling")
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertTrue(control.items.contains { $0.branch == "feature/target" && $0.isDirty })
    XCTAssertTrue(control.items.contains { $0.branch == "feature/sibling" && $0.isDirty })
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if query.directory.url.path == repository.path && query.arguments.prefix(2) == ["worktree", "list"] {
        try runGit(["commit", "--allow-empty", "-m", "Later head"], at: repository)
      }
      return output
    }
    let scan = discovery.scanFolders(in: [workspace])
    let target = try XCTUnwrap(scan.items.first { $0.branch == "feature/target" })
    XCTAssertNil(target.worktreePath)
    XCTAssertFalse(target.isDirty)
    XCTAssertNil(target.workingTreeActivityAt)
    XCTAssertNotNil(target.lastCommitAt)
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Worktree no longer matches its repository inventory: \(repository.path)") })
  }

  func testMatchingHeadAndBranchFromAnotherCommonGitDirectoryWithholdsCheckoutEvidence() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitWrongCommonDirectory")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("a-repo")
    let alternate = directory.appendingPathComponent("deep/alternate")
    let sibling = directory.appendingPathComponent("z-sibling")
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/target")
    try FileManager.default.createDirectory(at: alternate.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: repository, to: alternate)
    try initializeRepository(at: sibling)
    try createCommittedFeature(in: sibling, name: "feature/sibling")
    try Data("dirty\n".utf8).write(to: alternate.appendingPathComponent("README.md"))
    try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    var discovery = GitDiscovery(runtime: fixtureRuntime, maximumDepth: 1)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      guard query.directory.url.path == repository.path && query.arguments.prefix(2) == ["worktree", "list"] else { return output }
      let inventory = String(decoding: output.standardOutput, as: UTF8.self)
      XCTAssertTrue(inventory.contains("worktree \(canonicalPath(repository))\n"))
      return SubprocessOutput(
        status: output.status,
        standardOutput: Data(
          inventory.replacingOccurrences(of: "worktree \(canonicalPath(repository))\n", with: "worktree \(canonicalPath(alternate))\n").utf8
        ), standardError: output.standardError)
    }
    let scan = discovery.scanFolders(in: [workspace])
    let target = try XCTUnwrap(scan.items.first { $0.branch == "feature/target" })
    XCTAssertNil(target.worktreePath)
    XCTAssertFalse(target.isDirty)
    XCTAssertNil(target.workingTreeActivityAt)
    XCTAssertNotNil(target.lastCommitAt)
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Worktree no longer matches its repository inventory: \(alternate.path)") })
  }

  func testLaterSiblingReplacesPreviouslyVerifiedWorktreeBeforePublication() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitLateWorktreeReplacement")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("a-repo")
    let worktree = directory.appendingPathComponent("b-worktree")
    let moved = directory.appendingPathComponent("moved-worktree")
    let sibling = directory.appendingPathComponent("z-sibling")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/target", "main"], at: repository)
    try runGit(["worktree", "add", worktree.path, "feature/target"], at: repository)
    try Data("dirty\n".utf8).write(to: worktree.appendingPathComponent("README.md"))
    try initializeRepository(at: sibling)
    try createCommittedFeature(in: sibling, name: "feature/sibling")
    try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertTrue(control.items.contains { $0.branch == "feature/target" && $0.isDirty })
    let queries = GitQueryCount()
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if query.directory.url.path == sibling.path && query.arguments == ["rev-parse", "HEAD"] && queries.next() == 2 {
        try FileManager.default.moveItem(at: worktree, to: moved)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
      }
      return output
    }
    let scan = discovery.scanFolders(in: [workspace])
    let target = try XCTUnwrap(
      scan.items.first { $0.branch == "feature/target" && $0.repositoryPath == canonicalPath(repository) },
      "items=\(scan.items.map { "\($0.repositoryPath):\($0.branch)" }); diagnostics=\(scan.diagnostics)")
    XCTAssertNil(target.worktreePath)
    XCTAssertFalse(target.isDirty)
    XCTAssertNil(target.workingTreeActivityAt)
    XCTAssertNotNil(target.lastCommitAt)
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Working tree changed before scan publication: \(worktree.path)") })
  }

  func testLaterSiblingReplacesNestedAncestorBeforePublication() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitLateAncestorReplacement")
    defer { try? FileManager.default.removeItem(at: directory) }
    let ancestor = directory.appendingPathComponent("a-ancestor")
    let repository = ancestor.appendingPathComponent("repo")
    let moved = directory.appendingPathComponent("moved-ancestor")
    let sibling = directory.appendingPathComponent("z-sibling")
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/target")
    try initializeRepository(at: sibling)
    try createCommittedFeature(in: sibling, name: "feature/sibling")
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try Data("dirty\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertTrue(control.items.contains { $0.branch == "feature/target" && $0.isDirty })
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.directoryOpened = { opened in
      guard opened.path == sibling.path else { return }
      try? FileManager.default.moveItem(at: ancestor, to: moved)
      try? FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
    }
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertFalse(scan.items.contains { $0.branch == "feature/target" })
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/sibling" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Directory changed before scan publication: \(repository.path)") })
  }

  func testDefaultGitDiscoveryCaptureUsesOpenedCheckoutAfterPathReplacement() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDefaultCapture")
    defer { try? FileManager.default.removeItem(at: directory) }
    let checkout = directory.appendingPathComponent("checkout")
    let moved = directory.appendingPathComponent("moved")
    try initializeRepository(at: checkout, branch: "original")
    let owned = try OwnedDirectory.open(path: checkout.path)
    try FileManager.default.moveItem(at: checkout, to: moved)
    try initializeRepository(at: checkout, branch: "replacement")
    let output = try GitDiscovery(runtime: fixtureRuntime).capture(
      GitDiscoveryQuery(directory: owned, arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"]))
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "original")
  }

  func testDirtyPathLexicalRejectionKeepsOutsideDateOutOfScanner() throws {
    let directory = try makeTemporaryDirectory(prefix: "DirtyPathLexical")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace")
    let repository = workspace.appendingPathComponent("repo")
    let outside = workspace.appendingPathComponent("outside.txt")
    let inside = repository.appendingPathComponent("inside.txt")
    try initializeRepository(at: repository)
    try Data("outside".utf8).write(to: outside)
    try Data("inside".utf8).write(to: inside)
    let outsideDate = Date(timeIntervalSince1970: 2_000_000_000)
    let insideDate = outsideDate.addingTimeInterval(1)
    try FileManager.default.setAttributes([.modificationDate: outsideDate], ofItemAtPath: outside.path)
    try FileManager.default.setAttributes([.modificationDate: insideDate], ofItemAtPath: inside.path)
    let absolutePathMirror = repository.appendingPathComponent(String(outside.path.dropFirst()))
    try FileManager.default.createDirectory(at: absolutePathMirror.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("mirror".utf8).write(to: absolutePathMirror)
    try FileManager.default.setAttributes([.modificationDate: insideDate], ofItemAtPath: absolutePathMirror.path)
    let owned = try OwnedDirectory.open(path: repository.path)
    XCTAssertEqual(try owned.modificationDate(relativePath: "inside.txt"), insideDate)
    for dirtyPath in [outside.path, "../outside.txt"] {
      XCTAssertNil(try owned.modificationDate(relativePath: dirtyPath))
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let defaultCapture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "status" {
          return SubprocessOutput(status: 0, standardOutput: Data(" M \(dirtyPath)\0".utf8), standardError: Data())
        }
        return try defaultCapture(query)
      }
      let scan = discovery.scanFolders(in: [
        WorkspaceRoot(id: "root", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
      ])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
      XCTAssertTrue(item.isDirty)
      XCTAssertNil(item.workingTreeActivityAt)
      XCTAssertEqual(scan.diagnostics, ["Could not read modification dates for 1 dirty paths in \(repository.path)"])
    }
  }

  func testScanDirectoryExcludesEachPackageAndHiddenDirectory() throws {
    let directory = try makeTemporaryDirectory(prefix: "ScanDirectoryTypes")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    for name in [
      "control", "item.app", "item.bundle", "item.framework", "item.plugin", "item.xcodeproj", "item.xcworkspace", "item.playground",
      "hidden",
    ] {
      let child = directory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
      if name == "hidden" { XCTAssertEqual(chflags(child.path, UInt32(UF_HIDDEN)), 0) }
      var information = stat()
      XCTAssertEqual(lstat(child.path, &information), 0)
      let eligible = try isScanDirectory(name: name, information: information) && !OwnedDirectory.open(path: child.path).isPackageOrBundle()
      XCTAssertEqual(eligible, name == "control", name)
      try initializeRepository(at: child.appendingPathComponent("repo"), branch: "feature/\(name)")
    }
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertEqual(scan.items.map(\.branch), ["feature/control"])
  }
  func testOwnedDirectoryRefusesRedirectedAncestorAndChildIndependently() throws {
    let directory = try makeTemporaryDirectory(prefix: "OwnedDirectoryNoFollow")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let outside = directory.appendingPathComponent("outside")
    let ancestor = directory.appendingPathComponent("ancestor")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("child"), withDestinationURL: outside)
    XCTAssertThrowsError(try OwnedDirectory.open(path: ancestor.path)) {
      assertNativePOSIXRefusal($0, code: ENOTDIR, operation: "Open directory component ancestor in \(ancestor.path)")
    }
    let owned = try OwnedDirectory.open(path: root.path)
    XCTAssertThrowsError(try owned.child(named: "child")) {
      assertNativePOSIXRefusal($0, code: ENOTDIR, operation: "Open child directory child in \(root.path)")
    }
    XCTAssertTrue(owned.matchesCurrentPath)
    try FileManager.default.moveItem(at: root, to: directory.appendingPathComponent("moved"))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    XCTAssertFalse(owned.matchesCurrentPath)
  }

  func testOwnedDirectoryRefusesSymlinkAndFIFOAsRegularFiles() throws {
    let directory = try makeTemporaryDirectory(prefix: "OwnedRegularFile")
    defer { try? FileManager.default.removeItem(at: directory) }
    let outside = directory.appendingPathComponent("outside.txt")
    try Data("outside".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.txt"), withDestinationURL: outside)
    let fifo = directory.appendingPathComponent("pipe")
    XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
    let owned = try OwnedDirectory.open(path: directory.path)
    XCTAssertThrowsError(try owned.openRegularFile(named: "link.txt")) {
      assertNativePOSIXRefusal($0, code: ELOOP, operation: "Open regular file link.txt in \(directory.path)")
    }
    XCTAssertThrowsError(try owned.openRegularFile(named: "pipe")) { error in
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong FIFO error: \(error)") }
      XCTAssertEqual(message, "Expected a regular file at \(fifo.path)")
    }
    let handle = try owned.openRegularFile(named: "outside.txt")
    XCTAssertEqual(try handle.readToEnd(), Data("outside".utf8))
    try handle.close()
  }

  func testChildReplacementAfterClassificationNeverQueriesOutsideRepository() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitChildReplacement")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let child = root.appendingPathComponent("child")
    let outside = directory.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try initializeRepository(at: outside)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.childClassified = { candidate in
      guard candidate.path == child.path else { return }
      try? FileManager.default.moveItem(at: child, to: directory.appendingPathComponent("moved"))
      try? FileManager.default.createSymbolicLink(at: child, withDestinationURL: outside)
    }
    XCTAssertEqual(try discovery.repositories(below: root), [])
  }

  func testRenamedCheckoutDescriptorKeepsGitAnchoredAndRejectsRootPublication() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDescriptorRename")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let moved = directory.appendingPathComponent("moved")
    let outside = directory.appendingPathComponent("outside")
    let repository = root.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["checkout", "-b", "feature/original"], at: repository)
    let owned = try OwnedDirectory.open(path: repository.path)
    try FileManager.default.moveItem(at: root, to: moved)
    try initializeRepository(at: outside.appendingPathComponent("repo"))
    try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside)
    let output = try captureFixtureGit(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: owned)
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(
      String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "feature/original")
    XCTAssertFalse(owned.matchesCurrentPath)

    try FileManager.default.removeItem(at: root)
    try FileManager.default.moveItem(at: moved, to: root)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.directoryOpened = { opened in
      guard opened.path == repository.path else { return }
      try? FileManager.default.moveItem(at: root, to: moved)
      try? FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside)
    }
    let scan = discovery.scanFolders(in: [WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Workspace changed during scan") })
    XCTAssertEqual(Set(scan.repositories.map(\.condition)), [.unreadable], "They are still listed")
  }

  func testReplacedOpenedChildRejectsRepositoryPublication() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitOpenedChild")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let child = root.appendingPathComponent("child")
    let moved = directory.appendingPathComponent("moved")
    let outside = directory.appendingPathComponent("outside")
    try initializeRepository(at: child)
    let listed = canonicalPath(child)
    try createCommittedFeature(in: child, name: "feature/inside")
    try initializeRepository(at: outside)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.directoryOpened = { opened in
      guard opened.path == child.path else { return }
      try? FileManager.default.moveItem(at: child, to: moved)
      try? FileManager.default.createSymbolicLink(at: child, withDestinationURL: outside)
    }
    let scan = discovery.scanFolders(in: [WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: fixtureRuntime.now())])
    XCTAssertTrue(scan.items.isEmpty)
    let change = scan.issues.first { $0.message.contains("Repository changed during scan") }
    XCTAssertEqual(change?.scope, .repository(listed), "\(scan.diagnostics)")
  }

  func testRedirectedStoredWorkspaceRootNeverDiscoversOutsideRepository() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryRedirectedRoot")
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let outside = directory.appendingPathComponent("outside")
    let repository = outside.appendingPathComponent("outside-repo")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/outside")
    let root = WorkspaceRoot(id: "selected", path: selected.path, name: "selected", addedAt: fixtureRuntime.now())
    XCTAssertTrue(GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root]).diagnostics.isEmpty)
    try FileManager.default.removeItem(at: selected)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: outside)
    let redirected = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(redirected.items.isEmpty)
    XCTAssertTrue(redirected.diagnostics.contains { $0.contains("unavailable or redirected") })
    try FileManager.default.removeItem(at: selected)
    let missing = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(missing.items.isEmpty)
    XCTAssertTrue(missing.diagnostics.contains { $0.contains("unavailable or redirected") })
  }

  func testRedirectedParentOfStoredWorkspaceRootIsRejected() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryRedirectedParent")
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("parent")
    let selected = parent.appendingPathComponent("selected")
    let outsideParent = directory.appendingPathComponent("outside-parent")
    let outside = outsideParent.appendingPathComponent("selected")
    let repository = outside.appendingPathComponent("outside-repo")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/outside")
    let root = WorkspaceRoot(id: "selected", path: selected.path, name: "selected", addedAt: fixtureRuntime.now())
    try FileManager.default.removeItem(at: parent)
    try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outsideParent)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("unavailable or redirected") })
  }
  func testMacOSRootAliasUsesOnlyWholeRootComponents() {
    for (path, expected) in [
      ("/var", "/private/var"), ("/var/log", "/private/var/log"), ("/tmp", "/private/tmp"), ("/tmp/work", "/private/tmp/work"),
      ("/etc", "/private/etc"), ("/etc/config", "/private/etc/config"), ("/vary", "/vary"), ("/tmpfile", "/tmpfile"),
      ("/etcetera", "/etcetera"), ("/private/tmp/work", "/private/tmp/work"),
    ] { XCTAssertEqual(macOSRootAlias(path), expected) }
  }

  func testLegacyRootWorkspaceIsRejectedBeforeEnumeration() {
    let root = WorkspaceRoot(id: "legacy", path: "/", name: "root", addedAt: fixtureRuntime.now(), repositories: ["/tmp"])
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.workspaceWillOpen = { XCTFail("Opened \($0.path)") }
    discovery.directoryOpened = { XCTFail("Opened \($0.path)") }
    let scan = discovery.waitForScan(in: [root])
    XCTAssertTrue(scan.items.isEmpty)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("filesystem root") })
  }

  func testExternalSymlinkIsRejected() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryExternalSymlink")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let externalAlias = directory.appendingPathComponent("external-alias")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: externalAlias, withDestinationURL: workspace)
    XCTAssertFalse(GitDiscovery(runtime: fixtureRuntime).isInsideAnyWorkspace(externalAlias.path, workspaces: [workspace.path]))
  }

  func testInRootSymlinkEscapingWorkspaceIsExternal() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryEscapingSymlink")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    let alias = workspace.appendingPathComponent("escape")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
    XCTAssertFalse(GitDiscovery(runtime: fixtureRuntime).isInsideAnyWorkspace(alias.path, workspaces: [canonicalPath(workspace)]))
  }

  func testSelectedWorkspaceAliasRequiresResolvedContainment() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoverySelectedAlias")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    let selectedAlias = directory.appendingPathComponent("selected-alias")
    let escapingAlias = selectedAlias.appendingPathComponent("escape")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: workspace)
    try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("escape"), withDestinationURL: outside)

    let discovery = GitDiscovery(runtime: fixtureRuntime)
    let aliases = [macOSRootAlias(selectedAlias.path): canonicalPath(workspace)]
    XCTAssertFalse(discovery.isInsideAnyWorkspace(selectedAlias.path, workspaces: [canonicalPath(workspace)]))
    XCTAssertTrue(discovery.isInsideAnyWorkspace(selectedAlias.path, workspaces: [canonicalPath(workspace)], aliases: aliases))
    XCTAssertFalse(discovery.isInsideAnyWorkspace(escapingAlias.path, workspaces: [canonicalPath(workspace)], aliases: aliases))
  }

  func testSelectedAliasWorktreeIsScannedAsCanonicalDirtyWork() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryAliasWorktree")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let alias = directory.appendingPathComponent("selected-alias")
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    let worktree = workspace.appendingPathComponent("linked", isDirectory: true)
    try initializeRepository(at: repository)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
    try runGit(["worktree", "add", "-b", "feature/alias", worktree.path], at: repository)
    let registration = repository.appendingPathComponent(".git/worktrees/linked/gitdir")
    try Data("\(alias.appendingPathComponent("linked/.git").path)\n".utf8).write(to: registration)
    try Data("dirty\n".utf8).write(to: worktree.appendingPathComponent("dirty.txt"))

    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now(), aliases: [alias.path])
    let item = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root]).items.first { $0.branch == "feature/alias" })
    XCTAssertEqual(item.repositoryPath, canonicalPath(repository))
    XCTAssertEqual(item.worktreePath, canonicalPath(worktree))
    XCTAssertFalse(item.isOutsideWorkspace)
    XCTAssertTrue(item.isDirty)
    XCTAssertNotNil(item.workingTreeActivityAt)

    let currentDirectory = FileManager.default.currentDirectoryPath
    let relativeAlias =
      Array(repeating: "..", count: URL(fileURLWithPath: currentDirectory).pathComponents.count - 1).joined(separator: "/") + alias.path
    for malformedAlias in [relativeAlias, alias.path + "\0suffix"] {
      let malformedRoot = WorkspaceRoot(
        id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now(), aliases: [malformedAlias])
      let rejected = try XCTUnwrap(
        GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [malformedRoot]).items.first { $0.branch == "feature/alias" })
      XCTAssertTrue(rejected.isOutsideWorkspace, malformedAlias)
      XCTAssertNil(rejected.workingTreeActivityAt, malformedAlias)
    }
  }

  func testMalformedPorcelainRecordsWithholdOnlyTheirDates() throws {
    let directory = try makeTemporaryDirectory(prefix: "MalformedPorcelain")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let valid = repository.appendingPathComponent(" valid\nname")
    try Data("valid".utf8).write(to: valid)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: valid.path)
    let invalidRecords = ["    valid\nname", "XM  valid\nname", " Mx valid\nname", "?? ", "R   valid\nname\0", "C   valid\nname\0"]
    for invalid in invalidRecords {
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.dirtyPathWillInspect = { path in
        XCTAssertFalse(path.isEmpty, "Malformed status record must not reach path inspection")
        XCTAssertEqual(path, " valid\nname")
      }
      let capture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "status" {
          return SubprocessOutput(status: 0, standardOutput: Data((" M  valid\nname\0" + invalid + "\0").utf8), standardError: Data())
        }
        return try capture(query)
      }
      let scan = discovery.scanFolders(in: [WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())])
      let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
      XCTAssertEqual(item.workingTreeActivityAt, date, invalid)
      XCTAssertTrue(scan.diagnostics.contains { $0.contains("Could not read modification dates") }, invalid)
    }
  }

  func testDiscoverySkipsInvalidGitMetadataAndSortsRepositories() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoverySorting")
    defer { try? FileManager.default.removeItem(at: directory) }

    let invalid = directory.appendingPathComponent("invalid", isDirectory: true)
    try FileManager.default.createDirectory(at: invalid.appendingPathComponent(".git"), withIntermediateDirectories: true)
    for name in ["zeta", "alpha"] {
      let repository = directory.appendingPathComponent(name, isDirectory: true)
      try initializeRepository(at: repository)
      try createCommittedFeature(in: repository, name: "feature/\(name)")
    }

    let root = WorkspaceRoot(id: "workspace", path: directory.path, name: "workspace", addedAt: fixtureRuntime.now())
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    let items = scan.items
    XCTAssertEqual(items.map(\.repositoryName), ["alpha", "zeta"])
    XCTAssertFalse(items.contains { $0.repositoryName == "invalid" })
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("invalid") })
  }

  func testOriginHeadDeterminesAnUnconventionalDefaultBranch() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryOriginHead")
    defer { try? FileManager.default.removeItem(at: directory) }
    try initializeRepository(at: directory, branch: "trunk")
    try createCommittedFeature(in: directory, name: "feature/merged")
    try runGit(["switch", "trunk"], at: directory)
    try runGit(["merge", "--no-ff", "feature/merged", "-m", "Merge feature"], at: directory)
    try runGit(["update-ref", "refs/remotes/origin/trunk", "refs/heads/trunk"], at: directory)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], at: directory)

    let root = WorkspaceRoot(id: "workspace", path: directory.path, name: "workspace", addedAt: fixtureRuntime.now())
    XCTAssertFalse(GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: [root]).contains { $0.branch == "feature/merged" })
  }

  func testMissingOriginHeadIsExpectedFallbackWithoutDiagnostic() throws {
    let folder = try makeTemporaryDirectory(prefix: "GitDiscoveryMissingOriginHead")
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appendingPathComponent("repository")
    try initializeRepository(at: directory)
    try createCommittedFeature(in: directory, name: "feature/work")

    let root = WorkspaceRoot(id: "workspace", path: folder.path, name: "workspace", addedAt: fixtureRuntime.now())
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(scan.diagnostics.isEmpty)
    XCTAssertEqual(scan.items.map(\.branch), ["feature/work"])
  }

  func testWorktreeAndBranchCommandFailuresAndMalformedOutputKeepExactDiagnostics() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitCommandFailures")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let unaffected = directory.appendingPathComponent("unaffected")
    try initializeRepository(at: repository)
    try createCommittedFeature(in: repository, name: "feature/kept")
    try initializeRepository(at: unaffected)
    try createCommittedFeature(in: unaffected, name: "feature/control")
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    let workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    let control = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertTrue(control.diagnostics.isEmpty)
    XCTAssertTrue(control.items.contains { $0.branch == "feature/kept" })
    for (command, malformed) in [("worktree", false), ("for-each-ref", false), ("worktree", true), ("for-each-ref", true)] {
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        if query.directory.url.path == repository.path && query.arguments.first == command {
          return SubprocessOutput(status: malformed ? 0 : 19, standardOutput: malformed ? Data([0xFF]) : Data(), standardError: Data())
        }
        return try capture(query)
      }
      let scan = discovery.scanFolders(in: [workspace])
      let diagnostic =
        malformed
        ? "Git \(command) returned unreadable output in \(repository.path)" : "Git \(command) failed in \(repository.path) (exit 19)"
      XCTAssertTrue(scan.diagnostics.contains(diagnostic), "\(command): \(scan.diagnostics)")
      XCTAssertTrue(scan.items.contains { $0.branch == "feature/control" }, "\(command): \(scan.items.map(\.branch))")
    }
  }

  func testMalformedOriginHeadReportsIncompleteScanAndKeepsBranchFallback() throws {
    let folder = try makeTemporaryDirectory(prefix: "GitDiscoveryMalformedOriginHead")
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appendingPathComponent("repository")
    try initializeRepository(at: directory)
    try createCommittedFeature(in: directory, name: "feature/work")
    let remoteRefs = directory.appendingPathComponent(".git/refs/remotes/origin", isDirectory: true)
    try FileManager.default.createDirectory(at: remoteRefs, withIntermediateDirectories: true)
    try Data("ref: refs/heads/bad ref\n".utf8).write(to: remoteRefs.appendingPathComponent("HEAD"))

    let root = WorkspaceRoot(id: "workspace", path: folder.path, name: "workspace", addedAt: fixtureRuntime.now())
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Git symbolic-ref failed") })
    XCTAssertTrue(scan.items.contains { $0.branch == "feature/work" })
  }

  func testDiscoveryHonorsDepthIgnoredDirectoriesAndSymlinks() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryBoundaries")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

    let included = workspace.appendingPathComponent("included", isDirectory: true)
    try initializeRepository(at: included)
    try createCommittedFeature(in: included, name: "feature/included")

    let deep = workspace.appendingPathComponent("level/deep", isDirectory: true)
    try initializeRepository(at: deep)
    try createCommittedFeature(in: deep, name: "feature/deep")

    let ignored = workspace.appendingPathComponent("node_modules", isDirectory: true)
    try initializeRepository(at: ignored)
    try createCommittedFeature(in: ignored, name: "feature/ignored")

    for name in [".hidden", "Project.xcodeproj", "Application.app"] {
      let repository = workspace.appendingPathComponent(name, isDirectory: true)
      try initializeRepository(at: repository)
      try createCommittedFeature(in: repository, name: "feature/excluded")
    }

    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    try initializeRepository(at: outside)
    try createCommittedFeature(in: outside, name: "feature/symlinked")
    try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("linked"), withDestinationURL: outside)

    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
    let items = GitDiscovery(runtime: fixtureRuntime, maximumDepth: 1).discoverFolders(in: [root])
    XCTAssertEqual(Set(items.map(\.repositoryName)), Set(["included"]))
    XCTAssertEqual(items.map(\.branch), ["feature/included"])
  }

  func testDiscoveryIncludesDirtyDefaultAndExcludesMergedBranches() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryMerged")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    try initializeRepository(at: repository)

    try createCommittedFeature(in: repository, name: "feature/merged")
    try runGit(["switch", "main"], at: repository)
    try runGit(["merge", "--no-ff", "feature/merged", "-m", "Merge feature"], at: repository)
    try createCommittedFeature(in: repository, name: "feature/open")
    try runGit(["switch", "main"], at: repository)
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))

    let root = WorkspaceRoot(id: "workspace", path: directory.path, name: "workspace", addedAt: fixtureRuntime.now())
    let items = GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: [root])
    let dirtyMain = try XCTUnwrap(items.first { $0.branch == "main" && $0.isDirty })
    XCTAssertNotNil(dirtyMain.workingTreeActivityAt)
    XCTAssertTrue(items.contains { $0.branch == "feature/open" && $0.worktreePath == nil })
    XCTAssertFalse(items.contains { $0.branch == "feature/merged" })
  }

  func testDeletedDirtyFileKeepsDirtyStateWithoutFabricatingModificationDateOrOmission() throws {
    let folder = try makeTemporaryDirectory(prefix: "GitDiscoveryDeletedDirtyFile")
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appendingPathComponent("repository")
    try initializeRepository(at: directory)
    try FileManager.default.removeItem(at: directory.appendingPathComponent("README.md"))

    let root = WorkspaceRoot(id: "workspace", path: folder.path, name: "workspace", addedAt: fixtureRuntime.now())
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertTrue(scan.items.contains { $0.branch == "main" && $0.isDirty })
    XCTAssertTrue(scan.diagnostics.isEmpty)
    XCTAssertNil(scan.items.first { $0.branch == "main" }?.workingTreeActivityAt)
  }

  func testDirtySymlinkOutsideSelectedWorkspaceOmitsModificationDate() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryDirtySymlink")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    let outside = directory.appendingPathComponent("outside.txt")
    try initializeRepository(at: repository)
    try Data("outside\n".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: repository.appendingPathComponent("escape"), withDestinationURL: outside)

    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
    XCTAssertTrue(item.isDirty)
    XCTAssertNil(item.workingTreeActivityAt)
    XCTAssertTrue(scan.diagnostics.contains { $0.contains("Skipped modification date outside the configured workspaces") })
  }

  func testDiscoveryReportsDetachedExternalWorktree() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryDetached")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    let detached = directory.appendingPathComponent("detached", isDirectory: true)
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "--detach", detached.path, "HEAD"], at: repository)
    try Data("untracked\n".utf8).write(to: detached.appendingPathComponent("outside.txt"))

    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
    let item = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: [root]).first { $0.branch.hasPrefix("detached@") })
    XCTAssertEqual(item.worktreePath, detached.standardizedFileURL.path)
    XCTAssertEqual(item.lastCommitSubject, "Detached worktree")
    XCTAssertTrue(item.isOutsideWorkspace)
    XCTAssertFalse(item.isDirty)
    XCTAssertNil(item.workingTreeActivityAt)
    XCTAssertNil(item.lastCommitAt)
  }

  func testExternalBranchWorktreeIsMetadataOnlyEvenWhenDirty() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryExternalBranch")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/outside", "main"], at: repository)
    try runGit(["worktree", "add", outside.path, "feature/outside"], at: repository)
    try Data("untracked\n".utf8).write(to: outside.appendingPathComponent("outside.txt"))

    let root = WorkspaceRoot(id: "workspace", path: workspace.path, name: "workspace", addedAt: fixtureRuntime.now())
    let item = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: [root]).first { $0.branch == "feature/outside" })
    XCTAssertTrue(item.isOutsideWorkspace)
    XCTAssertFalse(item.isDirty)
    XCTAssertNil(item.workingTreeActivityAt)
  }

  func testWorktreeInsideAnotherConfiguredWorkspaceIsNotOutside() throws {
    let directory = try makeTemporaryDirectory(prefix: "GitDiscoveryMultipleRoots")
    defer { try? FileManager.default.removeItem(at: directory) }
    let firstWorkspace = directory.appendingPathComponent("first", isDirectory: true)
    let secondWorkspace = directory.appendingPathComponent("second", isDirectory: true)
    let repository = firstWorkspace.appendingPathComponent("repo", isDirectory: true)
    let worktree = secondWorkspace.appendingPathComponent("repo-feature", isDirectory: true)
    try FileManager.default.createDirectory(at: secondWorkspace, withIntermediateDirectories: true)
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/shared", "main"], at: repository)
    try runGit(["worktree", "add", worktree.path, "feature/shared"], at: repository)

    let roots = [
      WorkspaceRoot(id: "first", path: firstWorkspace.path, name: "first", addedAt: fixtureRuntime.now()),
      WorkspaceRoot(id: "second", path: secondWorkspace.path, name: "second", addedAt: fixtureRuntime.now()),
    ]
    let item = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: roots).first { $0.branch == "feature/shared" })
    XCTAssertEqual(item.worktreePath, canonicalPath(worktree))
    XCTAssertFalse(item.isOutsideWorkspace)
    XCTAssertNotNil(item.lastCommitAt)
  }

  func testBranchMetadataIsDiscovered() throws {
    let folder = try makeTemporaryDirectory(prefix: "GitDiscoveryRoot")
    defer { try? FileManager.default.removeItem(at: folder) }
    let directory = folder.appendingPathComponent("repository")
    try initializeRepository(at: directory, branch: "master")
    try createCommittedFeature(in: directory, name: "feature/metadata", subject: "Metadata subject")

    let root = WorkspaceRoot(id: "root", path: folder.path, name: "root", addedAt: fixtureRuntime.now())
    let item = try XCTUnwrap(GitDiscovery(runtime: fixtureRuntime).discoverFolders(in: [root]).first { $0.branch == "feature/metadata" })
    XCTAssertEqual(item.repositoryPath, canonicalPath(directory))
    XCTAssertEqual(item.repositoryName, directory.lastPathComponent)
    XCTAssertEqual(item.lastCommitSubject, "Metadata subject")
    XCTAssertNotNil(item.lastCommitAt)
  }

  private func createCommittedFeature(in repository: URL, name: String, subject: String = "Feature work") throws {
    try runGit(["switch", "-c", name], at: repository)
    let filename = name.replacingOccurrences(of: "/", with: "-") + ".txt"
    try Data("feature\n".utf8).write(to: repository.appendingPathComponent(filename))
    try runGit(["add", filename], at: repository)
    try runGit(["commit", "-m", subject], at: repository)
  }
}
