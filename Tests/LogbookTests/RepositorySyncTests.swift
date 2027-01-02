import Foundation
import XCTest

@testable import LogbookCore

/// `app` and `other` are two clones of the repository `server`.
final class RepositorySyncTests: XCTestCase {
  private var fixture: ReaderFixture!
  private var other: URL { fixture.root.appendingPathComponent("other") }
  private var server: URL { fixture.root.appendingPathComponent("server.git") }
  private var writer: RepositoryWriter { RepositoryWriter(runtime: fixtureRuntime) }
  private var place: (path: String, workspaces: [WorkspaceRoot]) { (fixture.repository.path, [fixture.workspace]) }

  override func setUpWithError() throws {
    fixture = try ReaderFixture()
    try runGit(["clone", "--quiet", "--bare", fixture.repository.path, server.path], at: fixture.root)
    try runGit(["clone", "--quiet", server.path, other.path], at: fixture.root)
    for (name, value) in [("user.name", "Other"), ("user.email", "other@example.com"), ("commit.gpgsign", "false")] {
      try runGit(["config", name, value], at: other)
    }
    try git("remote", "add", "origin", server.path)
    try git("fetch", "--quiet")
    try git("branch", "--quiet", "--set-upstream-to=origin/main")
  }
  override func tearDown() { fixture.remove() }

