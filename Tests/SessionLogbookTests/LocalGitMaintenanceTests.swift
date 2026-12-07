import Darwin
import Foundation
import XCTest

@testable import LogbookCore

struct MaintenanceFixture {
  let directory: URL
  let repository: URL
  let checkout: URL
  let store: LogbookStore
  let workspace: WorkspaceRoot

  init(workspaceSubdirectory: String? = nil) throws {
    let directory = try makeTemporaryDirectory(prefix: "LocalMaintenance")
    self.directory = directory
    let workspaceDirectory = workspaceSubdirectory.map { directory.appendingPathComponent($0) } ?? directory
    if workspaceSubdirectory != nil { try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: false) }
    repository = workspaceDirectory.appendingPathComponent("repo")
    checkout = workspaceDirectory.appendingPathComponent("linked")
    store = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    try initializeRepository(at: repository)
    workspace = try store.addWorkspace(path: workspaceDirectory.path)
    try runGit(["branch", "feature/finished"], at: repository)
  }
  func addCheckout() throws { try runGit(["worktree", "add", checkout.path, "feature/finished"], at: repository) }
  func setOriginDefault() throws {
    try runGit(["update-ref", "refs/remotes/origin/main", "main"], at: repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"], at: repository)
  }
  func preview(
    branch: String? = "feature/finished", service: LocalGitMaintenance = LocalGitMaintenance(runtime: fixtureRuntime),
    discardLocalChanges: Bool = false
  ) throws -> [LocalCleanupCandidate] {
    let snapshot = try store.snapshot()
    return try service.preview(
      targets: [CleanupTarget(repositoryPath: repository.path, branch: branch)], items: snapshot.items, workspaces: snapshot.workspaces,
      discardLocalChanges: discardLocalChanges)
  }
  func branchExists(_ branch: String = "feature/finished") throws -> Bool {
    let directory = try OwnedDirectory.open(path: repository.path)
    return try captureFixtureGit(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], directory: directory).status == 0
  }
  func clean() { try? FileManager.default.removeItem(at: directory) }
}