  @discardableResult private func git(_ arguments: String..., at repository: URL? = nil) throws -> String {
    String(decoding: try fixtureGit(arguments, at: repository ?? fixture.repository), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
  /// Somebody else’s commit, already on the server.
  private func theirs(_ text: String, to name: String = "theirs", branch: String = "main") throws {
    try Data(text.utf8).write(to: other.appendingPathComponent(name))
    try git("add", "--all", at: other)
    try git("commit", "--quiet", "-m", "Theirs", at: other)
    try git("push", "--quiet", "origin", "HEAD:refs/heads/" + branch, at: other)
  }
  private func text(_ name: String) -> String? {
    (try? Data(contentsOf: fixture.repository.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
  }
  private func status() throws -> [String] { try git("status", "--porcelain").split(separator: "\n").map(String.init) }
  private func subjects(_ revision: String = "HEAD") throws -> [String] {
    try git("log", "--format=%s", revision).split(separator: "\n").map(String.init)
  }

  private func pull() throws -> PullOutcome { try writer.pull(at: place.path, in: place.workspaces) }
  private func push(publishing: Bool = false) throws {
    try writer.push(git("branch", "--show-current"), publishing: publishing, at: place.path, in: place.workspaces)
  }
  private func undo(_ change: UndoableChange?) throws { try writer.undo(try XCTUnwrap(change), at: place.path, in: place.workspaces) }
  private func checkedOut() throws -> String? {
    let name = try git("branch", "--show-current")
    return name.isEmpty ? nil : name
  }
  private func merge(_ name: String, by method: MergeMethod = .merge, isRemote: Bool = false) throws -> MergeOutcome {
    try writer.merge(.init(name: name, isRemote: isRemote), into: checkedOut(), by: method, at: place.path, in: place.workspaces)
  }
  private func merged(_ name: String, by method: MergeMethod = .merge) throws -> UndoableChange? {
    guard case .merged(let change) = try merge(name, by: method) else { return nil }
    return change
  }
  private func preview(_ name: String) throws -> MergePreview {
    try fixture.reader.preview(merging: fixture.hash(name), into: fixture.hash("HEAD"), at: place.path, in: place.workspaces)
  }
  private func unfinished() throws -> UnfinishedMerge? { try fixture.reader.unfinishedMerge(at: place.path, in: place.workspaces) }
  private func file(_ path: String) -> ChangedFile { ChangedFile(path: path, kind: .conflicted) }
  private func conflict(_ path: String) throws -> FileConflict {
    try fixture.reader.conflict(in: file(path), at: place.path, in: place.workspaces)
  }
  private func parts(_ path: String) throws -> [FileConflict.Part] {
    guard case .parts(let parts) = try conflict(path) else { return [] }
    return parts
  }

  // MARK: Remotes

  func testFetchingFindsWhatIsNewAndForgetsWhatIsGone() throws {
    try theirs("new\n", branch: "feature")
    try writer.fetch(at: place.path, in: place.workspaces)
    XCTAssertEqual(try subjects("origin/feature").first, "Theirs")
    try git("push", "--quiet", "origin", ":feature", at: other)
    try writer.fetch(at: place.path, in: place.workspaces)
    XCTAssertEqual(try git("for-each-ref", "refs/remotes/origin/feature"), "")
  }

  func testPullingTakesOverNewerCommitsAndCanBeUndone() throws {
    XCTAssertEqual(try pull(), .upToDate)
    try fixture.write("mine\n", to: "mine")
    try theirs("new\n")
    guard case .moved(let change) = try pull() else { return XCTFail("Nothing was pulled") }
    XCTAssertEqual(text("theirs"), "new\n")
    try undo(change)
    XCTAssertNil(text("theirs"))
    XCTAssertEqual(text("mine"), "mine\n", "An uncommitted file stays")
    XCTAssertEqual(try subjects(), ["Initial commit"])
  }

  func testPullingLeavesBranchesThatDivergedAlone() throws {
    try fixture.write("mine\n", to: "mine")
    let mine = try fixture.commit("Mine")
    XCTAssertEqual(try pull(), .upToDate, "Only the remote lacks something")
    try theirs("new\n")
    XCTAssertEqual(try pull(), .diverged(from: .init(name: "origin/main", isRemote: true)))
    XCTAssertEqual(try fixture.hash("HEAD"), mine)
    XCTAssertEqual(try subjects("origin/main").first, "Theirs", "It is there to be merged")
  }

  func testPullingFromABranchOfThisRepositorySaysSo() throws {
    try git("checkout", "--quiet", "-b", "side", "--track", "main")
    try fixture.write("mine\n", to: "mine")
    try fixture.commit("Mine")
    try git("branch", "--quiet", "--force", "main", git("commit-tree", "-p", "main", "-m", "Other", "main^{tree}"))
    XCTAssertEqual(try pull(), .diverged(from: .init(name: "main", isRemote: false)))
  }

  func testPullingNeedsABranchOnTheRemote() throws {
    try theirs("new\n", branch: "feature")
    try git("fetch", "--quiet")
    try git("switch", "--quiet", "--create", "feature", "--track", "origin/feature")
    try git("push", "--quiet", "origin", ":feature", at: other)
    assertRefuses("origin/feature no longer exists", try pull())
    try git("switch", "--quiet", "--create", "new", "--no-track")
    assertRefuses("Publish it first", try pull())
    assertRefuses("Publish it first", try push())
    try git("switch", "--quiet", "--detach")
    assertRefuses("No branch is checked out", try pull())
    assertRefuses("No branch is checked out", try push(publishing: true))
    assertRefuses("No branch is checked out", try writer.push("new", at: place.path, in: place.workspaces))
  }

  func testPushingGoesOnlyToABranchOfTheSameName() throws {
    try fixture.write("mine\n", to: "mine")
    try fixture.commit("Mine")
    try push()
    XCTAssertEqual(try git("log", "-1", "--format=%s", "main", at: server), "Mine")
    try git("switch", "--quiet", "--create", "local", "--track", "origin/main")
    try fixture.commit("Not for main")
    assertRefuses("This branch follows origin/main, which has another name.", try push())
    try git("switch", "--quiet", "--create", "main2")
    try git("branch", "--quiet", "--set-upstream-to=local")
    assertRefuses("This branch follows local", try push())
    XCTAssertEqual(try git("log", "-1", "--format=%s", "main", at: server), "Mine")
    XCTAssertEqual(try git("for-each-ref", "--format=%(refname:short)", at: server), "main")
  }

  func testPushesOnlyTheBranchThatTheUserSaw() throws {
    try git("switch", "--quiet", "--create", "side")
    for publishing in [false, true] {
      assertRefuses(
        "side is checked out here by now, and not main",
        try writer.push("main", publishing: publishing, at: place.path, in: place.workspaces))
    }
    XCTAssertEqual(try git("for-each-ref", "--format=%(refname:short)", at: server), "main")
  }

  func testPublishingMakesABranchThatIsThenFollowed() throws {
    try git("switch", "--quiet", "--create", "feature/new")
    try push(publishing: true)
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "@{upstream}"), "origin/feature/new")
    try git("remote", "add", "aaa", server.path)
    try git("switch", "--quiet", "--create", "another")
    try push(publishing: true)
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "@{upstream}"), "origin/another")
    try git("config", "remote.pushDefault", "aaa")
    try git("switch", "--quiet", "--create", "third")
    try push(publishing: true)
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "@{upstream}"), "aaa/third")
    for name in ["aaa", "origin"] { try git("remote", "remove", name) }
    assertRefuses("no remote to publish to", try push(publishing: true))
  }

  func testAPushThatIsRejectedSaysWhy() throws {
    try fixture.write("mine\n", to: "mine")
    try fixture.commit("Mine")
    try theirs("new\n")
    assertRefuses("origin/main has commits that aren’t here yet.", try push())
    try git("fetch", "--quiet")
    assertRefuses("origin/main has commits that aren’t here yet.", try push())

    try git("reset", "--quiet", "--hard", "origin/main")
    try fixture.commit("Mine")
    let hook = server.appendingPathComponent("hooks/pre-receive")
    try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\necho 'Not on a Friday'\nexit 1\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    assertRefuses("Not on a Friday", try push())
  }

  // MARK: Merging

  /// `side` and `main` have each changed the same line of `file`, and `side` has also added a file.
  private func makeConflict() throws {
    try fixture.write("1\n2\n3\n4\n5\n6\n7\n8\n9\n", to: "file")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try fixture.write("1\nside\n3\n4\n5\n6\n7\nside too\n9\n", to: "file")
    try fixture.write("new\n", to: "new")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    try fixture.write("1\nmain\n3\n4\n5\n6\n7\nmain too\n9\n", to: "file")
    try fixture.commit("Main")
  }

  /// `side` has two commits that `main` lacks, and `main` one of its own.
  private func makeBranches() throws {
    try git("switch", "--quiet", "--create", "side")
    for name in ["a", "b"] {
      try fixture.write("\(name)\n", to: name)
      try fixture.commit("Add \(name)")
    }
    try git("switch", "--quiet", "main")
    try fixture.write("main\n", to: "main")
    try fixture.commit("Main")
  }

  func testAPreviewSaysWhatWouldConflictAndStoresNothing() throws {
    try makeConflict()
    let objects = { [self] in try git("count-objects", "-v") }
    let before = try objects()
    XCTAssertEqual(try preview("side"), MergePreview(commitCount: 1, fileCount: 2, conflicts: [.init(path: "file", partCount: 2)]))
    XCTAssertEqual(try objects(), before)
    XCTAssertEqual(try status(), [])
    XCTAssertEqual(try preview("main"), MergePreview(commitCount: 0, fileCount: 0))
    try git("switch", "--quiet", "--create", "behind", "HEAD~1")
    XCTAssertEqual(try preview("side"), MergePreview(commitCount: 1, fileCount: 2))

    try git("rm", "--quiet", "file")
    try fixture.commit("Delete")
    XCTAssertEqual(try preview("side").conflicts, [.init(path: "file", partCount: nil)])
  }

  func testMergingCanBeUndoneUntilItIsPushed() throws {
    try makeBranches()
    let before = try fixture.hash("HEAD")
    try fixture.write("mine\n", to: "mine")
    try git("tag", "side", "main")
    var change = try merged("side")
    XCTAssertEqual(try subjects().first, "Merge branch 'side'", "And not the tag of that name")
    XCTAssertEqual(text("a"), "a\n")
    try undo(change)
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    XCTAssertEqual(try status(), ["?? mine"])
    assertRefuses("Another commit is checked out", try undo(change))

    change = try merged("side")
    try push()
    assertRefuses("on a remote already", try undo(change))
    assertRefuses("has all commits of side already", try merge("side"))
    assertRefuses("gone no longer exists", try merge("gone"))
  }

  func testAMergeIsTriedInAFolderWithAColonInItsName() throws {
    try makeConflict()
    let copy = fixture.root.appendingPathComponent("a:b \"c\" \\d")
    try git("clone", "--quiet", "--no-local", fixture.repository.path, copy.path)
    let (side, main) = (try git("rev-parse", "origin/side", at: copy), try git("rev-parse", "HEAD", at: copy))
    XCTAssertEqual(
      try fixture.reader.preview(merging: side, into: main, at: copy.path, in: place.workspaces).conflicts,
      [.init(path: "file", partCount: 2)])
  }

  func testASquashThatBringsNothingSaysSo() throws {
    try makeBranches()
    for commit in ["side~1", "side"] { try git("cherry-pick", commit) }
    let before = try fixture.hash("HEAD")
    assertRefuses("has all changes of side already", try merge("side", by: .squash))
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    try fixture.write("later\n", to: "a")
    try git("add", "a")
    XCTAssertNil(try unfinished())
  }

  func testOnlyTheBranchThatTheUserSawIsMergedInto() throws {
    try makeBranches()
    let before = try fixture.hash("HEAD")
    for method in MergeMethod.allCases {
      assertRefuses(
        "main is checked out here by now, and not work",
        _ = try writer.merge(.init(name: "side"), into: "work", by: method, at: place.path, in: place.workspaces))
    }
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    XCTAssertEqual(try status(), [])
  }

  func testACommitThatSomebodyMakesMeanwhileIsNotTakenAway() throws {
    try makeBranches()
    let before = try fixture.hash("HEAD")
    let commit: @Sendable () -> Void = { [fixture] in
      try? runGit(["commit", "--quiet", "--allow-empty", "-m", "Theirs"], at: fixture!.repository)
    }
    for method in [MergeMethod.merge, .rebase] {
      for isBefore in [true, false] {
        var writer = writer
        writer.capture = { [capture = writer.capture] command in
          let isNext = command.arguments.contains(method == .rebase ? "rebase" : "merge")
          if isNext, isBefore { commit() }
          defer { if isNext, !isBefore { commit() } }
          return try capture(command)
        }
        let outcome = try writer.merge(.init(name: "side"), into: "main", by: method, at: place.path, in: place.workspaces)
        XCTAssertEqual(outcome, .merged(nil), "\(method) \(isBefore)")
        XCTAssertNoThrow(try fixture.hash("HEAD^{/^Theirs}"))
        try git("reset", "--quiet", "--hard", before)
      }
    }
  }

  func testUndoingKeepsCommitsThatNoOtherBranchHasByNow() throws {
    try makeBranches()
    for method in [MergeMethod.merge, .rebase] {
      let change = try merged("side", by: method)
      let tip = try fixture.hash("side")
      try git("branch", "--quiet", "--force", "--delete", "side")
      assertRefuses("is gone, so undoing it would lose its commits", try undo(change))
      try git("branch", "side", tip)
      try undo(change)
    }
  }

  func testMergingWithoutOwnCommitsMovesTheBranchOn() throws {
    try makeBranches()
    try git("push", "--quiet", "origin", "side")
    try git("switch", "--quiet", "--create", "behind", "side~2")
    let change = try merged("side")
    XCTAssertEqual(try fixture.hash("HEAD"), try fixture.hash("refs/heads/side"))
    try undo(change)
    XCTAssertEqual(try fixture.hash("HEAD"), try fixture.hash("side~2"), "That the commit is on a remote doesn’t matter")
  }

  func testRebasingMakesOwnCommitsAgain() throws {
    try makeBranches()
    let before = try fixture.hash("HEAD")
    let change = try merged("side", by: .rebase)
    XCTAssertEqual(try subjects(), ["Main", "Add b", "Add a", "Initial commit"])
    try undo(change)
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    try push()
    assertRefuses("are on a remote already", try merge("side", by: .rebase))
  }

  func testABranchWithAMergeOfItsOwnIsNotRebased() throws {
    try makeBranches()
    try git("switch", "--quiet", "--create", "work", "main~1")
    try fixture.write("work\n", to: "work")
    try fixture.commit("Work")
    try git("merge", "--quiet", "--no-ff", "--no-commit", "side")
    try fixture.write("by hand\n", to: "a")
    try git("add", "a")
    try git("commit", "--quiet", "-m", "Merge side by hand")
    let before = try fixture.hash("HEAD")
    assertRefuses("has a merge of its own", try merge("main", by: .rebase))
    XCTAssertEqual(try fixture.hash("HEAD"), before)
  }

  func testRebasingStopsWhereAMergeWouldHaveConflicts() throws {
    try makeConflict()
    let before = try fixture.hash("HEAD")
    assertRefuses("Merge instead, and solve them all at once.", try merge("side", by: .rebase))
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    XCTAssertEqual(try git("symbolic-ref", "HEAD"), "refs/heads/main")
    XCTAssertNil(try unfinished())
    try fixture.write("mine\n", to: "file")
    assertRefuses("You have unstaged changes", try merge("side", by: .rebase))
  }

  func testARebaseThatStopsForAnotherReasonSaysWhich() throws {
    try makeBranches()
    let before = try fixture.hash("HEAD")
    try git("config", "commit.gpgsign", "true")
    try git("config", "gpg.program", "false")
    assertRefuses("gpg failed to sign the data", try merge("side", by: .rebase))
    XCTAssertEqual(try fixture.hash("HEAD"), before)
    XCTAssertEqual(try git("branch", "--show-current"), "main")
    XCTAssertNil(try unfinished())
  }

  func testSquashingStagesEverythingWithAMessage() throws {
    try makeBranches()
    guard case .staged(let change, let message) = try merge("side", by: .squash) else { return XCTFail("Nothing was staged") }
    XCTAssertEqual(message, "Merge side\n\n- Add a\n- Add b")
    XCTAssertEqual(try status(), ["A  a", "A  b"])
    try fixture.write("more\n", to: "c")
    try git("add", "c")
    assertRefuses("has changed since", try undo(change))
    try git("reset", "--quiet", "c")
    try undo(change)
    XCTAssertEqual(try status(), ["?? c"])
    try fixture.write("another\n", to: "a")
    try git("add", "a")
    XCTAssertNil(try unfinished(), "It is forgotten, so this isn’t taken for a part of it")
    try git("rm", "--quiet", "--force", "a")

    try git("branch", "one", "side~1")
    guard case .staged(let committed, let single) = try merge("one", by: .squash) else { return XCTFail("Nothing was staged") }
    XCTAssertEqual(single, "Add a")
    try git("commit", "--quiet", "-m", "One")
    assertRefuses("has changed since", try undo(committed))
  }

  private func addHook(_ name: String, _ script: String) throws {
    let hook = fixture.repository.appendingPathComponent(".git/hooks/" + name)
    try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
  }

  func testAMergeThatAHookRefusesIsNotTakenForAConflict() throws {
    try makeBranches()
    try addHook("pre-merge-commit", "echo 'No merges' >&2\nexit 1")
    let head = try fixture.hash("HEAD")
    assertRefuses("No merges", try merge("side"))
    XCTAssertEqual(try fixture.hash("HEAD"), head)
    // Git leaves it unfinished, so the user can change what the hook is about and commit, or cancel.
    try cancel(XCTUnwrap(unfinished()))
    XCTAssertEqual(try status(), [])
    XCTAssertEqual(try fixture.hash("HEAD"), head)
  }

  func testUndoingKeepsWhatWasStagedAndChangedOtherwise() throws {
    try makeBranches()
    for name in ["main", "README.md"] {
      try fixture.write("staged\n", to: name)
      try git("add", name)
      try fixture.write("later\n", to: name)
    }
    try fixture.write("new\n", to: "new")
    try git("add", "new")
    let before = try (fixture.hash("HEAD"), status(), git("diff"), git("diff", "--cached"))
    try git("branch", "ahead", fixture.hash("HEAD"))
    try git("worktree", "add", "--quiet", fixture.root.appendingPathComponent("ahead").path, "ahead")
    try fixture.write("ahead\n", to: "../ahead/ahead")
    try git("add", "--all", at: fixture.root.appendingPathComponent("ahead"))
    try git("commit", "--quiet", "-m", "Ahead", at: fixture.root.appendingPathComponent("ahead"))
    let change = try merged("ahead")
    XCTAssertEqual(text("ahead"), "ahead\n")

    var failing = writer
    let capture = failing.capture
    failing.capture = { command in
      if command.arguments.first == "update-ref" { throw LogbookError.invalid("It is locked") }
      return try capture(command)
    }
    assertRefuses("It is locked", try failing.undo(XCTUnwrap(change), at: place.path, in: place.workspaces))
    XCTAssertEqual(text("ahead"), "ahead\n", "All of it is undone, or nothing")

    try undo(change)
    XCTAssertNil(text("ahead"))
    let after = try (fixture.hash("HEAD"), status(), git("diff"), git("diff", "--cached"))
    XCTAssertTrue(before == after, "\(after)")
  }

  func testUndoingAMergeRefusesWhenAFileOfItHasChanged() throws {
    try makeBranches()
    let change = try merged("side")
    let merge = try fixture.hash("HEAD")
    try fixture.write("later\n", to: "a")
    assertRefuses("a has changed since", try undo(change))
    XCTAssertEqual(try fixture.hash("HEAD"), merge)
    try fixture.write("a\n", to: "a")
    let touched = fixture.repository.appendingPathComponent("a").path
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: touched)
    try undo(change)
    XCTAssertNil(text("a"), "It was only touched")
  }

  func testWhatIsStagedIsNotMixedWithASquash() throws {
    try git("switch", "--quiet", "--create", "side")
    try fixture.write("side\n", to: "side")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    for name in ["README.md", "new"] { try fixture.write("mine\n", to: name) }
    try git("add", "README.md", "new")
    assertRefuses("Something is staged already", try merge("side", by: .squash))

    // In a terminal, Git allows it when this branch has no commits that the other lacks.
    try git("merge", "--quiet", "--squash", "side")
    let unfinished = try XCTUnwrap(unfinished())
    XCTAssertEqual(unfinished.kind, .squash)
    assertRefuses("README.md has other changes", try cancel(unfinished))
    try git("reset", "--quiet", "README.md", "new")
    try cancel(unfinished)
    XCTAssertEqual(try status(), [" M README.md", "?? new"])
    XCTAssertEqual(text("new"), "mine\n")

    try git("merge", "--quiet", "--squash", "side")
    try git("rm", "--quiet", "--cached", "side")
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("side"))
    XCTAssertNil(try self.unfinished(), "Nothing of it is left")
    try git("add", "new")
    XCTAssertNil(try self.unfinished(), "That isn’t a part of it")
  }

  // MARK: Files in the way

  /// `secret` is ignored, and `tracking` has a file of that name. `main` is `isAhead` or has nothing that the other lacks.
  private func makeIgnoredFile(_ name: String = "secret", isAhead: Bool) throws {
    try fixture.write("/secret\n", to: ".git/info/exclude")
    try git("switch", "--quiet", "--create", "tracking")
    try fixture.write("theirs\n", to: name)
    try git("add", "--force", name)
    try fixture.commit("Add a secret")
    try git("switch", "--quiet", "main")
    if isAhead {
      try fixture.write("main\n", to: "main")
      try fixture.commit("Main")
    }
  }

  func testAFileThatGitIgnoresIsNeverReplaced() throws {
    try makeIgnoredFile(isAhead: false)
    try git("push", "--quiet", "origin", "tracking:main")
    try fixture.write("mine\n", to: "secret")
    let actions: [(String, () throws -> Any)] = [
      ("pull", { try self.pull() }), ("switch", { try self.checkOut("tracking", .here) }),
      ("branch", { try self.createBranch("other", from: .init(name: "tracking"), .here) }), ("merge", { try self.merge("tracking") }),
      ("squash", { try self.merge("tracking", by: .squash) }), ("rebase", { try self.merge("tracking", by: .rebase) }),
    ]
    for (name, action) in actions {
      XCTAssertThrowsError(try action(), name) {
        XCTAssertEqual($0.localizedDescription, "secret isn’t in Git here and would be replaced. Move it away first.", name)
      }
      XCTAssertEqual(text("secret"), "mine\n", name)
      XCTAssertEqual(try git("branch", "--show-current"), "main", name)
    }
    try fixture.write("main\n", to: "main")
    try fixture.commit("Main")
    for method in MergeMethod.allCases { assertRefuses("secret isn’t in Git", try merge("tracking", by: method)) }
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("secret"))
    _ = try merged("tracking")
    XCTAssertEqual(text("secret"), "theirs\n")
  }

  func testAFileThatGitIgnoresIsNotReplacedByCancelling() throws {
    // `file` is changed on both sides, and `side` no longer has the secret.
    try fixture.write("before\n", to: "file")
    try fixture.write("old\n", to: "secret")
    try fixture.commit("Before")
    try fixture.write("/secret\n", to: ".git/info/exclude")
    try git("switch", "--quiet", "--create", "side")
    try git("rm", "--quiet", "secret")
    try fixture.commit("Take the secret out")
    try fixture.write("side\n", to: "file")
    try fixture.commit("Side")
    let both = try git("commit-tree", "side^{tree}", "-p", "main", "-m", "Both")
    try git("switch", "--quiet", "main")
    try fixture.write("main\n", to: "file")
    try fixture.commit("Main")
    let before = try fixture.hash("HEAD")
    for command in [
      ["merge", "side"], ["cherry-pick", both], ["cherry-pick", "side~1", "side"], ["revert", "HEAD~1"], ["rebase", "side"],
      ["rebase", "--apply", "side"], ["merge", "--squash", "side"],
    ] {
      XCTAssertThrowsError(try fixtureGit(command, at: fixture.repository))
      let unfinished = try XCTUnwrap(unfinished())
      try fixture.write("mine\n", to: "secret")
      assertRefuses("secret isn’t in Git", try cancel(unfinished))
      XCTAssertEqual(text("secret"), "mine\n", "\(command)")
      try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("secret"))
      try cancel(unfinished)
      XCTAssertEqual(try fixture.hash("HEAD"), before, "\(command)")
      XCTAssertEqual(text("secret"), "old\n", "\(command)")
    }
  }

  func testARenamedFileDoesNotKeepFromCancelling() throws {
    let lines = (1...20).map { "\($0)\n" }.joined()
    try fixture.write(lines, to: "old")
    try fixture.write("before\n", to: "file")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try fixture.write(lines + "side\n", to: "old")
    try fixture.write("side\n", to: "file")
    try fixture.commit("Side")
    let both = try git("commit-tree", "side^{tree}", "-p", "side~1", "-p", "main~1", "-m", "Both")
    try git("switch", "--quiet", "main")
    try git("mv", "old", "new")
    try fixture.write("main\n", to: "file")
    try fixture.commit("Main")
    let taken = try git("commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Again")
    for command in [["cherry-pick", "side"], ["cherry-pick", "-m", "1", both], ["rebase", "--onto", "main", "side~1", "side"]] {
      XCTAssertThrowsError(try fixtureGit(command, at: fixture.repository))
      let unfinished = try XCTUnwrap(unfinished(), "\(command)")
      XCTAssertEqual(try git("diff", "--cached", "--name-only", "--diff-filter=M"), "new", "\(command)")
      if unfinished.kind != .rebase {
        try fixture.write("other\n", to: "other")
        try git("add", "other")
        assertRefuses("other has other changes", try cancel(unfinished))
        try git("rm", "--quiet", "--force", "other")
      }
      try cancel(unfinished)
      XCTAssertEqual(try status(), [], "\(command)")
    }
    try git("switch", "--quiet", "--create", "later", taken)
    try fixture.write(lines + "later\n", to: "new")
    try fixture.write("later\n", to: "file")
    try fixture.commit("Later")
    try git("mv", "new", "newer")
    try fixture.write("last\n", to: "file")
    try fixture.commit("Last")
    XCTAssertThrowsError(try fixtureGit(["revert", "HEAD~1"], at: fixture.repository))
    XCTAssertEqual(try git("diff", "--cached", "--name-only", "--diff-filter=M"), "newer")
    try cancel(XCTUnwrap(unfinished()))
    XCTAssertEqual(try status(), [])
  }

  func testCommitsThatGitStillHasToApplyAreUnfinished() throws {
    try makeConflict()
    try git("switch", "--quiet", "side")
    for name in ["second", "third"] {
      try fixture.write("\(name)\n", to: name)
      try fixture.commit(name)
    }
    try git("switch", "--quiet", "main")
    let before = try fixture.hash("HEAD")
    XCTAssertThrowsError(try fixtureGit(["cherry-pick", "side~2", "side~1", "side"], at: fixture.repository))
    let first = try XCTUnwrap(unfinished())
    XCTAssertEqual([first.commit, first.source].map { $0?.prefix(7) }, Array(repeating: try fixture.hash("side~2").prefix(7), count: 2))
    XCTAssertEqual(first.remaining, 2)
    XCTAssertFalse(first.isBetweenCommits)
    try fixture.write("solved\n", to: "file")
    try git("add", "file")
    XCTAssertNil(
      try writer.commit("Solved", on: "main", at: place.path, in: place.workspaces), "Undoing it wouldn’t bring the cherry-pick back")
    let solved = try fixture.hash("HEAD")
    let rest = try XCTUnwrap(unfinished())
    XCTAssertEqual(rest.kind, .cherryPick)
    XCTAssertTrue(rest.isBetweenCommits)
    XCTAssertEqual(rest.remaining, 2)
    assertRefuses("has changed in the meantime", try cancel(first))
    try fixture.write("other\n", to: "other")
    try git("add", "other")
    try cancel(rest)
    XCTAssertNil(try unfinished())
    XCTAssertEqual(try fixture.hash("HEAD"), solved)
    XCTAssertEqual(try status(), ["A  other"])

    try git("reset", "--quiet", "--hard", before)
    XCTAssertThrowsError(try fixtureGit(["revert", "--no-edit", "HEAD~1", "HEAD"], at: fixture.repository))
    let reverting = try XCTUnwrap(unfinished())
    XCTAssertEqual(reverting.kind, .revert)
    XCTAssertEqual(reverting.remaining, 1)
  }

  func testAFileThatGitIgnoresIsNotReplacedInAFolderThatWasRenamed() throws {
    for name in ["a", "b", "c"] { try fixture.write("\(name)\n", to: "old/\(name)") }
    try fixture.commit("Before")
    try fixture.write("aside\n", to: "old/secret")
    try git("add", "old/secret")
    let change = try stash()
    try git("switch", "--quiet", "--create", "side")
    try fixture.write("theirs\n", to: "old/secret")
    try fixture.commit("Add a secret")
    try git("switch", "--quiet", "--create", "own", "main")
    try git("mv", "old", "new")
    try fixture.write("secret\n", to: ".git/info/exclude")
    try fixture.commit("Rename the folder")
    try fixture.write("mine\n", to: "new/secret")
    for method in [MergeMethod.merge, .squash] { assertRefuses("new/secret isn’t in Git", try merge("side", by: method)) }
    assertRefuses("new/secret isn’t in Git", try apply(stashes()[0]))
    assertRefuses("new/secret isn’t in Git", try undo(change))
    try git("switch", "--quiet", "side")
    assertRefuses("new/secret isn’t in Git", try merge("own", by: .rebase))
    XCTAssertEqual(text("new/secret"), "mine\n")
  }

  func testTheUsersOwnSettingsDecideWhichFilesAMergeWrites() throws {
    for name in ["a", "b", "c"] { try fixture.write("\(name)\n", to: "old/\(name)") }
    try fixture.write("1\n2\n3\n4\n", to: "secret")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try fixture.write("theirs\n", to: "old/secret")
    try fixture.write("1\n2\n3\nfour\n", to: "secret")
    try fixture.commit("Change the secrets")
    try git("switch", "--quiet", "main")
    try git("mv", "old", "new")
    try git("mv", "secret", "example")
    try fixture.write("secret\n", to: ".git/info/exclude")
    try fixture.commit("Rename the folder and the file")
    try fixture.write("mine\n", to: "old/secret")

    let merge = { (writer: RepositoryWriter, method: MergeMethod) in
      try writer.merge(.init(name: "side"), into: self.checkedOut(), by: method, at: self.place.path, in: self.place.workspaces)
    }
    let withoutFolders = try fixture.writer(configuration: "[merge]\n  directoryRenames = false\n")
    for method in [MergeMethod.merge, .squash] { assertRefuses("old/secret isn’t in Git", try merge(withoutFolders, method)) }
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("old"))
    try fixture.write("mine\n", to: "secret")
    let withoutRenames = try fixture.writer(configuration: "[merge]\n  renames = false\n")
    for method in [MergeMethod.merge, .squash] { assertRefuses("secret isn’t in Git", try merge(withoutRenames, method)) }
    XCTAssertEqual(text("secret"), "mine\n")

    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("secret"))
    XCTAssertEqual(try merge(withoutRenames, .merge), .conflicts)
    try withoutRenames.cancel(XCTUnwrap(unfinished()), at: place.path, in: place.workspaces)
    XCTAssertEqual(try status(), [], "All of it was a part of the merge")

    for name in ["secret", "old/secret"] { try fixture.write("mine\n", to: name) }
    _ = try merged("side")
    XCTAssertEqual(text("example"), "1\n2\n3\nfour\n")
    for name in ["secret", "old/secret"] { XCTAssertEqual(text(name), "mine\n") }
  }

  func testAFileThatBothSidesForgotIsNotInTheWay() throws {
    try fixture.write("mine\n", to: "secret")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try git("rm", "--quiet", "secret")
    try fixture.commit("Forget it")
    try git("switch", "--quiet", "main")
    try git("rm", "--quiet", "--cached", "secret")
    try fixture.write("secret\n", to: ".git/info/exclude")
    // Git refuses this by itself, because the file would be removed. It is not one that is replaced.
    assertRefuses("would be removed by merge", try merge("side"))
    XCTAssertEqual(text("secret"), "mine\n")
  }

  func testAFileThatGitIgnoresAndThatAppearsAfterTheCheckStays() throws {
    try makeIgnoredFile(isAhead: false)
    let secret = fixture.repository.appendingPathComponent("secret")
    let late = writer.answering { arguments in
      if ["merge", "switch"].contains(arguments[0]) { try? Data("mine\n".utf8).write(to: secret) }
      return nil
    }
    let target = Branch.Reference(name: "tracking")
    let actions: [(String, () throws -> Any)] = [
      ("switch", { try late.checkOut("tracking", .here, at: self.place.path, in: self.place.workspaces) as Any }),
      (
        "branch", { try late.createBranch("other", from: target, checkedOut: .here, at: self.place.path, in: self.place.workspaces) as Any }
      ), ("merge", { try late.merge(target, into: self.checkedOut(), by: .merge, at: self.place.path, in: self.place.workspaces) }),
      ("squash", { try late.merge(target, into: self.checkedOut(), by: .squash, at: self.place.path, in: self.place.workspaces) }),
    ]
    for (name, action) in actions {
      XCTAssertThrowsError(try action(), name) { XCTAssertTrue($0.localizedDescription.contains("would be overwritten"), "\(name): \($0)") }
      XCTAssertEqual(text("secret"), "mine\n", name)
      try FileManager.default.removeItem(at: secret)
    }
  }

  func testAFileInPlaceOfASubmoduleIsInTheWay() throws {
    try git("switch", "--quiet", "--create", "with")
    try fixture.write("theirs\n", to: "own")
    try fixture.commit("Theirs")
    try git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", server.path, "module")
    try fixture.commit("Add a submodule")
    try git("config", "diff.ignoreSubmodules", "all")
    try git("switch", "--quiet", "main")
    let module = fixture.repository.appendingPathComponent("module")
    try FileManager.default.removeItem(at: module)
    try fixture.write("/module\n", to: ".git/info/exclude")
    try fixture.write("own\n", to: "own")
    try fixture.commit("Own")
    let refusesAll = {
      for method in MergeMethod.allCases { assertRefuses("module isn’t in Git", try self.merge("with", by: method)) }
      assertRefuses("module isn’t in Git", try self.checkOut("with", .here))
    }
    try fixture.write("mine\n", to: "module")
    try refusesAll()
    XCTAssertEqual(text("module"), "mine\n")
    try FileManager.default.removeItem(at: module)
    try FileManager.default.createSymbolicLink(at: module, withDestinationURL: server)
    try refusesAll()
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: module.path), server.path)

    // Cancelling goes back to a commit that has it, from one that doesn’t.
    try FileManager.default.removeItem(at: module)
    try git("switch", "--quiet", "with")
    XCTAssertThrowsError(try git("rebase", "main"))
    XCTAssertNil(text("module/README.md"))
    try? FileManager.default.removeItem(at: module)
    try fixture.write("mine\n", to: "module")
    assertRefuses("module isn’t in Git", try cancel(XCTUnwrap(unfinished())))
    XCTAssertEqual(text("module"), "mine\n")
  }

  func testTheFolderOfASubmoduleIsNotInTheWay() throws {
    try git("branch", "without")
    try git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", server.path, "module")
    try fixture.commit("Add a submodule")
    try checkOut("without", .here)
    XCTAssertEqual(text("module/README.md"), "initial\n", "Git leaves it there")
    try checkOut("main", .here)
    try checkOut("without", .here)
    // Only this file, because the folder would be added as a submodule again.
    let commit = { (text: String) in
      try self.fixture.write(text + "\n", to: "own")
      try self.git("add", "own")
      try self.git("commit", "--quiet", "-m", text)
    }
    try commit("own")
    _ = try merged("main")
    XCTAssertEqual(try status(), [])

    // Cancelling a rebase goes back to a commit that has it, from one that doesn’t.
    for name in ["other", "last"] {
      try git("switch", "--quiet", "--create", name, "main~1")
      try commit(name)
    }
    try git("checkout", "--quiet", "main", "--", "module", ".gitmodules")
    try fixture.commit("Add it again")
    XCTAssertThrowsError(try git("rebase", "other"))
    try cancel(XCTUnwrap(unfinished()))
    XCTAssertEqual(try git("show", "-s", "--format=%s"), "Add it again")
  }

  func testAFileThatGitIgnoresIsInTheWayOfAFolderAndTheOtherWayAround() throws {
    try makeIgnoredFile("secret/deep/file", isAhead: false)
    try fixture.write("mine\n", to: "secret")
    assertRefuses("secret isn’t in Git", try checkOut("tracking", .here))
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("secret"))
    try checkOut("tracking", .here)
    try git("rm", "--quiet", "-r", "secret")
    try fixture.write("a file\n", to: "secret")
    try git("add", "--force", "secret")
    try fixture.commit("A file in place of the folder")
    try git("switch", "--quiet", "--detach", "HEAD~1")
    try fixture.write("mine\n", to: "secret/mine")
    assertRefuses("secret isn’t in Git", try checkOut("tracking", .here))
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("secret/mine"))
    try checkOut("tracking", .here)
    XCTAssertEqual(text("secret"), "a file\n", "What is in Git makes way")
  }

  func testAFileThatWasTakenOutOfGitDoesNotKeepBranchesFromBeingMerged() throws {
    try makeIgnoredFile(isAhead: false)
    try git("merge", "--quiet", "tracking")
    try git("switch", "--quiet", "--create", "old")
    try fixture.write("old\n", to: "old")
    try fixture.commit("Old")
    try git("switch", "--quiet", "main")
    try git("rm", "--quiet", "--cached", "secret")
    try fixture.commit("Take the secret out")
    _ = try merged("old")
    XCTAssertEqual(text("secret"), "theirs\n")
    assertRefuses("secret isn’t in Git", try merge("tracking", by: .rebase))
  }

  func testAFileThatOwnCommitsAddAndRemoveIsNotReplacedByARebase() throws {
    try makeBranches()
    try fixture.write("old\n", to: "secret")
    try fixture.commit("Add a secret")
    try git("rm", "--quiet", "secret")
    try fixture.write("/secret\n", to: ".gitignore")
    try fixture.commit("Ignore it instead")
    try fixture.write("mine\n", to: "secret")
    assertRefuses("secret isn’t in Git", try merge("side", by: .rebase))
    XCTAssertEqual(text("secret"), "mine\n")
  }

  func testAFileWhoseNameChangedItsCaseIsNotInTheWayOfItself() throws {
    try fixture.write("text\n", to: "Name")
    try fixture.commit("Add")
    try git("switch", "--quiet", "--create", "renamed")
    try git("mv", "Name", "name")
    try fixture.commit("Rename")
    try checkOut("main", .here)
    try checkOut("renamed", .here)
    XCTAssertEqual(try status(), [])
  }

  func testTheFirstCommitsOfABranchReplaceNothingEither() throws {
    try git("switch", "--quiet", "--orphan", "empty")
    try fixture.write("mine\n", to: "README.md")
    assertRefuses("README.md isn’t in Git", try checkOut("main", .here))
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("README.md"))
    try checkOut("main", .here)
  }

  func testNothingIsMergedIntoWhatIsUnfinished() throws {
    try makeConflict()
    XCTAssertEqual(try merge("side"), .conflicts)
    assertRefuses("Solve the conflicts that are here first", try merge("side"))
    try git("merge", "--abort")
    XCTAssertThrowsError(try fixtureGit(["rebase", "side"], at: fixture.repository))
    try fixture.write("solved\n", to: "file")
    try fixture.write("new\n", to: "new")
    try git("add", "file", "new")
    for method in MergeMethod.allCases { assertRefuses("A rebase is unfinished here", try merge("main", by: method)) }
    XCTAssertEqual(try unfinished()?.kind, .rebase)
    XCTAssertEqual(try git("show", ":file"), "solved")
    XCTAssertEqual(try git("show", ":new"), "new")
  }

  func testWhatIsStagedStaysWhenGitWouldPutItAsideByItself() throws {
    try makeBranches()
    try git("branch", "behind", "HEAD~1")
    try git("config", "merge.autoStash", "true")
    try git("config", "rebase.autoStash", "true")
    for branch in ["main", "behind"] {
      try git("switch", "--quiet", branch)
      try git("branch", "--quiet", "--set-upstream-to=side")
      try fixture.write("staged\n", to: "README.md")
      try git("add", "README.md")
      try fixture.write("later\n", to: "README.md")
      assertRefuses("uncommitted changes", try merge("side", by: .rebase))
      if branch == "behind" { guard case .moved = try pull() else { return XCTFail("It wasn’t moved on") } }
      XCTAssertEqual(try git("show", ":README.md"), "staged")
      XCTAssertEqual(text("README.md"), "later\n")
      XCTAssertEqual(try stashes(), [])
      try git("reset", "--quiet", "--hard")
    }
  }

  func testSquashingWorksWhereGitAlwaysMakesACommitForAMerge() throws {
    try makeBranches()
    for setting in ["false", "only"] {
      try git("config", "merge.ff", setting)
      guard case .staged(let change, _) = try merge("side", by: .squash) else { return XCTFail("Nothing was staged") }
      try undo(change)
    }
  }

  func testRebasingLeavesOtherBranchesWhereTheyAre() throws {
    try makeBranches()
    try git("branch", "between")
    try fixture.write("more\n", to: "more")
    try fixture.commit("More")
    try git("config", "rebase.updateRefs", "true")
    let before = try fixture.hash("between")
    _ = try merged("side", by: .rebase)
    XCTAssertEqual(try fixture.hash("between"), before)
  }

  // MARK: Conflicts

  func testConflictsAreSolvedOneByOne() throws {
    try makeConflict()
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(
      try unfinished(), try UnfinishedMerge(kind: .merge, source: "side", message: "Merge branch 'side'", commit: fixture.hash("side")))
    let found = try parts("file")
    XCTAssertEqual(found, [.init(line: 2, ours: ["main"], theirs: ["side"]), .init(line: 12, ours: ["main too"], theirs: ["side too"])])
    let solve = { [self] (part: FileConflict.Part, choice: ConflictChoice) in
      try writer.solve(part, with: choice, in: file("file"), at: self.place.path, in: self.place.workspaces)
    }
    let first = try solve(found[0], .both)
    XCTAssertEqual(try parts("file").map(\.line), [9])
    XCTAssertEqual(try fixture.reader.solvedConflicts(at: place.path, in: place.workspaces), [])
    assertRefuses("has changed in the meantime", try solve(found[0], .ours))
    let second = try solve(try parts("file")[0], .theirs)
    XCTAssertEqual(text("file"), "1\nmain\nside\n3\n4\n5\n6\n7\nside too\n9\n")
    XCTAssertEqual(try status(), ["M  file", "A  new"], "It is staged once nothing is left to solve")
    XCTAssertEqual(try fixture.reader.solvedConflicts(at: place.path, in: place.workspaces), ["file"])
    assertRefuses("is solved already", try conflict("file"))

    try undo(second)
    XCTAssertEqual(try parts("file").map(\.line), [9])
    XCTAssertEqual(try status(), ["UU file", "A  new"])
    try undo(first)
    XCTAssertEqual(try parts("file"), found)
    try writer.cancel(try XCTUnwrap(unfinished()), at: place.path, in: place.workspaces)
    XCTAssertEqual(try status(), [])
    XCTAssertNil(try unfinished())
  }

  func testAConflictIsNotSolvedThroughALink() throws {
    try fixture.write("before\n", to: "folder/file")
    try fixture.commit("Before")
    try git("branch", "side")
    for branch in ["side", "main"] {
      try git("switch", "--quiet", branch)
      try fixture.write("\(branch)\n", to: "folder/file")
      try fixture.commit(branch)
    }
    XCTAssertEqual(try merge("side"), .conflicts)
    let part = try XCTUnwrap(parts("folder/file").first)
    let (folder, outside) = (fixture.repository.appendingPathComponent("folder"), fixture.root.appendingPathComponent("outside"))
    try FileManager.default.moveItem(at: folder, to: outside)
    let marked = try Data(contentsOf: outside.appendingPathComponent("file"))
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
    XCTAssertThrowsError(try writer.solve(part, with: .ours, in: file("folder/file"), at: place.path, in: place.workspaces))
    XCTAssertThrowsError(try writer.choose(.ours, for: file("folder/file"), at: place.path, in: place.workspaces))
    XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("file")), marked)
  }

  func testUndoingASolvedConflictKeepsWhatWasWrittenSince() throws {
    try makeConflict()
    _ = try merge("side")
    let url = fixture.repository.appendingPathComponent("file")
    try FileManager.default.setAttributes([.posixPermissions: 0o754], ofItemAtPath: url.path)
    let change = try writer.solve(parts("file")[0], with: .ours, in: file("file"), at: place.path, in: place.workspaces)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o754)
    try fixture.write("by hand\n", to: "file")
    XCTAssertEqual(try conflict("file"), .edited)
    assertRefuses("has changed since", try undo(change))
    XCTAssertEqual(text("file"), "by hand\n")
  }

  func testAFileStaysAsItIsWhileAnotherProgramHasTheIndex() throws {
    try makeConflict()
    XCTAssertEqual(try merge("side"), .conflicts)
    let lock = fixture.repository.appendingPathComponent(".git/index.lock")
    let solve = { [self] in
      try writer.solve(parts("file")[0], with: .ours, in: file("file"), at: self.place.path, in: self.place.workspaces)
    }
    let choose = { [self] in try writer.choose(.ours, for: file("file"), at: self.place.path, in: self.place.workspaces) }
    _ = try solve()
    try fixture.write("by hand\n" + XCTUnwrap(text("file")), to: "file")
    let edited = text("file")
    for change in [solve, choose] {
      try fixture.write("", to: ".git/index.lock")
      assertRefuses("Another program is changing", try change())
      XCTAssertEqual(text("file"), edited)
      try FileManager.default.removeItem(at: lock)
      let step = try change()
      let solved = text("file")
      try fixture.write("", to: ".git/index.lock")
      assertRefuses("Another program is changing", try undo(step))
      XCTAssertEqual(text("file"), solved)
      try FileManager.default.removeItem(at: lock)
      try undo(step)
      XCTAssertEqual(text("file"), edited)
      XCTAssertEqual(try status(), ["UU file", "A  new"])
    }
  }

  func testAFileThatCannotGoBackIsNamedWithItsFolder() throws {
    try makeConflict()
    XCTAssertEqual(try merge("side"), .conflicts)
    let folder = fixture.repository
    let writer = writer.answering { arguments in
      guard arguments.contains("--ours") else { return nil }
      // A folder that somebody puts there can’t be replaced with a file.
      try? FileManager.default.createDirectory(at: folder.appendingPathComponent("file/inside"), withIntermediateDirectories: true)
      return 1
    }
    XCTAssertThrowsError(try writer.choose(.ours, for: file("file"), at: place.path, in: place.workspaces)) { error in
      let text = error.localizedDescription
      XCTAssertTrue(text.contains("told to fail") && text.contains("file couldn’t be put back. It is in "), text)
      XCTAssertTrue(text.contains(folder.lastPathComponent + "/.git/logbook-discarded/"), text)
    }
  }

  func testAConflictInARepositoryInsideIsLeftToGit() throws {
    let inner = fixture.repository.appendingPathComponent("inner")
    try fixtureGit(["init", "--quiet", "--initial-branch=main", inner.path], at: fixture.repository)
    for (name, value) in [("user.name", "Test"), ("user.email", "test@example.com")] { try git("config", name, value, at: inner) }
    let commit = { [self] (name: String) in
      try git("commit", "--quiet", "--allow-empty", "-m", name, at: inner)
      try fixture.commit(name)
    }
    try commit("Before")
    try git("branch", "side")
    try commit("Main")
    try git("switch", "--quiet", "side")
    try git("reset", "--quiet", "--hard", "HEAD~1", at: inner)
    try commit("Side")
    try git("switch", "--quiet", "main")
    XCTAssertEqual(try merge("side"), .conflicts)
    assertRefuses("is a repository of its own", try writer.choose(.ours, for: file("inner"), at: place.path, in: place.workspaces))
    XCTAssertTrue(FileManager.default.fileExists(atPath: inner.appendingPathComponent(".git").path))
  }

  func testAWholeFileIsChosenWhereLinesCannotBe() throws {
    try fixture.write(Data([0, 1]), to: "picture")
    for name in ["ours gone", "theirs gone"] { try fixture.write("before\n", to: name) }
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try fixture.write(Data([0, 2]), to: "picture")
    try fixture.write("side\n", to: "ours gone")
    try git("rm", "--quiet", "theirs gone")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    try fixture.write(Data([0, 3]), to: "picture")
    try fixture.write("main\n", to: "theirs gone")
    try git("rm", "--quiet", "ours gone")
    try fixture.commit("Main")
    XCTAssertEqual(try merge("side"), .conflicts)
    let before = try status()
    XCTAssertEqual(try conflict("picture"), .whole(hasOurs: true, hasTheirs: true))
    XCTAssertEqual(try conflict("ours gone"), .whole(hasOurs: false, hasTheirs: true))
    XCTAssertEqual(try conflict("theirs gone"), .whole(hasOurs: true, hasTheirs: false))

    let choose = { [self] (side: FileConflict.Side, name: String) in
      try writer.choose(side, for: file(name), at: place.path, in: place.workspaces)
    }
    try fixture.write("by hand\n", to: "ours gone")
    for (side, name, result) in [
      (FileConflict.Side.theirs, "picture", "\0\u{2}"), (.ours, "picture", "\0\u{3}"), (.ours, "ours gone", nil),
      (.theirs, "ours gone", "side\n"), (.ours, "theirs gone", "main\n"), (.theirs, "theirs gone", nil),
    ] {
      let kept = text(name)
      let change = try choose(side, name)
      XCTAssertEqual(text(name), result, name)
      XCTAssertFalse(try status().contains { $0.hasSuffix(name) && "UD".contains($0.prefix(2).last ?? " ") }, name)
      assertRefuses("is solved already", try choose(.ours, name))
      try undo(change)
      XCTAssertEqual(text(name), kept, name)
      XCTAssertEqual(try status(), before, name)
    }
  }

  func testAFileThatBothSidesRenamedIsDeletedAndComesBack() throws {
    try fixture.write("1\n2\n3\n4\n5\n", to: "old")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try git("mv", "old", "theirs")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    try git("mv", "old", "ours")
    try fixture.commit("Main")
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(try conflict("old"), .whole(hasOurs: false, hasTheirs: false))
    let before = try status()
    let change = try writer.choose(.ours, for: file("old"), at: place.path, in: place.workspaces)
    XCTAssertEqual(before.filter { $0.hasSuffix(" old") }, ["DD old"])
    XCTAssertEqual(try status(), before.filter { !$0.hasSuffix(" old") })
    try undo(change)
    XCTAssertEqual(try status(), before)
  }

  func testAConflictAboutALinkIsSolvedAsAWhole() throws {
    let link = fixture.repository.appendingPathComponent("link")
    let lead = { (target: String) in
      try? FileManager.default.removeItem(at: link)
      try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
      try self.fixture.commit(target)
    }
    _ = try lead("before")
    try git("switch", "--quiet", "--create", "side")
    _ = try lead("side")
    try git("switch", "--quiet", "main")
    _ = try lead("main")
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(try conflict("link"), .whole(hasOurs: true, hasTheirs: true))
    _ = try writer.choose(.theirs, for: file("link"), at: place.path, in: place.workspaces)
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "side")
  }

  func testLookingAtABranchStartsNoProgramOfTheRepository() throws {
    try makeConflict()
    try fixture.write("file merge=mine\n", to: ".gitattributes")
    try fixture.commit("Attributes")
    try git("config", "merge.mine.driver", "touch started; false")
    XCTAssertEqual(try preview("side"), MergePreview(commitCount: 1, fileCount: 2, conflicts: nil))
    let comparison = try fixture.reader.comparison(of: fixture.hash("side"), with: "main", at: place.path, in: place.workspaces, limit: 9)
    XCTAssertNil(comparison.conflicts)
    XCTAssertNil(text("started"))
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertNotNil(text("started"), "The user asked for this one")
  }

  func testTheComparisonSaysWhatMergingTheNewestDefaultBranchConflictsIn() throws {
    try fixture.write("before\n", to: "file")
    let base = try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "work")
    try fixture.write("work\n", to: "file")
    try fixture.commit("Work")
    let conflicts = { [self] in
      try fixture.reader.comparison(of: fixture.hash("work"), with: "main", at: place.path, in: place.workspaces, limit: 9).conflicts
    }
    try git("update-ref", "refs/remotes/origin/main", base)
    XCTAssertEqual(try conflicts(), [])
    try git("switch", "--quiet", "main")
    try fixture.write("main\n", to: "file")
    let newer = try fixture.commit("Main")
    try git("switch", "--quiet", "work")
    XCTAssertEqual(try conflicts(), ["file"], "Only the branch here has it")
    try git("update-ref", "refs/remotes/origin/main", newer)
    try git("branch", "--quiet", "--force", "main", base)
    XCTAssertEqual(try conflicts(), ["file"], "Only the remote has it")
  }

  func testMarksAreReadAsGitWritesThem() {
    let conflicted = { (text: String) in ConflictedText(Data(text.utf8)) }
    let read = { (text: String) in conflicted(text).shown }
    XCTAssertEqual(
      read("a\r\n<<<<<<< HEAD\r\nb\r\n||||||| 1234567\r\nold\r\n=======\r\n>>>>>>> side\r\n"), [.init(line: 2, ours: ["b\r"], theirs: [])],
      "With what both had before")
    let whole = "<<<<<<< a\nx\n=======\ny\n>>>>>>> b\n"
    XCTAssertFalse(conflicted(whole + "Heading\n=======\n").isUnclear)
    let remains = ["<<<<<<< HEAD\na\n", "a\n=======\nb\n>>>>>>> side\n", "<<<<<<< a\n>>>>>>> b\n", "||||||| a\n"]
    for text in remains {
      XCTAssertEqual(read(text), [], text)
      for text in [text, whole + text] { XCTAssertTrue(conflicted(text).isUnclear, text) }
    }
    for text in [
      "<<<<<<< a\nx\n<<<<<<< b\ny\n=======\n>>>>>>> c", "<<<<<<< a\n=======\n||||||| b\n>>>>>>> c",
      "<<<<<<< a\n||||||| b\n||||||| c\n=======\n>>>>>>> d", "<<<<<<< a\n=======\n>>>>>>> quoted\nx\n>>>>>>> b\n",
    ] { XCTAssertTrue(conflicted(text).isUnclear, text) }
    let long = "<<<<<<<<< a\nx\n>>>>>>> quoted\n=========\ny\n>>>>>>>>> b\n"
    XCTAssertEqual(read(long), [], "These aren’t as long as Git makes them here")
    XCTAssertEqual(ConflictedText(Data(long.utf8), markLength: 9).shown, [.init(line: 1, ours: ["x", ">>>>>>> quoted"], theirs: ["y"])])
    let text = ConflictedText(Data("<<<<<<<\na\n||||||| b\nold\n=======\nc\n>>>>>>> d".utf8))
    XCTAssertEqual([ConflictChoice.ours, .theirs, .both].map { text.solving(0, with: $0) }, ["a", "c", "a\nc"].map { Data($0.utf8) })
  }

  private func cancel(_ unfinished: UnfinishedMerge) throws { try writer.cancel(unfinished, at: place.path, in: place.workspaces) }

  func testCancellingKeepsWhatIsNotAPartOfIt() throws {
    try makeConflict()
    let side = try fixture.hash("side")
    for command in [["merge"], ["cherry-pick"], ["rebase"], ["merge", "--squash"]] {
      try git("branch", "--force", "side", side)
      XCTAssertThrowsError(try fixtureGit(command + ["side"], at: fixture.repository))
      let unfinished = try XCTUnwrap(unfinished())
      try fixture.write("other\n", to: "other")
      try git("add", "other")
      assertRefuses("other has other changes", try cancel(unfinished))
      XCTAssertEqual(text("other"), "other\n")
      try git("reset", "--quiet", "other")
      if unfinished.kind == .rebase {
        try fixture.write("changed\n", to: "README.md")
        assertRefuses("README.md has other changes, which would be lost as well. Discard them", try cancel(unfinished))
        try git("checkout", "--quiet", "README.md")
      }
      try cancel(unfinished)
      XCTAssertEqual(try status(), ["?? other"], "\(command)")
    }
    try fixture.write("later\n", to: "file")
    try fixture.commit("Later")
    XCTAssertThrowsError(try fixtureGit(["revert", "HEAD~1"], at: fixture.repository))
    try fixture.write("another\n", to: "another")
    try git("add", "another")
    assertRefuses("another has other changes", try cancel(XCTUnwrap(unfinished())))
  }

  func testOnlyWhatTheUserWasAskedAboutIsCancelled() throws {
    try makeConflict()
    XCTAssertEqual(try merge("side"), .conflicts)
    let asked = try XCTUnwrap(unfinished())
    try git("merge", "--abort")
    try git("branch", "--move", "side", "another")
    assertRefuses("has changed in the meantime", try cancel(asked))
    XCTAssertEqual(try merge("another"), .conflicts)
    assertRefuses("has changed in the meantime", try cancel(asked))
    XCTAssertEqual(try unfinished()?.source, "another")

    // The same branch, with a commit that it didn’t have then.
    for method in [MergeMethod.merge, .squash] {
      if method == .squash { XCTAssertEqual(try merge("another", by: .squash), .conflicts) }
      let asked = try XCTUnwrap(unfinished())
      try git("reset", "--quiet", "--merge")
      try git("switch", "--quiet", "another")
      try fixture.write("\(method)\n", to: "more")
      try fixture.commit("More")
      try git("switch", "--quiet", "main")
      XCTAssertEqual(try merge("another", by: method), .conflicts)
      assertRefuses("has changed in the meantime", try cancel(asked))
      try cancel(XCTUnwrap(unfinished()))
    }
  }

  func testAFileThatWasRenamedHereIsAPartOfWhatIsMergedIntoIt() throws {
    try makeConflict()
    try git("switch", "--quiet", "side")
    try fixture.write("1\n2\n3\n4\n5\n6\n7\n8\n9\n", to: "old")
    try fixture.commit("Add another")
    try git("switch", "--quiet", "--create", "more")
    try fixture.write("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", to: "old")
    try fixture.write("more\n", to: "new")
    try fixture.commit("Change both")
    try git("switch", "--quiet", "side")
    try git("mv", "old", "renamed")
    try fixture.write("here\n", to: "new")
    try fixture.commit("Rename one and change the other")
    XCTAssertEqual(try merge("more"), .conflicts)
    XCTAssertEqual(try status(), ["UU new", "M  renamed"])
    try cancel(XCTUnwrap(unfinished()))
    XCTAssertEqual(try status(), [])
  }

  func testALineThatLooksLikeAMarkLeavesTheConflictToTheEditor() throws {
    let marked = { (ours: String, theirs: String) in ConflictedText(Data("<<<<<<< a\n\(ours)\n=======\n\(theirs)\n>>>>>>> b\n".utf8)) }
    XCTAssertTrue(marked("Install\n=======\nmore", "x").isUnclear)
    XCTAssertTrue(marked("x", "Install\n=======\nmore").isUnclear)
    XCTAssertFalse(marked("Install\n======\nmore", "x").isUnclear)
    XCTAssertFalse(ConflictedText(Data("Install\n=======\n<<<<<<< a\nx\n=======\ny\n>>>>>>> b\n".utf8)).isUnclear)
    try fixture.write("Title\n", to: "file")
    try fixture.commit("Before")
    try git("switch", "--quiet", "--create", "side")
    try fixture.write("Side\n", to: "file")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    try fixture.write("Install\n=======\n", to: "file")
    try fixture.commit("Main")
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(try conflict("file"), .unclear)
    try fixture.write("Install\n=======\n", to: "file")
    XCTAssertEqual(try conflict("file"), .edited)
  }

  func testMarksAreAsLongAsTheRepositorySays() throws {
    try fixture.write("file conflict-marker-size=9\n", to: ".gitattributes")
    try makeConflict()
    XCTAssertEqual(try preview("side").conflicts, [.init(path: "file", partCount: 2)])
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertTrue(try XCTUnwrap(text("file")).contains("<<<<<<<<< HEAD"))
    XCTAssertEqual(try parts("file").map(\.ours), [["main"], ["main too"]])
  }

  func testALineOfThisSideIsNotTakenForTheMarkOfWhatWasBefore() throws {
    try fixture.write("before\n", to: "file")
    try fixture.commit("Before")
    try git("branch", "side")
    for (branch, text) in [("main", "a\n||||||| b\nc\n"), ("side", "side\n")] {
      try git("switch", "--quiet", branch)
      try fixture.write(text, to: "file")
      try fixture.commit(branch)
    }
    try git("switch", "--quiet", "main")
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(try conflict("file"), .unclear)
    try git("merge", "--abort")
    try git("switch", "--quiet", "side")
    try git("config", "merge.conflictStyle", "diff3")
    try fixture.write("another\n", to: "file")
    try fixture.commit("Another")
    try git("switch", "--quiet", "--create", "other", "side~1")
    try fixture.write("other\n", to: "file")
    try fixture.commit("Other")
    XCTAssertEqual(try merge("side"), .conflicts)
    XCTAssertEqual(try parts("file").map { [$0.ours, $0.theirs] }, [[["other"], ["another"]]])
  }

  func testOtherUnfinishedWorkIsRecognizedAndCancelled() throws {
    try makeConflict()
    let side = try fixture.hash("side")
    let before = try fixture.hash("HEAD")
    for (command, kind) in [("cherry-pick", UnfinishedMerge.Kind.cherryPick), ("rebase", .rebase), ("merge --squash", .squash)] {
      XCTAssertThrowsError(try fixtureGit(command.split(separator: " ").map(String.init) + ["side"], at: fixture.repository))
      let unfinished = try XCTUnwrap(unfinished(), command)
      XCTAssertEqual(unfinished.kind, kind)
      XCTAssertEqual(unfinished.commit, kind == .rebase ? before : side)
      if kind == .cherryPick {
        XCTAssertEqual(unfinished, .init(kind: kind, source: String(side.prefix(7)), message: "Side", commit: side))
      }
      try writer.cancel(unfinished, at: place.path, in: place.workspaces)
      XCTAssertEqual(try fixture.hash("HEAD"), before, command)
      XCTAssertEqual(try status(), [], command)
    }
    try fixture.write("later\n", to: "file")
    try fixture.commit("Later")
    XCTAssertThrowsError(try fixtureGit(["revert", "HEAD~1"], at: fixture.repository))
    let unfinished = try XCTUnwrap(unfinished())
    XCTAssertEqual(unfinished.kind, .revert)
    try writer.cancel(unfinished, at: place.path, in: place.workspaces)
    XCTAssertEqual(try status(), [])
  }

  // MARK: Branches

  private func createBranch(_ name: String, from start: Branch.Reference = .init(name: "main"), _ destination: BranchDestination) throws {
    try writer.createBranch(name, from: start, checkedOut: destination, at: place.path, in: place.workspaces)
  }

  private func checkOut(_ name: String, _ destination: BranchDestination) throws {
    try writer.checkOut(name, destination, at: place.path, in: place.workspaces)
  }

  func testBranchesAreMadeWhereTheyAreWanted() throws {
    try fixture.write("mine\n", to: "mine")
    try createBranch("quiet", .nowhere)
    XCTAssertEqual(try git("branch", "--show-current"), "main")
    try createBranch("here", from: .init(name: "origin/main", isRemote: true), .here)
    XCTAssertEqual(try git("branch", "--show-current"), "here")
    XCTAssertEqual(text("mine"), "mine\n")
    XCTAssertEqual(try git("for-each-ref", "--format=%(upstream)", "refs/heads/here", "refs/heads/quiet"), "", "Neither follows a branch")
    for name in ["-f", "a..b", "@{-1}", "", "a b"] { assertRefuses("can’t be the name of a branch", try createBranch(name, .nowhere)) }
    assertRefuses("already exists", try createBranch("quiet", .nowhere))

    try theirs("new\n", branch: "feature/x")
    try git("fetch", "--quiet")
    try createBranch("feature/x", from: .init(name: "origin/feature/x", isRemote: true), .nowhere)
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "feature/x@{upstream}"), "origin/feature/x")
    try checkOut("feature/x", .here)
    XCTAssertEqual(text("theirs"), "new\n")
    assertRefuses("invalid reference: gone", try checkOut("gone", .here))

    try checkOut("quiet", .worktree(folder: ".trees", name: "quiet"))
    XCTAssertEqual(try git("branch", "--show-current", at: fixture.repository.appendingPathComponent(".trees/quiet")), "quiet")
    assertRefuses("already used by worktree", try checkOut("quiet", .here))
  }

  func testAHookThatFailsAfterwardsDoesNotHideWhatIsCheckedOut() throws {
    try git("branch", "other")
    try addHook("post-checkout", "echo 'Not installed' >&2\nexit 3")
    try createBranch("new", .here)
    XCTAssertEqual(try git("branch", "--show-current"), "new")
    try checkOut("other", .here)
    XCTAssertEqual(try git("branch", "--show-current"), "other")
    try checkOut("new", .worktree(folder: ".trees", name: "new"))
    try createBranch("newer", .worktree(folder: ".trees", name: "newer"))
    XCTAssertEqual(try git("branch", "--show-current", at: fixture.repository.appendingPathComponent(".trees/newer")), "newer")
    assertRefuses("already exists", try createBranch("newest", .worktree(folder: ".trees", name: "newer")))
    assertRefuses("already exists", try createBranch("other", .here))
  }

  func testAWorktreeThatCouldNotBeFilledLeavesNoBranchBehind() throws {
    try fixture.write("file filter=broken\n", to: ".gitattributes")
    try fixture.write("text\n", to: "file")
    try fixture.commit("Before")
    for (name, value) in [("clean", "cat"), ("smudge", "false"), ("required", "true")] { try git("config", "filter.broken." + name, value) }
    let worktree = BranchDestination.worktree(folder: ".trees", name: "new")
    assertRefuses("smudge filter broken failed", try createBranch("new", worktree))
    XCTAssertEqual(try git("branch", "--list", "new"), "")
    let withoutDeleting = writer.answering { $0.contains("--delete") ? 128 : nil }
    assertRefuses(
      "smudge filter broken failed",
      try withoutDeleting.createBranch("new", from: .init(name: "main"), checkedOut: worktree, at: place.path, in: place.workspaces))
    assertRefuses("already exists", try createBranch("new", worktree))
    XCTAssertEqual(try git("branch", "--list", "--format=%(refname:short)", "new"), "new", "It was there before")
    try git("branch", "--delete", "new")
    try git("config", "filter.broken.smudge", "git update-ref refs/heads/new $(git commit-tree -m Theirs -p HEAD 'HEAD^{tree}'); false")
    assertRefuses("smudge filter", try createBranch("new", worktree))
    XCTAssertEqual(try git("show", "-s", "--format=%s", "new"), "Theirs", "Somebody has used it by now")
    try git("branch", "--delete", "--force", "new")
    try git("config", "filter.broken.smudge", "cat")
    try createBranch("new", worktree)
    XCTAssertEqual(try git("branch", "--show-current", at: fixture.repository.appendingPathComponent(".trees/new")), "new")
  }

  func testAWorktreeInsideTheRepositoryIsNoChangeOfIt() throws {
    try createBranch("feature/one", .worktree(folder: ".work[1]/trees", name: "one"))
    try createBranch("two", .worktree(folder: ".work[1]/trees", name: "two"))
    XCTAssertEqual(try status(), [])
    let exclude = try String(contentsOf: fixture.repository.appendingPathComponent(".git/info/exclude"), encoding: .utf8)
    XCTAssertEqual(exclude.components(separatedBy: "trees").count, 2, "It is noted once")
    XCTAssertEqual(try git("branch", "--show-current", at: fixture.repository.appendingPathComponent(".work[1]/trees/one")), "feature/one")

    try writer.createBranch(
      "from-another", from: .init(name: "two"), checkedOut: .worktree(folder: ".work[1]/trees", name: "three"),
      at: place.path + "/.work[1]/trees/two", in: place.workspaces)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: place.path + "/.work[1]/trees/three/README.md"), "Worktrees don’t go into each other")

    try fixture.write("/ignored/\n", to: ".gitignore")
    try fixture.commit("Ignore")
    try createBranch("four", .worktree(folder: "ignored", name: "four"))
    XCTAssertFalse(
      try String(contentsOf: fixture.repository.appendingPathComponent(".git/info/exclude"), encoding: .utf8).contains("ignored"))
    let outside = fixture.root.appendingPathComponent("outside").path
    try createBranch("five", .worktree(folder: outside, name: "five"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/five/README.md"))
  }

  // MARK: Stashes

  private func stashes() throws -> [Stash] { try fixture.reader.stashes(at: place.path, in: place.workspaces) }
  private func stash(_ message: String = "") throws -> UndoableChange { try writer.stash(message, at: place.path, in: place.workspaces) }

  func testChangesArePutAsideAndComeBack() throws {
    assertRefuses("nothing to put aside", try stash())
    try fixture.write("changed\n", to: "README.md")
    try fixture.write("new\n", to: "new")
    try git("add", "README.md")
    let change = try stash("Try it")
    XCTAssertEqual(try status(), [])
    XCTAssertEqual(try stashes().map(\.message), ["Try it"])
    assertRefuses("nothing to put aside", try stash())
    try undo(change)
    XCTAssertEqual(try status(), ["M  README.md", "?? new"])
    XCTAssertEqual(try stashes(), [])
  }

  @discardableResult private func apply(_ stash: Stash, deleting: Bool = false) throws -> StashOutcome {
    try writer.apply(stash, deleting: deleting, at: place.path, in: place.workspaces)
  }

  func testApplyingAStashKeepsWhatIsStaged() throws {
    for name in ["aside", "mine"] { try fixture.write("old\n", to: name) }
    try fixture.commit("Before")
    try fixture.write("aside\n", to: "aside")
    try git("add", "aside")
    _ = try stash()
    try fixture.write("staged\n", to: "mine")
    try git("add", "mine")
    try fixture.write("later\n", to: "mine")
    XCTAssertEqual(try apply(stashes()[0]), .applied)
    XCTAssertEqual(text("aside"), "aside\n")
    XCTAssertEqual(try git("show", ":mine"), "staged")
    XCTAssertEqual(text("mine"), "later\n")
  }

  func testAStashThatDoesNotFitIsNotAppliedByHalves() throws {
    try fixture.write("aside\n", to: "README.md")
    for name in ["a", "b"] { try fixture.write("aside\n", to: name) }
    let change = try stash()
    try fixture.write("mine\n", to: "b")
    assertRefuses("b is there already", try apply(stashes()[0]))
    assertRefuses("b has changed since", try undo(change))
    XCTAssertEqual(try status(), ["?? b"])
    XCTAssertEqual(text("b"), "mine\n")
    try git("add", "b")
    assertRefuses("b is there already", try apply(stashes()[0]))
  }

  func testAFileThatGitIgnoresIsNotReplacedByAStash() throws {
    try fixture.write("aside\n", to: "secret")
    try git("add", "secret")
    let change = try stash()
    try fixture.write("/secret\n", to: ".git/info/exclude")
    try fixture.write("mine\n", to: "secret")
    assertRefuses("secret isn’t in Git", try apply(stashes()[0]))
    assertRefuses(
      "secret isn’t in Git",
      try writer.answering { $0[0] == "merge-tree" ? 129 : nil }.apply(stashes()[0], deleting: false, at: place.path, in: place.workspaces))
    assertRefuses("secret isn’t in Git", try undo(change))
    XCTAssertEqual(text("secret"), "mine\n")
  }

  func testAStashIsOnlyTakenBackWhereNothingChangedSince() throws {
    try fixture.write("old\n", to: "other")
    try fixture.commit("Before")
    try fixture.write("aside\n", to: "README.md")
    try git("add", "README.md")
    try fixture.write("later\n", to: "README.md")
    let change = try stash()
    try fixture.write("staged\n", to: "other")
    try git("add", "other")
    assertRefuses("Something else is staged by now", try undo(change))
    XCTAssertEqual(try git("show", ":other"), "staged")
    try git("reset", "--quiet")
    try fixture.write("theirs\n", to: "README.md")
    assertRefuses("README.md has changed since", try undo(change))
    try git("commit", "--quiet", "-m", "Theirs", "README.md")
    assertRefuses("README.md has changed since", try undo(change))
    XCTAssertEqual(try status(), [" M other"])
    try git("reset", "--quiet", "--keep", "HEAD~1")
    try undo(change)
    XCTAssertEqual(try status(), ["MM README.md", " M other"])
    XCTAssertEqual(try git("show", ":README.md"), "aside")
    XCTAssertEqual(try stashes(), [])

    // Only what is staged is different in this one.
    try git("checkout", "--quiet", "HEAD", "--", "README.md")
    try fixture.write("staged\n", to: "README.md")
    try git("add", "README.md")
    try fixture.write("initial\n", to: "README.md")
    let staged = try stash()
    try fixture.write("theirs\n", to: "README.md")
    try git("commit", "--quiet", "-m", "Theirs", "README.md")
    assertRefuses("README.md has changed since", try undo(staged))
    try git("stash", "drop", "--quiet")

    try fixture.write("again\n", to: "README.md")
    let again = try stash()
    _ = try writer.delete(stashes()[0], at: place.path, in: place.workspaces)
    assertRefuses("no longer exists", try undo(again))
    XCTAssertEqual(try status(), [])
  }

  func testAStashIsAppliedOnABranchWithoutTheCommitItWasMadeOn() throws {
    try git("branch", "own")
    try fixture.write("theirs\n", to: "secret")
    try fixture.commit("Add a secret")
    try fixture.write("changed\n", to: "README.md")
    _ = try stash()
    try checkOut("own", .here)
    try fixture.write("secret\n", to: ".git/info/exclude")
    try fixture.write("mine\n", to: "secret")
    _ = try apply(stashes()[0])
    XCTAssertEqual(text("README.md"), "changed\n")
    XCTAssertEqual(text("secret"), "mine\n", "The stash has no change of it")
  }

  func testAFileThatWasOnlyTouchedHasNotChanged() throws {
    // To Git it has, as long as it doesn’t look into it, and without the filter it always has.
    for (name, value) in [("filter.upper.clean", "tr a-z A-Z"), ("filter.upper.smudge", "tr A-Z a-z"), ("diff.autoRefreshIndex", "false")] {
      try git("config", name, value)
    }
    try fixture.write("file filter=upper\n", to: ".gitattributes")
    try fixture.write("old\n", to: "file")
    try fixture.write("old\n", to: "other")
    try fixture.commit("Before")
    let touch = { (time: TimeInterval) in
      let path = self.fixture.repository.appendingPathComponent("file").path
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: path)
    }
    try fixture.write("new\n", to: "file")
    let change = try stash()
    try touch(1)
    try undo(change)
    XCTAssertEqual(text("file"), "new\n")
    _ = try stash()
    try touch(2)
    XCTAssertEqual(try apply(stashes()[0]), .applied)
    XCTAssertEqual(text("file"), "new\n")
    try git("reset", "--quiet", "--hard")

    try git("switch", "--quiet", "--create", "side")
    try fixture.write("side\n", to: "other")
    try fixture.commit("Side")
    try git("switch", "--quiet", "main")
    try fixture.write("main\n", to: "other")
    try fixture.commit("Main")
    XCTAssertThrowsError(try git("rebase", "side"))
    try touch(3)
    try cancel(XCTUnwrap(unfinished()))
    XCTAssertEqual(text("other"), "main\n")
    XCTAssertEqual(try status(), [])
  }

  func testAStashThatCanNotBeTriedFirstIsOnlyAppliedWhenGitIsTooOldForIt() throws {
    try fixture.write("aside\n", to: "README.md")
    _ = try stash()
    let apply = { (status: Int32) in
      try self.writer.answering { $0[0] == "merge-tree" ? status : nil }.apply(
        self.stashes()[0], deleting: false, at: self.place.path, in: self.place.workspaces)
    }
    assertRefuses("told to fail", try apply(128))
    XCTAssertEqual(text("README.md"), "initial\n")
    XCTAssertEqual(try apply(129), .applied)
    XCTAssertEqual(text("README.md"), "aside\n")
    try fixture.commit("Aside")
    try makeBranches()
    assertRefuses(
      "told to fail",
      try writer.answering { $0[0] == "merge-tree" ? 129 : nil }.merge(
        .init(name: "side"), into: "main", by: .merge, at: place.path, in: place.workspaces))
  }

  func testAProgramThatHasTheIndexIsNamedAsTheReason() throws {
    try fixture.write("aside\n", to: "README.md")
    _ = try stash()
    try fixture.write("", to: ".git/index.lock")
    assertRefuses("Another program is changing what is staged here", try apply(stashes()[0]))
  }

  func testWhatAStashCouldNotBringBackIsNotPutAside() throws {
    for name in ["file", "folder/file", "kept"] { try fixture.write("old\n", to: name) }
    try fixture.commit("Before")
    let remove = { (name: String) in try FileManager.default.removeItem(at: self.fixture.repository.appendingPathComponent(name)) }

    try git("rm", "--quiet", "--cached", "file")
    assertRefuses("file is new where something was deleted", try stash())
    try git("reset", "--quiet")
    try remove("file")
    try fixture.write("new\n", to: "file/deeper/new")
    assertRefuses("file/deeper/new is new where something was deleted", try stash())
    try git("add", "--all")
    try undo(stash())
    XCTAssertEqual(text("file/deeper/new"), "new\n")
    try git("reset", "--quiet", "--hard")
    try remove("folder")
    try fixture.write("new\n", to: "folder")
    assertRefuses("folder is new where something was deleted", try stash())
    XCTAssertEqual(try stashes(), [])

    // Staged as new, and something else by now.
    try remove("folder")
    try git("checkout", "--quiet", "folder")
    try fixture.write("staged\n", to: "first")
    try fixture.write("staged\n", to: "second/file")
    try git("add", "first", "second")
    for name in ["first", "second"] { try remove(name) }
    try fixture.write("new\n", to: "first/file")
    assertRefuses("first/file is new where something was deleted", try stash())
    try git("rm", "--quiet", "--cached", "first")
    try fixture.write("new\n", to: "second")
    assertRefuses("second is new where something was deleted", try stash())
    try git("rm", "--quiet", "--cached", "second/file")
    for name in ["first", "second"] { try remove(name) }

    try remove("folder")
    try remove("kept")
    try fixture.write("new\n", to: "folder/new")
    try undo(stash())
    XCTAssertEqual(try status(), [" D folder/file", " D kept", "?? folder/new"])

    try git("switch", "--quiet", "--orphan", "empty")
    assertRefuses("There is no commit here yet", try stash())
  }

  func testAStashIsAppliedAndDeleted() throws {
    for name in ["first", "second", "third"] {
      try fixture.write("\(name)\n", to: "README.md")
      _ = try stash(name)
    }
    let second = try stashes()[1]
    XCTAssertEqual(try writer.apply(second, deleting: false, at: place.path, in: place.workspaces), .applied)
    XCTAssertEqual(text("README.md"), "second\n")
    assertRefuses("README.md has changes that aren’t staged", try apply(stashes()[0], deleting: true))
    XCTAssertEqual(try stashes().count, 3)
    try git("checkout", "--quiet", "README.md")
    XCTAssertEqual(try writer.apply(second, deleting: true, at: place.path, in: place.workspaces), .applied)
    XCTAssertEqual(try stashes().map(\.message), ["third", "first"])
    let change = try writer.delete(try stashes()[1], at: place.path, in: place.workspaces)
    XCTAssertEqual(try stashes().map(\.message), ["third"])
    try undo(change)
    XCTAssertEqual(try stashes().map(\.message), ["first", "third"])
    assertRefuses("no longer exists", try writer.delete(second, at: place.path, in: place.workspaces))
  }

  func testNothingIsPutAsideWhileSomethingIsMerged() throws {
    try makeBranches()
    try git("merge", "--quiet", "--no-ff", "--no-commit", "side")
    assertRefuses("Something is being merged here.", try stash())
    XCTAssertEqual(try unfinished()?.kind, .merge)
    try git("merge", "--abort")
    XCTAssertEqual(try stashes(), [])
  }

  func testAStashThatConflictsStays() throws {
    try fixture.write("aside\n", to: "README.md")
    try git("add", "README.md")
    _ = try stash()
    try fixture.write("later\n", to: "README.md")
    try fixture.commit("Later")
    XCTAssertEqual(try writer.apply(stashes()[0], deleting: true, at: place.path, in: place.workspaces), .conflicts)
    XCTAssertEqual(try stashes().count, 1)
    XCTAssertEqual(try parts("README.md").map(\.theirs), [["aside"]])
  }

  func testStagedChangesComeBackStagedBesideWhatWasCommittedSince() throws {
    try fixture.write("1\n2\n3\n4\n5\n6\n7\n8\n9\n", to: "file")
    try fixture.commit("Before")
    try fixture.write("1\n2\n3\n4\n5\n6\n7\n8\nnine\n", to: "file")
    try git("add", "file")
    _ = try stash()
    try fixture.write("one\n2\n3\n4\n5\n6\n7\n8\n9\n", to: "file")
    assertRefuses("has changes that aren’t staged", try writer.apply(stashes()[0], deleting: false, at: place.path, in: place.workspaces))
    try fixture.commit("Later")
    XCTAssertEqual(try writer.apply(stashes()[0], deleting: false, at: place.path, in: place.workspaces), .applied)
    XCTAssertEqual(text("file"), "one\n2\n3\n4\n5\n6\n7\n8\nnine\n")
    XCTAssertEqual(try fixtureGit(["diff", "--name-only"], at: fixture.repository), Data())
    XCTAssertEqual(try fixtureGit(["diff", "--cached", "--name-only"], at: fixture.repository), Data("file\n".utf8))
  }

  func testARepositoryInsideTheCheckoutStaysWhenChangesArePutAside() throws {
    let inner = fixture.repository.appendingPathComponent("inner")
    try initializeRepository(at: inner)
    try fixture.write("changed\n", to: "README.md")
    let change = try stash()
    XCTAssertEqual(try stashes().count, 1)
    XCTAssertTrue(FileManager.default.fileExists(atPath: inner.appendingPathComponent(".git/HEAD").path))
    try undo(change)
    XCTAssertEqual(text("README.md"), "changed\n")
    XCTAssertTrue(FileManager.default.fileExists(atPath: inner.appendingPathComponent("README.md").path))
  }

  func testAStashThatAnotherProgramMovedIsNotMistakenForIt() throws {
    for name in ["first", "second"] {
      try fixture.write("\(name)\n", to: "README.md")
      _ = try stash(name)
    }
    let wanted = try stashes()[0]
    var writer = writer
    let capture = writer.capture
    let (repository, pushed) = (fixture.repository, LockedValues<Bool>())
    writer.capture = { command in
      if command.arguments.starts(with: ["stash", "drop"]), pushed.values.isEmpty {
        pushed.append(true)
        try Data("theirs\n".utf8).write(to: repository.appendingPathComponent("README.md"))
        try runGit(["stash", "push", "--quiet", "--message", "theirs"], at: repository)
      }
      return try capture(command)
    }
    assertRefuses("Another program is changing the stashes", try writer.delete(wanted, at: place.path, in: place.workspaces))
    XCTAssertEqual(try stashes().count, 3, "The other one was put back")
    XCTAssertTrue(try stashes().contains { $0.id == wanted.id })
  }
}