final class LocalGitMaintenanceTests: XCTestCase {
  func testForceRemovalRequiresConsentAndKeepsBranchAndClaims() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let owner = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path)
    try Data("changed".utf8).write(to: f.checkout.appendingPathComponent("README.md"))
    try Data("untracked".utf8).write(to: f.checkout.appendingPathComponent("new file\u{0301}.txt"))
    try Data("cache/\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
    try FileManager.default.createDirectory(at: f.checkout.appendingPathComponent("cache"), withIntermediateDirectories: false)
    try Data("ignored".utf8).write(to: f.checkout.appendingPathComponent("cache/output"))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let target = CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)
    func preview(_ discard: Bool, _ ignored: Bool) throws -> LocalCleanupCandidate {
      try XCTUnwrap(
        service.preview(
          targets: [target], items: [owner], workspaces: [f.workspace], includeIgnoredFiles: ignored, discardLocalChanges: discard
        ).first { $0.kind == .worktree })
    }
    let ordinary = try preview(false, true)
    XCTAssertFalse(ordinary.canSelect)
    XCTAssertFalse(ordinary.discardsLocalChanges)
    XCTAssertEqual(ordinary.changedPaths, ["README.md", "new file\u{0301}.txt"])
    XCTAssertTrue(ordinary.blockers.contains { $0.contains("modified or untracked") })
    XCTAssertFalse(try preview(true, false).canSelect, "Ignored content needs its own consent")
    XCTAssertEqual(service.execute(selected: [ordinary], store: f.store).map(\.succeeded), [false])
    let forced = try preview(true, true)
    XCTAssertTrue(forced.canSelect, "\(forced.blockers)")
    XCTAssertTrue(forced.discardsLocalChanges)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTAssertEqual(query.arguments, ["worktree", "remove", "--force", "--", canonicalPath(f.checkout)])
      }
      return try native(query)
    }
    XCTAssertEqual(service.execute(selected: [forced], store: f.store).map(\.succeeded), [true])
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertTrue(try f.branchExists())
    XCTAssertEqual(try f.store.item(id: owner.id), owner)
  }

  func testForceConsentDoesNotForceCleanWorktreeOrPermitLateLocalChanges() throws {
    for initiallyDirty in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      if initiallyDirty { try Data("changed".utf8).write(to: f.checkout.appendingPathComponent("README.md")) }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let candidate = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          discardLocalChanges: true
        ).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
      XCTAssertEqual(candidate.discardsLocalChanges, initiallyDirty)
      service.beforeFinalProof = { _ in try Data("new work".utf8).write(to: f.checkout.appendingPathComponent("late.txt")) }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
      XCTAssertFalse(result.succeeded)
      if initiallyDirty { XCTAssertTrue(result.message.contains("Local changes changed since review"), result.message) }
      XCTAssertEqual(try String(contentsOf: f.checkout.appendingPathComponent("late.txt"), encoding: .utf8), "new work")
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testForceRemovalRefusesIncompleteChangedFileInventory() throws {
    for malformed in ["README.md", "", "/outside\0", "../outside\0", "nested/\0"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("preserve".utf8).write(to: f.checkout.appendingPathComponent("README.md"))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments.starts(with: ["diff", "--name-only"]) {
          return SubprocessOutput(status: 0, standardOutput: Data(malformed.utf8), standardError: Data())
        }
        return try native(query)
      }
      let candidate = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          discardLocalChanges: true
        ).first { $0.kind == .worktree })
      XCTAssertFalse(candidate.canSelect, malformed)
      XCTAssertTrue(candidate.blockers.contains { $0.contains("inventor") }, "\(candidate.blockers)")
      XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
      XCTAssertEqual(try String(contentsOf: f.checkout.appendingPathComponent("README.md"), encoding: .utf8), "preserve")
    }
  }

  func testForceRemovalRefusesNewPathAfterFinalStatusQuery() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try Data("changed".utf8).write(to: f.checkout.appendingPathComponent("README.md"))
    let final = TestDateProvider(.distantPast)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(
      service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
        discardLocalChanges: true
      ).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect)
    service.beforeFinalProof = { _ in final.set(.distantFuture) }
    let native = service.capture
    service.capture = { query in
      let result = try native(query)
      if final() == .distantFuture && query.arguments.first == "status" {
        try Data("keep".utf8).write(to: f.checkout.appendingPathComponent("late.txt"))
      }
      return result
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("Local changes changed since review"), result.message)
    XCTAssertEqual(try String(contentsOf: f.checkout.appendingPathComponent("late.txt"), encoding: .utf8), "keep")
    XCTAssertTrue(try f.branchExists())
  }

  func testForceRemovalRechecksStatusAndRetainsConsentForSameFileEdits() throws {
    for stageFile in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let path = f.checkout.appendingPathComponent("draft.txt")
      try Data("draft".utf8).write(to: path)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let candidate = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          discardLocalChanges: true
        ).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect)
      service.beforeFinalProof = { _ in
        try Data("updated draft".utf8).write(to: path)
        if stageFile { try runGit(["add", "draft.txt"], at: f.checkout) }
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
      XCTAssertEqual(result.succeeded, !stageFile, result.message)
      if stageFile {
        XCTAssertTrue(result.message.contains("Local changes changed since review"), result.message)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "updated draft")
      }
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testForceRemovalHandlesStagedRenamesDeletionsAndUntrackedFiles() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["mv", "README.md", "renamed.md"], at: f.checkout)
    try Data("more edits".utf8).write(to: f.checkout.appendingPathComponent("renamed.md"))
    try Data("new".utf8).write(to: f.checkout.appendingPathComponent("new.txt"))
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(
      service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
        discardLocalChanges: true
      ).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths, ["README.md", "new.txt", "renamed.md"])
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [true])
    XCTAssertTrue(try f.branchExists())
  }

  func testForceRemovalInventoriesOpposingChangesAndStagedOnlyFiles() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let readme = f.checkout.appendingPathComponent("README.md")
    let original = try Data(contentsOf: readme)
    let removed = f.checkout.appendingPathComponent("removed-after-staging.txt")
    try Data("staged edit".utf8).write(to: readme)
    try Data("staged addition".utf8).write(to: removed)
    try Data("staged only".utf8).write(to: f.checkout.appendingPathComponent("staged-only.txt"))
    try runGit(["add", "README.md", "removed-after-staging.txt", "staged-only.txt"], at: f.checkout)
    try original.write(to: readme)
    try FileManager.default.removeItem(at: removed)
    try Data("untracked".utf8).write(to: f.checkout.appendingPathComponent("untracked.txt"))

    let status = try fixtureGit(["status", "--porcelain=v1", "-z", "--untracked-files=all"], at: f.checkout)
    XCTAssertEqual(
      String(decoding: status, as: UTF8.self), "MM README.md\0AD removed-after-staging.txt\0A  staged-only.txt\0?? untracked.txt\0")
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths, ["README.md", "removed-after-staging.txt", "staged-only.txt", "untracked.txt"])
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [true])
    XCTAssertTrue(try f.branchExists())
  }

  func testForceRemovalInventoriesByteDistinctEquivalentPathsInByteOrder() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let stagedPaths = ["e\u{0301}.txt", "z.txt", "\u{00E9}.txt"]
    let blob = GitOutput.line(from: String(decoding: try fixtureGit(["hash-object", "README.md"], at: f.checkout), as: UTF8.self))
    // The index can hold spellings that the checkout filesystem aliases.
    try runGit(["config", "core.precomposeUnicode", "false"], at: f.repository)
    for path in stagedPaths.reversed() { try runGit(["update-index", "--add", "--cacheinfo", "100644,\(blob),\(path)"], at: f.checkout) }
    XCTAssertEqual(
      try fixtureGit(["diff", "--cached", "--name-only", "-z", "HEAD", "--"], at: f.checkout),
      Data((stagedPaths.joined(separator: "\0") + "\0").utf8))
    let candidate = try XCTUnwrap(f.preview(discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths.map { Data($0.utf8) }, stagedPaths.map { Data($0.utf8) })
  }

  func testForceRemovalProtectsDirtyLinkedDefaultAndRefusesChangedBaseAtFinalProof() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let protectedCheckout = f.directory.appendingPathComponent("default")
    try runGit(["worktree", "add", "-b", "release", protectedCheckout.path], at: f.repository)
    try runGit(["update-ref", "refs/remotes/origin/release", "release"], at: f.repository)
    try runGit(["update-ref", "refs/remotes/origin/feature/finished", "feature/finished"], at: f.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/release"], at: f.repository)
    let protectedEdit = protectedCheckout.appendingPathComponent("README.md")
    let topicEdit = f.checkout.appendingPathComponent("README.md")
    try Data("default edit".utf8).write(to: protectedEdit)
    try Data("topic edit".utf8).write(to: topicEdit)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Worktree removal ran for an ineligible checkout")
        throw LogbookError.invalid("Unexpected worktree removal.")
      }
      return try native(query)
    }
    let preview = try f.preview(branch: nil, service: service, discardLocalChanges: true)
    let protected = try XCTUnwrap(preview.first { $0.kind == .worktree && $0.branch == "release" })
    let topic = try XCTUnwrap(preview.first { $0.kind == .worktree && $0.branch == "feature/finished" })
    XCTAssertFalse(protected.canSelect)
    XCTAssertTrue(protected.blockers.contains("Dirty default/base worktrees cannot be force removed."), "\(protected.blockers)")
    XCTAssertEqual(service.execute(selected: [protected], store: f.store).map(\.succeeded), [false])
    XCTAssertTrue(topic.canSelect, "\(topic.blockers)")
    XCTAssertTrue(topic.discardsLocalChanges)

    service.beforeFinalProof = { _ in
      try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/feature/finished"], at: f.repository)
    }
    let result = try XCTUnwrap(service.execute(selected: [topic], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Worktree HEAD, branch, or base changed since review.")
    XCTAssertEqual(try String(contentsOf: protectedEdit, encoding: .utf8), "default edit")
    XCTAssertEqual(try String(contentsOf: topicEdit, encoding: .utf8), "topic edit")
    XCTAssertTrue(try f.branchExists("release"))
    XCTAssertTrue(try f.branchExists())
  }

  func testForceRemovalProtectsDirtyMasterWhenReleaseIsOriginDefault() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["worktree", "add", "-b", "master", f.checkout.path], at: f.repository)
    try runGit(["update-ref", "refs/remotes/origin/release", "main"], at: f.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/release"], at: f.repository)
    let draft = f.checkout.appendingPathComponent("README.md")
    try Data("master edit".utf8).write(to: draft)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Worktree removal ran for dirty master")
        throw LogbookError.invalid("Unexpected worktree removal.")
      }
      return try native(query)
    }
    let candidate = try XCTUnwrap(f.preview(branch: "master", service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertEqual(candidate.baseReference, "refs/remotes/origin/release")
    XCTAssertFalse(candidate.canSelect)
    XCTAssertEqual(candidate.blockers, ["Dirty default/base worktrees cannot be force removed."])
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
    XCTAssertEqual(try Data(contentsOf: draft), Data("master edit".utf8))
    XCTAssertTrue(try f.branchExists("master"))
  }

  func testDiscardConsentKeepsCleanProtectedWorktreeEligibleForPlainRemoval() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["worktree", "add", "-b", "release", f.checkout.path], at: f.repository)
    try runGit(["update-ref", "refs/remotes/origin/release", "release"], at: f.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/release"], at: f.repository)
    let head = try fixtureGit(["rev-parse", "HEAD"], at: f.checkout)
    let admin = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
    try head.write(to: URL(fileURLWithPath: admin).appendingPathComponent("MERGE_HEAD"))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTAssertEqual(query.arguments, ["worktree", "remove", "--", canonicalPath(f.checkout)])
      }
      return try native(query)
    }
    let candidate = try XCTUnwrap(f.preview(branch: "release", service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertEqual(candidate.baseReference, "refs/remotes/origin/release")
    XCTAssertTrue(candidate.changedStatus.isEmpty)
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertFalse(candidate.discardsLocalChanges)
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [true])
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertTrue(try f.branchExists("release"))
  }

  func testForceRemovalRefusesDirtyProtectedWorktreePausedInInteractiveRebase() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["worktree", "add", "-b", "release", f.checkout.path], at: f.repository)
    try runGit(["commit", "--allow-empty", "-m", "First release change"], at: f.checkout)
    try runGit(["commit", "--allow-empty", "-m", "Second release change"], at: f.checkout)
    try runGit(["update-ref", "refs/remotes/origin/release", "release"], at: f.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/release"], at: f.repository)
    let releaseTip = try fixtureGit(["rev-parse", "release"], at: f.repository)
    try runGit(["-c", "sequence.editor=/usr/bin/sed -i '' '1s/^pick /edit /'", "rebase", "--interactive", "main"], at: f.checkout)
    let pausedHead = try fixtureGit(["rev-parse", "HEAD"], at: f.checkout)
    XCTAssertNotEqual(pausedHead, releaseTip)
    try runGit(["merge-base", "--is-ancestor", "HEAD", "release"], at: f.checkout)
    let admin = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
    let headName = URL(fileURLWithPath: admin).appendingPathComponent("rebase-merge/head-name")
    let draft = f.checkout.appendingPathComponent("README.md")
    try Data("paused rebase edit".utf8).write(to: draft)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Worktree removal ran during the paused rebase")
        throw LogbookError.invalid("Unexpected worktree removal.")
      }
      return try native(query)
    }
    func preview(discardLocalChanges: Bool) throws -> LocalCleanupCandidate {
      try XCTUnwrap(
        f.preview(branch: nil, service: service, discardLocalChanges: discardLocalChanges).first {
          $0.kind == .worktree && $0.path == canonicalPath(f.checkout)
        })
    }
    let ordinary = try preview(discardLocalChanges: false)
    XCTAssertFalse(ordinary.canSelect)
    XCTAssertEqual(ordinary.changedPaths, ["README.md"])
    XCTAssertEqual(
      ordinary.blockers, ["Contains modified or untracked files. Enable Discard modified and untracked files to review force removal."])
    let candidate = try preview(discardLocalChanges: true)
    XCTAssertNil(candidate.branch)
    XCTAssertEqual(candidate.baseReference, "refs/remotes/origin/release")
    XCTAssertFalse(candidate.canSelect)
    XCTAssertEqual(candidate.blockers, ["Git operation in progress."])
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
    XCTAssertEqual(try Data(contentsOf: draft), Data("paused rebase edit".utf8))
    XCTAssertEqual(try Data(contentsOf: headName), Data("refs/heads/release\n".utf8))
    XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: f.checkout), pausedHead)
    XCTAssertEqual(try fixtureGit(["rev-parse", "release"], at: f.repository), releaseTip)
  }

  func testForceRemovalRefusesGitOperationStartedAfterFreshPreview() throws {
    for startsAfterIgnoredQuery in [false, true] {
      let phase = startsAfterIgnoredQuery ? "after final ignored-file query" : "before final proof"
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let draft = f.checkout.appendingPathComponent("draft.txt")
      try Data("preserve draft".utf8).write(to: draft)
      let head = try fixtureGit(["rev-parse", "HEAD"], at: f.checkout)
      let admin = GitOutput.line(
        from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
      let marker = URL(fileURLWithPath: admin).appendingPathComponent("MERGE_HEAD")
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let reviewed = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
      XCTAssertTrue(reviewed.canSelect, "\(reviewed.blockers)")
      let enteredFinalProof = TestDateProvider(.distantPast)
      service.beforeFinalProof = { _ in
        enteredFinalProof.set(.distantFuture)
        if !startsAfterIgnoredQuery { try head.write(to: marker) }
      }
      let native = service.capture
      service.capture = { query in
        if query.arguments.starts(with: ["worktree", "remove"]) {
          XCTFail("Worktree removal ran during the late Git operation started \(phase)")
          throw LogbookError.invalid("Unexpected worktree removal.")
        }
        let output = try native(query)
        if startsAfterIgnoredQuery && enteredFinalProof() == .distantFuture
          && query.directory.url.lastPathComponent == f.checkout.lastPathComponent
          && query.arguments == ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"]
        {
          try head.write(to: marker)
        }
        return output
      }
      let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
      XCTAssertFalse(result.succeeded, phase)
      XCTAssertEqual(result.message, "Git operation in progress.", phase)
      XCTAssertEqual(try Data(contentsOf: draft), Data("preserve draft".utf8), phase)
      XCTAssertEqual(try Data(contentsOf: marker), head, phase)
      XCTAssertEqual(try fixtureGit(["rev-parse", "feature/finished"], at: f.repository), head, phase)
    }
  }

  func testForceRemovalRefusesIndexedSubmoduleIntroducedAfterFinalStatus() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let draft = f.checkout.appendingPathComponent("draft.txt")
    try Data("preserve draft".utf8).write(to: draft)
    let head = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "HEAD"], at: f.checkout), as: UTF8.self))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths, ["draft.txt"])
    let final = TestDateProvider(.distantPast)
    service.beforeFinalProof = { _ in final.set(.distantFuture) }
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Worktree removal ran after the index acquired a submodule")
        throw LogbookError.invalid("Unexpected worktree removal.")
      }
      let output = try native(query)
      if final() == .distantFuture && query.arguments.first == "status"
        && query.directory.url.lastPathComponent == f.checkout.lastPathComponent
      {
        XCTAssertEqual(output.standardOutput, Data("?? draft.txt\0".utf8))
        try runGit(["update-index", "--add", "--cacheinfo", "160000,\(head),draft.txt"], at: f.checkout)
      }
      return output
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Submodule worktrees require manual cleanup.")
    XCTAssertNotNil(try fixtureGit(["ls-files", "--stage", "-z"], at: f.checkout).range(of: Data("160000 \(head) 0\tdraft.txt\0".utf8)))
    XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "preserve draft")
    XCTAssertTrue(try f.branchExists())
  }

  func testForceRemovalFreshPreviewRefusesChangedStatusWithSamePath() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let draft = f.checkout.appendingPathComponent("draft.txt")
    try Data("preserve draft".utf8).write(to: draft)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths, ["draft.txt"])
    try runGit(["add", "draft.txt"], at: f.checkout)
    let fresh = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(fresh.canSelect, "\(fresh.blockers)")
    XCTAssertEqual(fresh.changedPaths, candidate.changedPaths)
    XCTAssertNotEqual(fresh.changedStatus, candidate.changedStatus)
    service.beforeFinalProof = { _ in
      XCTFail("Changed status reached final proof")
      throw LogbookError.invalid("Unexpected final proof.")
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "preserve draft")
  }

  func testForceRemovalFreshPreviewRefusesChangedPathsWithSameSampledStatus() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let draft = f.checkout.appendingPathComponent("draft.txt")
    let late = f.checkout.appendingPathComponent("late.txt")
    try Data("preserve draft".utf8).write(to: draft)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    XCTAssertEqual(candidate.changedPaths, ["draft.txt"])
    service.beforeFinalProof = { _ in
      XCTFail("Changed paths reached final proof")
      throw LogbookError.invalid("Unexpected final proof.")
    }
    let native = service.capture
    service.capture = { query in
      let output = try native(query)
      if query.arguments.first == "status" && query.directory.url.lastPathComponent == f.checkout.lastPathComponent {
        XCTAssertEqual(output.standardOutput, Data(candidate.changedStatus.utf8))
        try Data("preserve late file".utf8).write(to: late)
      }
      return output
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "preserve draft")
    XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "preserve late file")
  }

  func testForceRemovalRechecksCheckoutBindingBeforeItsGitQueries() throws {
    let status = ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"]
    let staged = ["diff", "--name-only", "--no-renames", "-z", "--cached", "HEAD", "--"]
    let unstaged = ["diff", "--name-only", "--no-renames", "-z", "--"]
    let untracked = ["ls-files", "--others", "--exclude-standard", "-z"]
    let indexedSubmodules = ["ls-files", "--stage", "-z"]
    let indexFlags = ["ls-files", "-v", "-z"]
    let previewPairs = [(status, staged), (staged, unstaged), (unstaged, untracked), (untracked, indexedSubmodules)]
    let finalPairs = [
      (indexFlags, status), (status, indexedSubmodules), (indexedSubmodules, staged), (staged, unstaged), (unstaged, untracked),
    ]
    let queryPairs = previewPairs.map { ($0.0, $0.1, false) } + finalPairs.map { ($0.0, $0.1, true) }
    for (precedingQuery, protectedQuery, atFinalProof) in queryPairs {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let draft = f.checkout.appendingPathComponent("draft.txt")
      try Data("preserve draft".utf8).write(to: draft)
      let marker = f.checkout.appendingPathComponent(".git")
      let replacement = Data("gitdir: \(canonicalPath(f.repository))/.git\n".utf8)
      let injected = TestDateProvider(.distantPast)
      let final = TestDateProvider(.distantPast)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let reviewed = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
      XCTAssertTrue(reviewed.canSelect, "\(reviewed.blockers)")
      service.beforeFinalProof = { _ in final.set(.distantFuture) }
      let native = service.capture
      service.capture = { query in
        if query.arguments.starts(with: ["worktree", "remove"]) {
          XCTFail("Worktree removal ran after the checkout binding changed")
          throw LogbookError.invalid("Unexpected worktree removal.")
        }
        let isLinkedCheckout = query.directory.url.lastPathComponent == f.checkout.lastPathComponent
        if isLinkedCheckout && injected() == .distantFuture {
          XCTFail(
            "Git query \(query.arguments) ran after retargeting before \(protectedQuery) during \(atFinalProof ? "final proof" : "preview")"
          )
          throw LogbookError.invalid("Unexpected Git query after checkout retarget.")
        }
        let output = try native(query)
        if isLinkedCheckout && query.arguments == precedingQuery && (!atFinalProof || final() == .distantFuture) {
          try replacement.write(to: marker, options: .atomic)
          injected.set(.distantFuture)
        }
        return output
      }
      let expected = "Worktree ancestry or Git marker changed."
      if atFinalProof {
        let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.message, expected)
      } else {
        let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
        XCTAssertFalse(candidate.canSelect)
        XCTAssertTrue(candidate.blockers.contains(expected), "\(candidate.blockers)")
        XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
      }
      XCTAssertEqual(injected(), .distantFuture, "\(precedingQuery)")
      XCTAssertEqual(try Data(contentsOf: marker), replacement)
      XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "preserve draft")
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testForceRemovalPreviewRejectsRetargetingBeforeInspectingOperationMarkers() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let draft = f.checkout.appendingPathComponent("draft.txt")
    try Data("preserve draft".utf8).write(to: draft)
    let head = try fixtureGit(["rev-parse", "HEAD"], at: f.checkout)
    let admin = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
    let operation = URL(fileURLWithPath: admin).appendingPathComponent("MERGE_HEAD")
    let marker = f.checkout.appendingPathComponent(".git")
    let replacement = Data("gitdir: \(canonicalPath(f.repository))/.git\n".utf8)
    let retargetedCheckout = TestDateProvider(.distantPast)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      let isLinkedCheckout = query.directory.url.lastPathComponent == f.checkout.lastPathComponent
      if query.arguments.starts(with: ["worktree", "remove"]) || retargetedCheckout() == .distantFuture {
        XCTFail("Git query \(query.arguments) ran after preview retargeted the checkout")
        throw LogbookError.invalid("Unexpected Git query after checkout retarget.")
      }
      let output = try native(query)
      if isLinkedCheckout && query.arguments.first == "status" {
        try replacement.write(to: marker, options: .atomic)
        try head.write(to: operation)
        retargetedCheckout.set(.distantFuture)
      }
      return output
    }
    let candidate = try XCTUnwrap(f.preview(service: service, discardLocalChanges: true).first { $0.kind == .worktree })
    XCTAssertFalse(candidate.canSelect)
    XCTAssertEqual(candidate.blockers, ["Worktree ancestry or Git marker changed."])
    XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
    XCTAssertEqual(retargetedCheckout(), .distantFuture)
    XCTAssertEqual(try Data(contentsOf: marker), replacement)
    XCTAssertEqual(try Data(contentsOf: operation), head)
    XCTAssertEqual(try Data(contentsOf: draft), Data("preserve draft".utf8))
    XCTAssertEqual(try fixtureGit(["rev-parse", "feature/finished"], at: f.repository), head)
  }

  func testForceRemovalRetainsLockedSubmoduleIndexAndNestedRepositoryGuards() throws {
    for blocker in ["locked", "submodule", "index", "nested"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("changed".utf8).write(to: f.checkout.appendingPathComponent("README.md"))
      switch blocker {
      case "locked": try runGit(["worktree", "lock", f.checkout.path], at: f.repository)
      case "submodule":
        let head = GitOutput.line(from: try XCTUnwrap(String(data: fixtureGit(["rev-parse", "HEAD"], at: f.repository), encoding: .utf8)))
        try runGit(["update-index", "--add", "--cacheinfo", "160000,\(head),submodule"], at: f.checkout)
      case "index": try runGit(["update-index", "--assume-unchanged", "README.md"], at: f.checkout)
      default: try initializeRepository(at: f.checkout.appendingPathComponent("nested"))
      }
      let service = LocalGitMaintenance(runtime: fixtureRuntime)
      let candidate = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          includeIgnoredFiles: true, discardLocalChanges: true
        ).first { $0.kind == .worktree })
      XCTAssertFalse(candidate.canSelect, blocker)
      let expected = ["locked": "locked", "submodule": "Submodule", "index": "index entries", "nested": "nested repositories"]
      XCTAssertTrue(candidate.blockers.contains { $0.contains(expected[blocker]!) }, "\(candidate.blockers)")
      XCTAssertEqual(service.execute(selected: [candidate], store: f.store).map(\.succeeded), [false])
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testReviewedCleanupRetainsMissingCheckoutFilterAndRefusesAReusedBranch() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let original = try XCTUnwrap(try f.preview().first?.head)
    try f.addCheckout()
    let otherPath = f.directory.appendingPathComponent("removed-checkout").path
    let target = CleanupTarget(
      repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: otherPath, reviewedHead: original)
    let maintenance = LocalGitMaintenance(runtime: fixtureRuntime)
    var resources = try maintenance.preview(targets: [target], items: [], workspaces: [f.workspace])
    XCTAssertEqual(resources.map(\.kind), [.branch], "An absent recorded path must not broaden cleanup to a different linked checkout.")
    XCTAssertEqual(resources.first?.head, original)
    try runGit(["worktree", "remove", f.checkout.path], at: f.repository)
    try runGit(["commit", "--allow-empty", "-m", "A newer integrated change"], at: f.repository)
    try runGit(["branch", "-f", "feature/finished", "main"], at: f.repository)
    XCTAssertTrue(try XCTUnwrap(f.preview().first).canSelect, "Ordinary cleanup would offer the new, integrated tip.")
    resources = try maintenance.preview(targets: [target], items: [], workspaces: [f.workspace])
    XCTAssertEqual(resources.count, 1)
    XCTAssertFalse(try XCTUnwrap(resources.first).canSelect)
    XCTAssertTrue(resources[0].blockers.joined().contains("reviewed branch tip changed"))
    XCTAssertTrue(try f.branchExists())
  }

  func testIgnoredArtifactsRequireConsentAndAreRemovedWithSelectedWorktree() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try Data("cache/\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
    let cache = f.checkout.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
    try Data("generated".utf8).write(to: cache.appendingPathComponent("output"))
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let target = CleanupTarget(repositoryPath: f.repository.path, branch: "feature/finished")
    let blocked = try XCTUnwrap(f.preview().first { $0.kind == .worktree })
    XCTAssertFalse(blocked.canSelect)
    XCTAssertEqual(blocked.ignoredPaths, ["cache/output"])
    let allowed = try service.preview(targets: [target], items: [], workspaces: [f.workspace], includeIgnoredFiles: true)
    XCTAssertTrue(allowed.allSatisfy(\.canSelect))
    XCTAssertEqual(service.execute(selected: allowed, store: f.store).map(\.succeeded), [true, true])
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.checkout.path))
    XCTAssertFalse(try f.branchExists())
  }

  func testIgnoredConsentStillRefusesUntrackedAndNewlyIgnoredPaths() throws {
    for changed in ["untracked.txt", "second-cache"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("cache\nsecond-cache\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
      try Data("cache".utf8).write(to: f.checkout.appendingPathComponent("cache"))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let resources = try service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: "feature/finished")], items: [], workspaces: [f.workspace],
        includeIgnoredFiles: true)
      let worktree = try XCTUnwrap(resources.first { $0.kind == .worktree })
      XCTAssertTrue(worktree.canSelect)
      service.beforeMutation = { _ in try Data("keep".utf8).write(to: f.checkout.appendingPathComponent(changed)) }
      XCTAssertEqual(service.execute(selected: [worktree], store: f.store).map(\.succeeded), [false])
      XCTAssertEqual(try String(contentsOf: f.checkout.appendingPathComponent(changed), encoding: .utf8), "keep")
    }
  }

  func testNestedIgnoredAdditionsRefuseAtBothProofs() throws {
    for late in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("cache/\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
      let nested = f.checkout.appendingPathComponent("cache/nested")
      try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
      let original = nested.appendingPathComponent("original")
      let added = nested.appendingPathComponent("added")
      try Data("first".utf8).write(to: original)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let worktree = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          includeIgnoredFiles: true
        ).first)
      XCTAssertTrue(worktree.canSelect)
      XCTAssertEqual(worktree.ignoredPaths, ["cache/nested/original"])
      let write: @Sendable (LocalCleanupCandidate) throws -> Void = { _ in try Data("second".utf8).write(to: added) }
      if late { service.beforeFinalProof = write } else { service.beforeMutation = write }
      let result = try XCTUnwrap(service.execute(selected: [worktree], store: f.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertTrue(
        result.message.contains(late ? "Ignored files changed since review" : "Local state changed or is blocked"), result.message)
      XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "first")
      XCTAssertEqual(try String(contentsOf: added, encoding: .utf8), "second")
    }
  }

  func testIgnoredNestedRepositoryCannotBeInventoriedForRemoval() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try Data("cache/\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
    let nested = f.checkout.appendingPathComponent("cache/nested\u{0600}")
    try initializeRepository(at: nested)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let worktree = try XCTUnwrap(
      service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
        includeIgnoredFiles: true
      ).first)
    XCTAssertFalse(worktree.canSelect)
    XCTAssertTrue(worktree.blockers.contains { $0.contains("could not be fully inventoried") }, "\(worktree.blockers)")
    XCTAssertEqual(service.execute(selected: [worktree], store: f.store).map(\.succeeded), [false])
    XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/main"], at: nested).isEmpty)
  }

  func testVerifiedMergedTipAllowsNonAncestorBranchAndRejectsChangedOrigin() throws {
    for changeOrigin in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
      try f.setOriginDefault()
      try f.addCheckout()
      try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
      let owner = try registerWork(
        in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path,
        pullRequestURL: "https://github.com/org/repo/pull/12")
      let ordinary = try XCTUnwrap(f.preview().first { $0.kind == .branch })
      XCTAssertFalse(ordinary.canSelect)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let evidence = CleanupMergeEvidence(item: owner, head: ordinary.head)
      let resources = try service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: owner.branch)], items: [owner], workspaces: [f.workspace],
        verifiedMerges: [evidence])
      XCTAssertTrue(resources.allSatisfy(\.canSelect), "\(resources.map(\.blockers))")
      if changeOrigin {
        service.beforeFinalProof = { candidate in
          if candidate.kind == .branch {
            try runGit(["remote", "set-url", "origin", "https://github.com/other/repo.git"], at: f.repository)
          }
        }
      }
      let results = service.execute(selected: resources, store: f.store)
      XCTAssertEqual(results.last?.succeeded, !changeOrigin)
      XCTAssertEqual(results.first?.succeeded, true)
      if changeOrigin { XCTAssertEqual(results.last?.message, "Branch integration proof changed.") }
      XCTAssertEqual(try f.branchExists(), changeOrigin)
      XCTAssertTrue(try f.store.item(id: owner.id).status.isOpen)
    }
  }

  func testRemovedOriginCannotBlockLocalAncestry() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let owner = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", pullRequestURL: "https://github.com/org/repo/pull/12")
    let head = try XCTUnwrap(f.preview().first).head
    let evidence = CleanupMergeEvidence(item: owner, head: head)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      XCTAssertNotEqual(query.arguments.first, "remote", "Local ancestry does not need the origin URL.")
      return try native(query)
    }
    let branch = try XCTUnwrap(
      service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: owner.branch)], items: [owner], workspaces: [f.workspace],
        verifiedMerges: [evidence]
      ).first)
    XCTAssertTrue(branch.canSelect)
    service.beforeFinalProof = { _ in try runGit(["remote", "remove", "origin"], at: f.repository) }
    XCTAssertEqual(service.execute(selected: [branch], store: f.store).map(\.succeeded), [true])
    XCTAssertFalse(try f.branchExists())
  }

  func testNonAncestorMergePreviewRequiresOneEffectiveOrigin() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Squashed upstream"], at: f.checkout)
    let origin = "https://github.com/org/repo.git"
    let other = "https://github.com/other/repo.git"
    try runGit(["remote", "add", "origin", origin], at: f.repository)
    try f.setOriginDefault()
    let claim = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", pullRequestURL: "https://github.com/org/repo/pull/12")
    let branch = try XCTUnwrap(f.preview().first { $0.kind == .branch })
    XCTAssertFalse(branch.canSelect)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let evidence = CleanupMergeEvidence(item: claim, head: branch.head)
    for scenario in ["conflicting", "rewritten", "unchanged"] {
      switch scenario {
      case "conflicting": try runGit(["remote", "set-url", "--add", "origin", other], at: f.repository)
      case "rewritten":
        try runGit(["remote", "set-url", "--delete", "origin", other], at: f.repository)
        try runGit(["config", "url.\(other).insteadOf", origin], at: f.repository)
      default: try runGit(["config", "--unset", "url.\(other).insteadOf"], at: f.repository)
      }
      let candidates = try service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: claim.branch)], items: [claim], workspaces: [f.workspace],
        verifiedMerges: [evidence])
      XCTAssertEqual(candidates.first { $0.kind == .branch }?.canSelect, scenario == "unchanged", scenario)
      XCTAssertEqual(candidates.first { $0.kind == .worktree }?.canSelect, true, scenario)
    }
  }

  func testMergeEvidenceCannotAuthorizeAnotherBranchTipOrRepository() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    try f.setOriginDefault()
    try f.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Not integrated locally"], at: f.checkout)
    try runGit(["branch", "feature/é", "feature/finished"], at: f.repository)
    let owner = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "feature/é", pullRequestURL: "https://github.com/org/repo/pull/12")
    let ordinary = try XCTUnwrap(f.preview(branch: owner.branch).first)
    XCTAssertFalse(ordinary.canSelect)
    let head = ordinary.head
    let independent = f.directory.appendingPathComponent("independent")
    try runGit(["clone", "--no-hardlinks", f.repository.path, independent.path], at: f.directory)
    try runGit(["remote", "set-url", "origin", "https://github.com/org/repo.git"], at: independent)
    try runGit(["branch", owner.branch, "refs/remotes/origin/" + owner.branch], at: independent)
    var foreignOwner = owner
    foreignOwner.repositoryPath = independent.path
    let maintenance = LocalGitMaintenance(runtime: fixtureRuntime)
    let link = try XCTUnwrap(GitHubPullLink(owner.pullRequestURL))
    XCTAssertEqual(try maintenance.reviewedLocalHead(item: foreignOwner, link: link, workspaces: [f.workspace]), head)
    for field in ["head", "branch", "repository", "origin"] {
      var changed = owner
      if field == "branch" { changed.branch = "feature/e\u{301}" }
      if field == "repository" { changed.repositoryPath = independent.path }
      if field == "origin" { changed.pullRequestURL = "https://github.com/other/repo/pull/12" }
      let evidence = CleanupMergeEvidence(item: changed, head: field == "head" ? String(repeating: "0", count: 40) : head)
      let resources = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: owner.branch)], items: [owner], workspaces: [f.workspace],
        verifiedMerges: [evidence])
      XCTAssertFalse(try XCTUnwrap(resources.first { $0.kind == .branch }).canSelect, field)
    }
    let allowed = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: f.repository.path, branch: owner.branch)], items: [owner], workspaces: [f.workspace],
      verifiedMerges: [CleanupMergeEvidence(item: owner, head: head)])
    XCTAssertTrue(try XCTUnwrap(allowed.first).canSelect)
  }

  func testOrdinaryCleanupOmitsAbsentResourcesAndRetainsSurvivingBranch() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let target = CleanupTarget(repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let resources = try service.preview(targets: [target], items: [], workspaces: [f.workspace])
    XCTAssertEqual(resources.map(\.kind), [.branch])
    XCTAssertTrue(try XCTUnwrap(resources.first).canSelect)
    try runGit(["branch", "-D", "feature/finished"], at: f.repository)
    XCTAssertTrue(try service.preview(targets: [target], items: [], workspaces: [f.workspace]).isEmpty)
  }

  func testRegisteredMissingCheckoutIsOmittedButBlocksBranchAndReviewedAbsentRefIsOmitted() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let head = try XCTUnwrap(f.preview().first { $0.kind == .branch }).head
    let target = CleanupTarget(
      repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path, reviewedHead: head)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    try FileManager.default.removeItem(at: f.checkout)
    let before = try service.preview(targets: [target], items: [], workspaces: [f.workspace])
    XCTAssertEqual(before.map(\.kind), [.branch])
    XCTAssertEqual(
      before.first?.blockers, ["A missing worktree is still registered to this branch. Resolve its Git registration before deletion."])
    XCTAssertEqual(service.execute(selected: before, store: f.store).map(\.succeeded), [false])
    XCTAssertTrue(try f.branchExists())

    try Data("not a checkout".utf8).write(to: f.checkout)
    let unknown = try service.preview(targets: [target], items: [], workspaces: [f.workspace])
    let unverified = try XCTUnwrap(unknown.first { $0.kind == .worktree })
    XCTAssertFalse(unverified.canSelect)
    try FileManager.default.removeItem(at: f.checkout)

    try runGit(["worktree", "prune", "--expire", "now"], at: f.repository)
    try runGit(["branch", "-d", "feature/finished"], at: f.repository)
    XCTAssertTrue(try service.preview(targets: [target], items: [], workspaces: [f.workspace]).isEmpty)
  }

  func testMissingLinkedRepositoryRetainsOnlyUnverifiedBranchDiagnostic() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let owner = try registerWork(in: f.store, repositoryPath: f.checkout.path, branch: "feature/finished", worktreePath: f.checkout.path)
    let target = CleanupTarget(repositoryPath: owner.repositoryPath, branch: owner.branch, worktreePath: owner.worktreePath)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    try FileManager.default.removeItem(at: f.checkout)
    let candidates = try service.preview(targets: [target], items: [owner], workspaces: [f.workspace])
    let diagnostic = try XCTUnwrap(candidates.first)
    XCTAssertEqual(candidates.map(\.kind), [.branch])
    XCTAssertEqual(diagnostic.repositoryPath, owner.repositoryPath)
    XCTAssertEqual(diagnostic.branch, owner.branch)
    XCTAssertNil(diagnostic.path)
    XCTAssertFalse(diagnostic.canSelect)
    XCTAssertFalse(diagnostic.ownershipIsVerified)
    XCTAssertEqual(diagnostic.owners, [owner])
    XCTAssertTrue(try f.branchExists())

    try Data("not a checkout".utf8).write(to: f.checkout)
    let unknown = try service.preview(targets: [target], items: [owner], workspaces: [f.workspace])
    XCTAssertEqual(unknown.map(\.kind), [.worktree])
    XCTAssertEqual(unknown.first?.path, owner.worktreePath)
    XCTAssertEqual(unknown.first?.canSelect, false)
  }

  func testUnavailableRepositoryOmitsAbsentCheckoutUnderIndependentStableGrant() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let second = try makeTemporaryDirectory(prefix: "SecondCleanupRoot")
    defer { try? FileManager.default.removeItem(at: second) }
    let root = try f.store.addWorkspace(path: second.path)
    let missingRepository = f.directory.appendingPathComponent("unavailable-repo")
    let missingCheckout = second.appendingPathComponent("missing-worktree")
    let item = try registerWork(
      in: f.store, repositoryPath: missingRepository.path, branch: "feature/finished", worktreePath: missingCheckout.path)
    let target = CleanupTarget(repositoryPath: item.repositoryPath, branch: item.branch, worktreePath: item.worktreePath)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    let diagnostic = try XCTUnwrap(try service.preview(targets: [target], items: [item], workspaces: [f.workspace, root]).first)
    XCTAssertEqual(diagnostic.kind, .branch)
    XCTAssertEqual(diagnostic.repositoryPath, item.repositoryPath)
    XCTAssertEqual(diagnostic.branch, item.branch)
    XCTAssertNil(diagnostic.path)
    XCTAssertFalse(diagnostic.canSelect)
    XCTAssertFalse(diagnostic.ownershipIsVerified)
    XCTAssertEqual(diagnostic.owners, [item])
    XCTAssertTrue(try f.branchExists())
  }

  func testDisappearingSecondSelectedRootCannotProveMissingWorktree() throws {
    for afterOpen in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      let second = try makeTemporaryDirectory(prefix: "SecondCleanupRoot")
      let disconnected = second.appendingPathExtension("disconnected")
      defer {
        try? FileManager.default.removeItem(at: second)
        try? FileManager.default.removeItem(at: disconnected)
      }
      let root = try f.store.addWorkspace(path: second.path)
      let checkout = second.appendingPathComponent("linked")
      try runGit(["worktree", "add", checkout.path, "feature/finished"], at: f.repository)
      try FileManager.default.removeItem(at: checkout)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let disappear: @Sendable (WorkspaceRoot) throws -> Void = { selected in
        if selected.id == root.id { try FileManager.default.moveItem(at: second, to: disconnected) }
      }
      if afterOpen {
        service.afterSelectedRootOpen = { selected, directory in
          if selected.id == root.id {
            XCTAssertEqual(directory.url.path, root.path)
            XCTAssertTrue(directory.matchesCurrentPath)
          }
          try disappear(selected)
        }
      } else {
        service.beforeSelectedRootOpen = disappear
      }
      let target = CleanupTarget(repositoryPath: f.repository.path, branch: "feature/finished")
      let candidates = try service.preview(targets: [target], items: [], workspaces: [f.workspace, root])
      XCTAssertTrue(FileManager.default.fileExists(atPath: disconnected.path))
      let blocked = try XCTUnwrap(candidates.first { $0.kind == .worktree })
      XCTAssertFalse(blocked.canSelect)
      XCTAssertTrue(blocked.blockers.contains { $0.contains("unavailable or outside authorised workspaces") }, "\(blocked.blockers)")
      let branch = try XCTUnwrap(candidates.first { $0.kind == .branch })
      XCTAssertFalse(branch.blockers.contains { $0.contains("A missing worktree") }, "\(branch.blockers)")
      XCTAssertEqual(service.execute(selected: [branch], store: f.store).map(\.succeeded), [false])
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testIntegratedBranchDeletionPreservesClaimsAndDefaultBranch() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    let candidates = try fixture.preview(branch: nil)
    let branch = try XCTUnwrap(candidates.first { $0.branch == "feature/finished" })
    XCTAssertTrue(branch.canSelect, "\(branch.blockers)")
    XCTAssertEqual(branch.owners, [owner])
    let base = try XCTUnwrap(candidates.first { $0.branch == "main" })
    XCTAssertFalse(base.canSelect)
    XCTAssertTrue(base.blockers.contains { $0.contains("Default/base") })
    let results = LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [branch], store: fixture.store)
    XCTAssertEqual(results.map(\.succeeded), [true], "\(results)")
    XCTAssertFalse(try fixture.branchExists())
    XCTAssertTrue(try fixture.branchExists("main"))
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testWorktreeAndBranchRemovalIsOrderedAndDeduplicated() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let snapshot = try fixture.store.snapshot()
    let target = CleanupTarget(repositoryPath: fixture.repository.path, branch: "feature/finished")
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [target, target], items: snapshot.items, workspaces: snapshot.workspaces)
    XCTAssertEqual(candidates.count, 2)
    XCTAssertTrue(candidates.allSatisfy(\.canSelect), "\(candidates.map(\.blockers))")
    let results = LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: candidates.reversed(), store: fixture.store)
    XCTAssertEqual(results.map(\.succeeded), [true, true], "\(results)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertFalse(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.repository.path))
  }

  func testCheckedOutBranchCannotBeDeletedWithoutRemovingWorktree() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let branch = try XCTUnwrap(try fixture.preview().first { $0.kind == .branch })
    let result = try XCTUnwrap(LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [branch], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("checked out"), result.message)
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
  }

  func testRemovingOnlyWorktreeRetainsBranchAndRecordedSession() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let owner = try registerWork(
      in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished", worktreePath: fixture.checkout.path)
    let worktree = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    XCTAssertEqual(worktree.owners, [owner])
    let results = LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [worktree], store: fixture.store)
    XCTAssertEqual(results.map(\.succeeded), [true], "\(results)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testUnmergedBranchRefusalAndCleanWorktreePreservation() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.setOriginDefault()
    try fixture.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Unmerged work"], at: fixture.checkout)
    let candidates = try fixture.preview()
    let branch = try XCTUnwrap(candidates.first { $0.kind == .branch })
    XCTAssertFalse(branch.canSelect)
    XCTAssertTrue(branch.blockers.contains { $0.contains("Contains commits not in the base") })
    let worktree = try XCTUnwrap(candidates.first { $0.kind == .worktree })
    XCTAssertTrue(worktree.canSelect, "\(worktree.blockers)")
    XCTAssertEqual(LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [branch], store: fixture.store).map(\.succeeded), [false])
    XCTAssertTrue(try fixture.branchExists())
  }

  func testModifiedUntrackedIgnoredAndSubmoduleFilesBlockWorktreeRemoval() throws {
    for file in ["README.md", "untracked.txt", "ignored.txt", ".gitmodules"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      if file == "ignored.txt" { try Data("ignored.txt\n".utf8).write(to: fixture.repository.appendingPathComponent(".git/info/exclude")) }
      let url = fixture.checkout.appendingPathComponent(file)
      try Data("Keep this work\n".utf8).write(to: url)
      let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
      XCTAssertFalse(candidate.canSelect, file)
      XCTAssertTrue(
        candidate.blockers.contains { $0.contains(file == "ignored.txt" ? "Contains ignored files" : "Contains modified or untracked") },
        "\(candidate.blockers)")
      XCTAssertEqual(
        LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
      XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Keep this work\n")
    }
  }

  func testIgnoredConsentDoesNotBypassTrackedUntrackedOrSubmoduleProtection() throws {
    for scenario in ["tracked", "untracked", "submodule"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("cache\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
      let artifact = f.checkout.appendingPathComponent("cache")
      try Data("generated".utf8).write(to: artifact)
      let filename = scenario == "tracked" ? "README.md" : scenario == "untracked" ? "local" : ".gitmodules"
      let protected = f.checkout.appendingPathComponent(filename)
      try Data("keep".utf8).write(to: protected)
      if scenario == "submodule" {
        try runGit(["add", filename], at: f.checkout)
        try runGit(["commit", "-m", "Track submodule config"], at: f.checkout)
      }
      let service = LocalGitMaintenance(runtime: fixtureRuntime)
      let worktree = try XCTUnwrap(
        service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, worktreePath: f.checkout.path)], items: [], workspaces: [f.workspace],
          includeIgnoredFiles: true
        ).first)
      let blocker = scenario == "submodule" ? "Submodule worktrees require manual cleanup." : "Contains modified or untracked files"
      XCTAssertTrue(worktree.blockers.contains { $0.contains(blocker) }, "\(worktree.blockers)")
      XCTAssertEqual(worktree.ignoredPaths, ["cache"])
      XCTAssertEqual(service.execute(selected: [worktree], store: f.store).map(\.succeeded), [false])
      XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "keep")
      XCTAssertEqual(try String(contentsOf: artifact, encoding: .utf8), "generated")
    }
  }

  func testHiddenIndexModificationsRefusePreviewAndFinalRemoval() throws {
    for flag in ["--assume-unchanged", "--skip-worktree"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let initial = try XCTUnwrap(f.preview().first { $0.kind == .worktree })
      XCTAssertTrue(initial.canSelect)
      let protected = f.checkout.appendingPathComponent("README.md")
      service.beforeFinalProof = { _ in
        try runGit(["update-index", flag, "--", "README.md"], at: f.checkout)
        try Data("hidden local work".utf8).write(to: protected)
        XCTAssertTrue(try fixtureGit(["status", "--porcelain=v1", "-z"], at: f.checkout).isEmpty)
      }
      let result = try XCTUnwrap(service.execute(selected: [initial], store: f.store).first)
      XCTAssertFalse(result.succeeded, flag)
      XCTAssertEqual(result.message, "Checkout has unverified index entries.")
      let blocked = try XCTUnwrap(f.preview().first { $0.kind == .worktree })
      XCTAssertEqual(blocked.blockers, ["Checkout has unverified index entries."])
      XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "hidden local work")
    }
  }

  func testFinalWorktreeMarkerRetargetRefusesBeforeQueriesAndRemoval() throws {
    for scenario in ["before queries", "before requested checkout proof", "after index query"] {
      let retargetBeforeQueries = scenario != "after index query"
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let replacement = f.directory.appendingPathComponent("replacement")
      try initializeRepository(at: replacement)
      let replacementHead = try fixtureGit(["rev-parse", "HEAD"], at: replacement)
      let marker = f.checkout.appendingPathComponent(".git")
      let markerContents = Data("gitdir: \(replacement.appendingPathComponent(".git").path)\n".utf8)
      let finalProof = TestDateProvider(.distantPast)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let source = scenario == "before requested checkout proof" ? f.checkout : f.repository
      let target = CleanupTarget(repositoryPath: source.path, worktreePath: f.checkout.path)
      let reviewed = try XCTUnwrap(service.preview(targets: [target], items: [], workspaces: [f.workspace]).first)
      XCTAssertTrue(reviewed.canSelect)
      let native = service.capture
      service.beforeFinalProof = { _ in
        finalProof.set(.distantFuture)
        if retargetBeforeQueries { try markerContents.write(to: marker, options: .atomic) }
      }
      service.capture = { query in
        if finalProof() == .distantFuture {
          if query.arguments.starts(with: ["worktree", "remove"])
            || (query.directory.url.lastPathComponent == f.checkout.lastPathComponent
              && (retargetBeforeQueries || (query.arguments.first == "ls-files" && query.arguments.contains("--ignored"))))
          {
            XCTFail("Final Git operation ran after the worktree marker was retargeted: \(query.arguments)")
            throw LogbookError.invalid("Unexpected Git operation on a retargeted worktree.")
          }
        }
        let result = try native(query)
        if finalProof() == .distantFuture, !retargetBeforeQueries, query.arguments == ["ls-files", "-v", "-z"] {
          try markerContents.write(to: marker, options: .atomic)
        }
        return result
      }
      let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertTrue(result.message.contains("Worktree ancestry or Git marker changed"), "\(scenario): \(result.message)")
      XCTAssertEqual(try Data(contentsOf: marker), markerContents)
      XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: replacement), replacementHead)
      XCTAssertTrue(try f.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.repository.path))
    }
  }

  func testFinalCommondirRetargetRefusesBeforeCheckoutQueriesAndRemoval() throws {
    for scenario in [
      "before final proof", "before fresh preview", "during fresh inventory", "during final main inventory", "after final index",
      "linked after final ignored inventory", "main after final ignored inventory",
    ] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let other = f.directory.appendingPathComponent("other")
      try initializeRepository(at: other)
      let otherHead = try fixtureGit(["rev-parse", "HEAD"], at: other)
      let marker = f.checkout.appendingPathComponent(".git")
      let originalMarker = try Data(contentsOf: marker)
      let adminPath = GitOutput.line(
        from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
      let commondir = URL(fileURLWithPath: adminPath).appendingPathComponent("commondir")
      let mainCommondir = f.repository.appendingPathComponent(".git/commondir")
      let changesMain = scenario == "main after final ignored inventory"
      let changedMarker = changesMain ? mainCommondir : commondir
      let untouchedMarker = changesMain ? try Data(contentsOf: commondir) : nil
      XCTAssertFalse(FileManager.default.fileExists(atPath: mainCommondir.path))
      let retargeted = Data((other.appendingPathComponent(".git").path + "\n").utf8)
      let changed = TestDateProvider(.distantPast)
      let final = TestDateProvider(.distantPast)
      let retarget: @Sendable () throws -> Void = {
        try retargeted.write(to: changedMarker)
        changed.set(.distantFuture)
      }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let candidate = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect)
      let native = service.capture
      service.beforeMutation = { _ in if scenario == "before fresh preview" { try retarget() } }
      service.beforeFinalProof = { _ in
        final.set(.distantFuture)
        if scenario == "before final proof" { try retarget() }
      }
      service.capture = { query in
        if changed() == .distantFuture,
          query.directory.url.lastPathComponent == f.checkout.lastPathComponent || query.arguments.starts(with: ["worktree", "remove"])
        {
          XCTFail("Git followed the replaced common binding: \(query.arguments)")
          throw LogbookError.invalid("Git followed a replaced common binding.")
        }
        let result = try native(query)
        if scenario == "during fresh inventory", changed() == .distantPast, final() == .distantPast,
          query.arguments == ["worktree", "list", "--porcelain", "-z"]
        {
          try retarget()
        }
        if final() == .distantFuture, changed() == .distantPast {
          switch scenario {
          case "during final main inventory"
          where query.directory.url.lastPathComponent == f.repository.lastPathComponent
            && query.arguments == ["worktree", "list", "--porcelain", "-z"]:
            try retarget()
          case "after final index" where query.arguments == ["ls-files", "-v", "-z"]: try retarget()
          case "main after final ignored inventory", "linked after final ignored inventory":
            if query.arguments == ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"] { try retarget() }
          default: break
          }
        }
        return result
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
      XCTAssertFalse(result.succeeded, scenario)
      let expected =
        scenario == "during fresh inventory"
        ? "Local state changed or is blocked; reopen Clean Up to review it." : "Worktree Git commondir binding changed."
      XCTAssertEqual(result.message, expected, scenario)
      XCTAssertEqual(try Data(contentsOf: marker), originalMarker)
      XCTAssertEqual(try Data(contentsOf: changedMarker), retargeted)
      if let untouchedMarker {
        XCTAssertEqual(try Data(contentsOf: commondir), untouchedMarker)
        try FileManager.default.removeItem(at: mainCommondir)
      }
      XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: other), otherHead)
      XCTAssertTrue(try f.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
    }
  }

  func testLinkedGitCommondirSymlinkIsRefusedBeforeCheckoutQueries() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let admin = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
    let commondir = URL(fileURLWithPath: admin).appendingPathComponent("commondir")
    let moved = URL(fileURLWithPath: admin).appendingPathComponent("commondir-storage")
    try FileManager.default.moveItem(at: commondir, to: moved)
    try FileManager.default.createSymbolicLink(at: commondir, withDestinationURL: moved)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.directory.url.lastPathComponent == f.checkout.lastPathComponent {
        XCTFail("Checkout inspection followed a symlinked commondir: \(query.arguments)")
        throw LogbookError.invalid("Unexpected Git query on linked checkout.")
      }
      return try native(query)
    }
    let candidate = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertFalse(candidate.canSelect)
    XCTAssertFalse(candidate.blockers.isEmpty)
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
  }

  func testFreshLinkedProofRechecksRetainedCommondirAfterInspectingGitMarker() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let marker = f.checkout.appendingPathComponent(".git")
    let markerBytes = try Data(contentsOf: marker)
    let markerInformation = try XCTUnwrap(OwnedDirectory.open(path: f.checkout.path).information(named: ".git"))
    let adminQuery = ["rev-parse", "--absolute-git-dir"]
    let commonQuery = ["rev-parse", "--path-format=absolute", "--git-common-dir"]
    let admin = try fixtureGit(adminQuery, at: f.checkout)
    let common = try fixtureGit(commonQuery, at: f.checkout)
    let commondir = URL(fileURLWithPath: GitOutput.line(from: String(decoding: admin, as: UTF8.self))).appendingPathComponent("commondir")
    XCTAssertNotEqual(try Data(contentsOf: commondir), common)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let reviewed = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertTrue(reviewed.canSelect)

    let rewritten = TestDateProvider(.distantPast)
    service.inspectGitPathFile = { descriptor, information in
      let status = Darwin.fstat(descriptor, information)
      guard status == 0, information.pointee.st_dev == markerInformation.st_dev, information.pointee.st_ino == markerInformation.st_ino,
        rewritten() == .distantPast
      else { return status }
      do {
        try common.write(to: commondir, options: .atomic)
        rewritten.set(.distantFuture)
        return status
      } catch {
        XCTFail("Could not rewrite the disposable commondir: \(error)")
        errno = EIO
        return -1
      }
    }
    let native = service.capture
    service.capture = { query in
      if query.directory.url.lastPathComponent == f.checkout.lastPathComponent || query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Git ran after the retained marker changed: \(query.arguments)")
        throw LogbookError.invalid("Unexpected Git operation after equivalent commondir rewrite.")
      }
      return try native(query)
    }
    let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertEqual(rewritten(), .distantFuture)
    XCTAssertEqual(try Data(contentsOf: marker), markerBytes)
    XCTAssertEqual(try Data(contentsOf: commondir), common)
    XCTAssertEqual(try fixtureGit(adminQuery, at: f.checkout), admin)
    XCTAssertEqual(try fixtureGit(commonQuery, at: f.checkout), common)
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
  }

  func testIntermediateGitPathAliasIsRefusedBeforeCheckoutQueriesAndRemoval() throws {
    for markerName in [".git", "commondir"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let admin = GitOutput.line(
        from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
      let marker = markerName == ".git" ? f.checkout.appendingPathComponent(".git") : URL(fileURLWithPath: admin + "/commondir")
      let main = f.repository.appendingPathComponent(".git")
      let relativeAdmin = "/repo/.git/worktrees/linked"
      let relativeCommon = "/repo/.git"
      let pivot = f.directory.appendingPathComponent("pivot")
      try FileManager.default.createDirectory(at: pivot, withIntermediateDirectories: false)
      let markerContents = Data(
        (markerName == ".git" ? "gitdir: ../pivot/.." + relativeAdmin + "\n" : "../../../../pivot/.." + relativeCommon + "\n").utf8)
      try markerContents.write(to: marker)

      let otherRoot = f.directory.appendingPathComponent("other")
      let otherPivot = otherRoot.appendingPathComponent("pivot")
      try FileManager.default.createDirectory(at: otherPivot, withIntermediateDirectories: true)
      let otherRepo = otherRoot.appendingPathComponent("repo")
      try initializeRepository(at: otherRepo)
      let otherCheckout = otherRoot.appendingPathComponent("linked")
      try runGit(["worktree", "add", "-b", "other-topic", otherCheckout.path], at: otherRepo)
      let otherHead = try fixtureGit(["rev-parse", "HEAD"], at: otherCheckout)
      let mainHead = try fixtureGit(["rev-parse", "HEAD"], at: f.repository)
      let query = markerName == ".git" ? ["rev-parse", "--absolute-git-dir"] : ["rev-parse", "--path-format=absolute", "--git-common-dir"]
      let originalDestination = markerName == ".git" ? admin : canonicalPath(main)
      XCTAssertEqual(try fixtureGit(query, at: f.checkout), Data((originalDestination + "\n").utf8))

      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let reviewed = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
      XCTAssertTrue(reviewed.canSelect, "\(markerName): \(reviewed.blockers)")
      try FileManager.default.moveItem(at: pivot, to: f.directory.appendingPathComponent("original-pivot"))
      try FileManager.default.createSymbolicLink(at: pivot, withDestinationURL: otherPivot)
      XCTAssertEqual(try fixtureGit(query, at: f.checkout), try fixtureGit(query, at: otherCheckout))

      let native = service.capture
      service.capture = { query in
        if query.directory.url.lastPathComponent == f.checkout.lastPathComponent || query.arguments.starts(with: ["worktree", "remove"]) {
          XCTFail("\(markerName) admitted an aliased Git operation: \(query.arguments)")
          throw LogbookError.invalid("Unexpected Git operation after administrative alias replacement.")
        }
        return try native(query)
      }
      let blocked = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
      XCTAssertFalse(blocked.canSelect)
      XCTAssertTrue(blocked.blockers.contains { $0.contains("Open child directory pivot") }, "\(blocked.blockers)")
      let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertEqual(
        result.message,
        markerName == ".git"
          ? "Local paths changed since review; reopen Clean Up to inspect them." : "Worktree ancestry or Git marker changed.")
      XCTAssertEqual(try Data(contentsOf: marker), markerContents)
      XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: f.repository), mainHead)
      XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: otherCheckout), otherHead)
      XCTAssertTrue(try f.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
    }
  }

  func testGitAdministrationCannotLeaveTheSelectedRootOrReenterIt() throws {
    for markerName in [".git", "commondir"] {
      let f = try MaintenanceFixture(workspaceSubdirectory: "selected")
      defer { f.clean() }
      try f.addCheckout()
      let administrativePath = "repo/.git/worktrees/linked"
      let suffix = markerName == ".git" ? administrativePath : "repo/.git"
      let marker =
        markerName == ".git"
        ? f.checkout.appendingPathComponent(".git") : f.directory.appendingPathComponent("selected/\(administrativePath)/commondir")
      let query = markerName == ".git" ? ["rev-parse", "--absolute-git-dir"] : ["rev-parse", "--path-format=absolute", "--git-common-dir"]
      let nativeDestination = try fixtureGit(query, at: f.checkout)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let reviewed = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
      XCTAssertTrue(reviewed.canSelect)
      let native = service.capture
      service.capture = { query in
        if query.directory.url.lastPathComponent == f.checkout.lastPathComponent || query.arguments.starts(with: ["worktree", "remove"]) {
          XCTFail("Git ran after crossing the selected root: \(query.arguments)")
          throw LogbookError.invalid("Unexpected Git operation after crossing the selected root.")
        }
        return try native(query)
      }
      let outside = f.workspace.path + "/" + suffix + String(repeating: "/..", count: suffix.split(separator: "/").count + 1)
      for path in [outside, outside + "/selected/" + suffix] {
        let contents = Data(((markerName == ".git" ? "gitdir: " : "") + path + "\n").utf8)
        try contents.write(to: marker)
        if path != outside { XCTAssertEqual(try fixtureGit(query, at: f.checkout), nativeDestination) }
        let blocked = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
        XCTAssertFalse(blocked.canSelect)
        XCTAssertEqual(blocked.blockers, ["Directory is outside the opened root: \(path)"])
        let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(try Data(contentsOf: marker), contents)
        XCTAssertTrue(try f.branchExists())
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
      }
    }
  }

  func testGitAdministrationRefusesExcessRetainedDirectoriesBeforeCheckoutQueries() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try FileManager.default.createDirectory(at: f.directory.appendingPathComponent("pivot"), withIntermediateDirectories: false)
    let marker = f.checkout.appendingPathComponent(".git")
    let suffix = "repo/.git/worktrees/linked"
    try Data("gitdir: ../pivot/../\(suffix)\n".utf8).write(to: marker)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let reviewed = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertTrue(reviewed.canSelect)
    let native = service.capture
    service.capture = { query in
      if query.directory.url.lastPathComponent == f.checkout.lastPathComponent || query.arguments.starts(with: ["worktree", "remove"]) {
        XCTFail("Git ran after the administration directory proof exceeded its bound: \(query.arguments)")
        throw LogbookError.invalid("Unexpected Git operation after retaining excess directories.")
      }
      return try native(query)
    }
    // The root, linked checkout and 254 pivot opens fill the proof before the next open.
    let fullProof = String(repeating: "pivot/../", count: 254)
    for path in [fullProof + "pivot/../" + suffix, fullProof + "missing/" + suffix] {
      let markerContents = Data("gitdir: ../\(path)\n".utf8)
      try markerContents.write(to: marker)
      let blocked = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
      XCTAssertFalse(blocked.canSelect)
      XCTAssertEqual(blocked.blockers, ["Git administration directory proof exceeded its resource limit."])
      let result = try XCTUnwrap(service.execute(selected: [reviewed], store: f.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertEqual(try Data(contentsOf: marker), markerContents)
      XCTAssertTrue(try f.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
    }
  }

  func testGitAdministrationRequiresByteExactSelectedRootComponents() throws {
    let f = try MaintenanceFixture(workspaceSubdirectory: "café")
    defer { f.clean() }
    try f.addCheckout()
    let root = f.workspace.path
    let decomposed = root.decomposedStringWithCanonicalMapping
    let otherSpelling = root.utf8.elementsEqual(decomposed.utf8) ? root.precomposedStringWithCanonicalMapping : decomposed
    XCTAssertEqual(otherSpelling, root)
    XCTAssertNotEqual(Data(otherSpelling.utf8), Data(root.utf8))
    let components = ["repo", ".git", "worktrees", "linked"]
    let suffix = "/" + components.joined(separator: "/")
    let exactPath = root + suffix
    let otherPath = otherSpelling + suffix
    XCTAssertEqual(OwnedDirectory.componentsAfterRootPrefix(exactPath, root: root).map(Array.init), components)
    XCTAssertNil(OwnedDirectory.componentsAfterRootPrefix(otherPath, root: root))

    let marker = f.checkout.appendingPathComponent(".git")
    try Data("gitdir: \(exactPath)\n".utf8).write(to: marker)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let accepted = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertTrue(accepted.canSelect, "\(accepted.blockers)")

    try Data("gitdir: \(otherPath)\n".utf8).write(to: marker)
    let native = service.capture
    service.capture = { query in
      if query.directory.url.lastPathComponent == f.checkout.lastPathComponent {
        XCTFail("Git ran with a byte-distinct administration root: \(query.arguments)")
        throw LogbookError.invalid("Unexpected Git operation outside the selected root spelling.")
      }
      return try native(query)
    }
    let blocked = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertFalse(blocked.canSelect)
    XCTAssertEqual(blocked.blockers, ["No authorised workspace root."])
  }

  func testGitAdministrationPrefersBroaderSelectedRootAcrossFixedAliases() throws {
    let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(
      "LocalMaintenance-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let checkout = directory.appendingPathComponent("linked")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", "feature/finished", checkout.path], at: repository)
    let broad = WorkspaceRoot(id: "broad", path: directory.path, name: "Broad", addedAt: fixtureRuntime.now())
    let narrow = WorkspaceRoot(
      id: "narrow", path: "/tmp/\(directory.lastPathComponent)/repo", name: "Narrow", addedAt: fixtureRuntime.now())
    XCTAssertTrue(broad.hasStablePath)
    XCTAssertTrue(narrow.hasStablePath)
    XCTAssertLessThan(narrow.path.utf8.count, broad.path.utf8.count)
    let administration = repository.appendingPathComponent(".git/worktrees/linked")
    let marker = checkout.appendingPathComponent(".git")
    // `..` steps above the narrower grant while staying within the broader grant.
    try Data("gitdir: \(narrow.path)/../repo/.git/worktrees/linked\n".utf8).write(to: marker)
    XCTAssertEqual(try fixtureGit(["rev-parse", "--absolute-git-dir"], at: checkout), Data((canonicalPath(administration) + "\n").utf8))
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: repository.path, branch: "feature/finished")], items: [], workspaces: [narrow, broad])
    let candidate = try XCTUnwrap(candidates.first { $0.kind == .worktree })
    XCTAssertEqual(candidate.path, canonicalPath(checkout))
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
  }

  func testGitPathFilesAcceptAbsoluteSeparatorsAndDotComponentsAcrossSelectedRoot() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let root = URL(fileURLWithPath: f.workspace.path)
    let base = root.deletingLastPathComponent().path + "//./" + root.lastPathComponent + "//.//"
    let commonDirectory = root.appendingPathComponent("repo/.git")
    let administration = commonDirectory.appendingPathComponent("worktrees/linked")
    let gitMarker = f.checkout.appendingPathComponent(".git")
    let commonMarker = administration.appendingPathComponent("commondir")
    let originalGitMarker = try Data(contentsOf: gitMarker)
    for markerName in [".git", "commondir"] {
      if markerName == ".git" {
        try Data("gitdir: \(base)repo//./.git/worktrees//./linked\n".utf8).write(to: gitMarker)
      } else {
        try originalGitMarker.write(to: gitMarker)
        try Data("\(base)repo//./.git\n".utf8).write(to: commonMarker)
      }
      XCTAssertEqual(
        try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), Data((canonicalPath(administration) + "\n").utf8))
      XCTAssertEqual(
        try fixtureGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: f.checkout),
        Data((canonicalPath(commonDirectory) + "\n").utf8))
      let candidate = try XCTUnwrap(f.preview().first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect, "\(markerName): \(candidate.blockers)")
      XCTAssertEqual(candidate.path, canonicalPath(f.checkout))
    }
  }

  func testGitPathFilesPreserveTrailingSpacesInNativeDestinations() throws {
    for markerName in [".git", "commondir"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      let common = f.repository.appendingPathComponent(".git")
      var administration = common.appendingPathComponent("worktrees/linked")
      var commonDirectory = common
      var repository = f.repository
      if markerName == ".git" {
        administration = common.appendingPathComponent("worktrees/linked ")
        try FileManager.default.moveItem(at: common.appendingPathComponent("worktrees/linked"), to: administration)
      } else {
        commonDirectory = f.directory.appendingPathComponent("git administration ")
        try FileManager.default.moveItem(at: common, to: commonDirectory)
        // Git reports an administration path without the /.git suffix as the main worktree.
        repository = commonDirectory
        try Data("gitdir: ./\n".utf8).write(to: repository.appendingPathComponent(".git"))
        administration = commonDirectory.appendingPathComponent("worktrees/linked")
        try Data((canonicalPath(commonDirectory) + "\n").utf8).write(to: administration.appendingPathComponent("commondir"))
      }
      try Data("gitdir: \(canonicalPath(administration))\n".utf8).write(to: f.checkout.appendingPathComponent(".git"))
      XCTAssertEqual(
        try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), Data((canonicalPath(administration) + "\n").utf8))
      XCTAssertEqual(
        try fixtureGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: f.checkout),
        Data((canonicalPath(commonDirectory) + "\n").utf8))
      let snapshot = try f.store.snapshot()
      let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: repository.path, branch: "feature/finished")], items: snapshot.items,
        workspaces: snapshot.workspaces)
      let candidate = try XCTUnwrap(candidates.first { $0.kind == .worktree }, "\(markerName): \(candidates.flatMap(\.blockers))")
      XCTAssertTrue(candidate.canSelect, "\(markerName): \(candidate.blockers)")
      XCTAssertEqual(candidate.path, canonicalPath(f.checkout))
    }
  }

  func testGitPathFilesUseNativeTerminatorsAndPreserveInteriorPathBytes() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let suffix = "repo/.git/worktrees/linked"
    let admin = f.directory.appendingPathComponent(suffix)
    let marker = f.checkout.appendingPathComponent(".git")
    let commonMarker = admin.appendingPathComponent("commondir")
    let literal = "literal \r\n directory "
    try FileManager.default.createDirectory(at: f.directory.appendingPathComponent(literal), withIntermediateDirectories: false)
    let base = macOSRootAlias(f.directory.path)
    let hasFixedAlias = ["/private/tmp/", "/private/var/", "/private/etc/"].contains { base.hasPrefix($0) }
    let fixedAliasPath = hasFixedAlias ? String(base.dropFirst("/private".count)) : base
    for terminator in ["\n", "\r\n", "", "\r\n\r\r"] {
      try Data("gitdir: \(fixedAliasPath)/\(literal)/../\(suffix)\(terminator)".utf8).write(to: marker)
      try Data("../../../../\(literal)/../repo/.git\(terminator)".utf8).write(to: commonMarker)
      XCTAssertEqual(try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), Data((canonicalPath(admin) + "\n").utf8))
      XCTAssertEqual(
        try fixtureGit(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: f.checkout),
        Data((canonicalPath(f.repository.appendingPathComponent(".git")) + "\n").utf8))
      let candidate = try XCTUnwrap(f.preview().first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect, "\(terminator.debugDescription): \(candidate.blockers)")
    }
  }

  func testGitPathFileStatFailurePreservesPOSIXContextBeforeGit() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    let item = try registerWork(in: f.store, repositoryPath: f.checkout.path, branch: "feature/finished")
    let link = try XCTUnwrap(GitHubPullLink("https://github.com/org/repo/pull/1"))
    let checkout = f.workspace.path + "/linked"
    let administration = f.workspace.path + "/repo/.git/worktrees/linked"
    for (failureIndex, (name, path)) in [(".git", checkout), ("commondir", administration)].enumerated() {
      let inspections = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.inspectGitPathFile = { descriptor, information in
        XCTAssertEqual(Darwin.fstat(descriptor, information), 0)
        XCTAssertEqual(information.pointee.st_mode & S_IFMT, S_IFREG)
        let inspected = inspections()
        inspections.set(inspected.addingTimeInterval(1))
        guard inspected.timeIntervalSince1970 == Double(failureIndex) else { return 0 }
        errno = EIO
        return -1
      }
      service.capture = { query in
        XCTFail("Git ran after path-file metadata inspection failed: \(query.arguments)")
        throw LogbookError.invalid("Unexpected Git operation.")
      }
      XCTAssertThrowsError(try service.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace])) { error in
        let native = error as NSError
        XCTAssertEqual(native.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(native.code, Int(EIO))
        XCTAssertTrue(native.localizedDescription.contains("Inspect opened Git path file \(name) in \(path)"), native.localizedDescription)
        let cause = native.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(cause?.code, Int(EIO))
      }
      XCTAssertEqual(inspections().timeIntervalSince1970, Double(failureIndex + 1))
    }
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path))
  }

  func testIgnoredFileCreatedDuringFinalIndexQueryRefusesWithOrWithoutConsent() throws {
    for consent in [false, true] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try Data("late-cache\n".utf8).write(to: f.repository.appendingPathComponent(".git/info/exclude"))
      let late = f.checkout.appendingPathComponent("late-cache")
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let candidate = try XCTUnwrap(
        try service.preview(
          targets: [CleanupTarget(repositoryPath: f.repository.path, branch: "feature/finished")], items: [], workspaces: [f.workspace],
          includeIgnoredFiles: consent
        ).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect)
      XCTAssertTrue(candidate.ignoredPaths.isEmpty)
      let final = TestDateProvider(.distantPast)
      let native = service.capture
      service.beforeFinalProof = { _ in final.set(.distantFuture) }
      service.capture = { query in
        let result = try native(query)
        if final() == .distantFuture, query.arguments == ["ls-files", "-v", "-z"] { try Data("late ignored file".utf8).write(to: late) }
        return result
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: f.store).first)
      XCTAssertFalse(result.succeeded, "ignored consent: \(consent)")
      XCTAssertEqual(result.message, "Ignored files changed since review; reopen Clean Up to inspect them.")
      XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "late ignored file")
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testLateOrdinaryDirtyFileIsRefusedByPlainNativeWorktreeRemove() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments.starts(with: ["worktree", "remove"]) {
        XCTAssertEqual(query.arguments, ["worktree", "remove", "--", canonicalPath(f.checkout)])
      }
      return try native(query)
    }
    let worktree = try XCTUnwrap(f.preview(service: service).first { $0.kind == .worktree })
    XCTAssertTrue(worktree.canSelect)
    let protected = f.checkout.appendingPathComponent("README.md")
    service.beforeFinalProof = { _ in try Data("late ordinary work".utf8).write(to: protected) }
    let result = try XCTUnwrap(service.execute(selected: [worktree], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("Git worktree failed"), result.message)
    XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "late ordinary work")
  }

  func testLockedWorktreeBlocksSelection() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    try runGit(["worktree", "lock", fixture.checkout.path], at: fixture.repository)
    let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    XCTAssertFalse(candidate.canSelect)
    XCTAssertTrue(candidate.blockers.contains("Worktree is locked."))
  }

  func testGrantRevocationAfterPreviewRefusesMutation() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let candidate = try XCTUnwrap(try fixture.preview().first)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { _ in try fixture.store.removeWorkspace(id: fixture.workspace.id) }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("changed or is blocked"), result.message)
    XCTAssertTrue(try fixture.branchExists())
  }

  func testNewOwnerAfterPreviewRefusesMutation() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let candidate = try XCTUnwrap(try fixture.preview().first)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { _ in
      _ = try registerWork(in: fixture.store, sessionID: "new-owner", repositoryPath: fixture.repository.path, branch: "feature/finished")
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("changed or is blocked"), result.message)
    XCTAssertTrue(try fixture.branchExists())
  }

  func testDirtyFileCreatedAfterPreviewIsPreserved() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    let file = fixture.checkout.appendingPathComponent("new.txt")
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { _ in try Data("New work".utf8).write(to: file) }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("changed or is blocked"), result.message)
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "New work")
  }

  func testConcurrentBranchTipChangeIsRefusedByCompareAndDelete() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let candidate = try XCTUnwrap(try fixture.preview().first)
    let next = GitOutput.line(
      from: String(
        decoding: try fixtureGit(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Concurrent tip"], at: fixture.repository),
        as: UTF8.self))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let nativeCapture = service.capture
    service.capture = { query in
      if query.arguments.first == "update-ref" { try runGit(["update-ref", "refs/heads/feature/finished", next], at: fixture.repository) }
      return try nativeCapture(query)
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("update-ref failed"), result.message)
    XCTAssertEqual(
      GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "feature/finished"], at: fixture.repository), as: UTF8.self)), next
    )
  }

  func testOutsideWorkspaceIsBlockedWithoutGitQueries() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.capture = { _ in
      XCTFail("Unselected path must not issue Git queries");
      throw LogbookError.invalid("Unexpected query")
    }
    let candidates = try service.preview(targets: [CleanupTarget(repositoryPath: fixture.repository.path)], items: [], workspaces: [])
    XCTAssertEqual(candidates.count, 1)
    XCTAssertFalse(candidates[0].canSelect)
    XCTAssertTrue(candidates[0].blockers[0].contains("outside authorised workspaces"))
  }

  func testAssociationDistinguishesMainLinkedUnselectedAndMissingCheckout() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let main = try registerWork(in: fixture.store, sessionID: "main", repositoryPath: fixture.repository.path, branch: "main")
    let feature = try registerWork(
      in: fixture.store, sessionID: "feature", repositoryPath: fixture.repository.path, branch: "feature/finished")
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    var associations = service.associations(items: [main, feature], workspaces: [fixture.workspace])
    XCTAssertEqual(associations[main.id], .mainCheckout(canonicalPath(fixture.repository)))
    XCTAssertEqual(associations[feature.id], .notCheckedOut)
    XCTAssertEqual(service.associations(items: [feature], workspaces: [])[feature.id], .unknown)
    try fixture.addCheckout()
    associations = service.associations(items: [feature], workspaces: [fixture.workspace])
    XCTAssertEqual(associations[feature.id], .worktree([canonicalPath(fixture.checkout)]))
    let recorded = try registerWork(
      in: fixture.store, sessionID: "recorded", repositoryPath: fixture.repository.path, branch: "feature/finished",
      worktreePath: fixture.checkout.path)
    let expected = CheckoutAssociation.worktree([try XCTUnwrap(recorded.worktreePath)])
    XCTAssertEqual(service.associations(items: [recorded], workspaces: [fixture.workspace])[recorded.id], expected)
    let admin = GitOutput.line(
      from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: fixture.checkout), as: UTF8.self))
    let commondir = URL(fileURLWithPath: admin).appendingPathComponent("commondir")
    let originalCommon = try Data(contentsOf: commondir)
    let marker = fixture.checkout.appendingPathComponent(".git")
    let originalMarker = try Data(contentsOf: marker)
    let other = fixture.directory.appendingPathComponent("other")
    try initializeRepository(at: other)
    let otherHead = try fixtureGit(["rev-parse", "HEAD"], at: other)
    let retargeted = Data((other.appendingPathComponent(".git").path + "\n").utf8)
    let gitDirQueries = TestDateProvider(Date(timeIntervalSince1970: 0))
    var changing = service
    let native = service.capture
    changing.capture = { query in
      let result = try native(query)
      if query.directory.url.lastPathComponent == fixture.checkout.lastPathComponent,
        query.arguments == ["rev-parse", "--absolute-git-dir"]
      {
        gitDirQueries.set(gitDirQueries().addingTimeInterval(1))
        if gitDirQueries().timeIntervalSince1970 == 2 { try retargeted.write(to: commondir) }
      }
      return result
    }
    XCTAssertEqual(changing.associations(items: [recorded], workspaces: [fixture.workspace])[recorded.id], .unknown)
    XCTAssertEqual(gitDirQueries().timeIntervalSince1970, 2)
    XCTAssertEqual(try Data(contentsOf: marker), originalMarker)
    XCTAssertEqual(try Data(contentsOf: commondir), retargeted)
    XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: other), otherHead)
    XCTAssertTrue(try fixture.branchExists())
    try originalCommon.write(to: commondir)
    try runGit(["worktree", "remove", fixture.checkout.path], at: fixture.repository)
    XCTAssertEqual(
      service.associations(items: [recorded], workspaces: [fixture.workspace])[recorded.id],
      .missingWorktree(try XCTUnwrap(recorded.worktreePath)))
  }

  func testStrictInventoryParserPreservesLiteralUnicodeAndRejectsPartialRecords() throws {
    let head = String(repeating: "a", count: 40)
    let path = "/tmp/\u{301}checkout\u{2028}name"
    let branch = "\u{301}branch\u{2028}name"
    let valid = "worktree \(path)\0HEAD \(head)\0branch refs/heads/\(branch)\0\0"
    let record = try XCTUnwrap(try LocalGitMaintenance.parseWorktrees(valid).first)
    XCTAssertEqual(Data(record.path.utf8), Data(path.utf8))
    XCTAssertEqual(record.branch.map { Data($0.utf8) }, Data(branch.utf8))
    for invalid in [
      "", "worktree /tmp/x\0", valid + valid, "worktree /tmp/x\0HEAD \(head)\0branch refs/tags/x\0\0",
      "worktree /tmp/x\0HEAD bad\0detached\0\0",
    ] {
      XCTAssertThrowsError(try LocalGitMaintenance.parseWorktrees(invalid)) { error in
        XCTAssertTrue(error.localizedDescription.contains("inventory"), error.localizedDescription)
      }
    }
    XCTAssertEqual(
      Set([CleanupTarget(repositoryPath: path, branch: "é"), CleanupTarget(repositoryPath: path, branch: "e\u{301}")]).count, 2)
  }

  func testDetachedCheckoutRequiresPreservedCommitsAndOmitsMissingFolder() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
    var candidate = try XCTUnwrap(try fixture.preview(branch: nil).first { $0.kind == .worktree })
    XCTAssertTrue(candidate.canSelect, "\(candidate.blockers)")
    try runGit(["commit", "--allow-empty", "-m", "Detached unpreserved work"], at: fixture.checkout)
    candidate = try XCTUnwrap(try fixture.preview(branch: nil).first { $0.kind == .worktree })
    XCTAssertFalse(candidate.canSelect)
    XCTAssertTrue(candidate.blockers.contains("Detached commits are not in the base."))
    try FileManager.default.removeItem(at: fixture.checkout)
    XCTAssertFalse(try fixture.preview(branch: nil).contains { $0.kind == .worktree })
  }

  func testExternalWorktreeIsBlockedWhileSelectedBranchMetadataRemainsAvailable() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let selected = try fixture.store.addWorkspace(path: fixture.repository.path)
    try fixture.store.removeWorkspace(id: fixture.workspace.id)
    let candidates = try fixture.preview()
    let worktree = try XCTUnwrap(candidates.first { $0.kind == .worktree })
    XCTAssertFalse(worktree.canSelect)
    XCTAssertTrue(worktree.blockers.contains { $0.contains("outside authorised workspaces") })
    let claim = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    XCTAssertEqual(LocalGitMaintenance(runtime: fixtureRuntime).associations(items: [claim], workspaces: [selected])[claim.id], .unknown)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
  }

  func testIncompleteInventoryNeverClaimsNoCheckout() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let claim = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let nativeCapture = service.capture
    service.capture = { query in
      if query.arguments.first == "worktree" { return SubprocessOutput(status: 0, standardOutput: Data(), standardError: Data()) }
      return try nativeCapture(query)
    }
    XCTAssertEqual(service.associations(items: [claim], workspaces: [fixture.workspace])[claim.id], .unknown)
    let candidate = try XCTUnwrap(try fixture.preview(service: service).first)
    XCTAssertFalse(candidate.canSelect)
    XCTAssertTrue(candidate.blockers[0].contains("inventory"))
  }

  func testSymlinkedGitMarkerIsRejectedBeforeQueries() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let marker = fixture.repository.appendingPathComponent(".git")
    let moved = fixture.directory.appendingPathComponent("administration")
    try FileManager.default.moveItem(at: marker, to: moved)
    try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: moved)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.capture = { _ in
      XCTFail("Symlinked marker must not reach Git");
      throw LogbookError.invalid("Unexpected query")
    }
    let candidate = try XCTUnwrap(try fixture.preview(service: service).first)
    XCTAssertFalse(candidate.canSelect)
    XCTAssertTrue(candidate.blockers[0].contains("symlinked .git marker"))
  }

  func testChangedMarkerDoesNotPublishEarlierSelectableCandidates() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let nativeCapture = service.capture
    service.capture = { query in
      let output = try nativeCapture(query)
      if query.arguments.first == "merge-base" {
        try FileManager.default.setAttributes(
          [.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: fixture.repository.appendingPathComponent(".git").path)
      }
      return output
    }
    let candidates = try fixture.preview(service: service)
    XCTAssertEqual(candidates.count, 1)
    XCTAssertFalse(candidates[0].canSelect)
    XCTAssertTrue(candidates[0].blockers[0].contains("ancestry changed"))
  }

  func testPartialCleanupFailureStillReportsIndependentBranchSuccess() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    try runGit(["branch", "feature/other"], at: fixture.repository)
    let candidates = try fixture.preview(branch: nil).filter { $0.kind == .worktree || $0.branch == "feature/other" }
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { candidate in
      if candidate.kind == .worktree { try runGit(["worktree", "lock", fixture.checkout.path], at: fixture.repository) }
    }
    let results = service.execute(selected: candidates, store: fixture.store)
    XCTAssertEqual(results.map(\.succeeded), [false, true], "\(results)")
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertFalse(try fixture.branchExists("feature/other"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
  }

  func testIdenticalRepositoryAndWorktreeReplacementsAfterPreviewArePreserved() throws {
    for kind in [LocalCleanupCandidate.Kind.branch, .worktree] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      if kind == .worktree { try fixture.addCheckout() }
      let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == kind })
      let target = kind == .branch ? fixture.repository : fixture.checkout
      let moved = fixture.directory.appendingPathComponent("moved")
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.beforeMutation = { _ in
        try FileManager.default.moveItem(at: target, to: moved)
        try FileManager.default.copyItem(at: moved, to: target)
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertTrue(result.message.contains("Local paths changed since review"), result.message)
      XCTAssertTrue(try fixture.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }
  }
}
