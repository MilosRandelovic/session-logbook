import XCTest

@testable import Logbook
@testable import LogbookCore

/// What the toolbar and its forms work out before they ask Git for anything.
final class CheckoutToolsTests: XCTestCase {
  private typealias Upstream = CheckoutStatus.Upstream
  private let settings = LogbookConfiguration.Settings()

  private func checkout(
    _ path: String, _ branch: String?, upstream: Upstream? = nil, ahead: Int? = nil, location: CheckoutStatus.Location = .inWorkspace
  ) -> CheckoutEntry {
    CheckoutEntry(
      status: CheckoutStatus(
        path: path, location: location, branch: branch, head: String(repeating: "a", count: 40), upstream: upstream, aheadOfDefault: ahead))
  }

  private func repository(_ checkouts: [CheckoutEntry], remotes: [String]? = ["origin"], defaultBranch: String? = "main") -> RepositoryEntry
  {
    RepositoryEntry(
      workspaceID: "w", path: "/r/app",
      status: RepositoryStatus(
        workspaceID: "w", path: "/r/app", defaultBranch: defaultBranch, remotes: remotes, checkouts: checkouts.map(\.status)),
      checkouts: checkouts)
  }

  private func tools(_ checkout: CheckoutEntry, remotes: [String]? = ["origin"]) -> [[CheckoutTools.Tool]] {
    let tools = CheckoutTools(of: checkout, in: repository([checkout], remotes: remotes))
    return [tools.exchange, tools.arrangement]
  }

  func testOffersWhatACheckoutCanDo() {
    let own = Upstream(name: "origin/main", ahead: 2, behind: 1)
    XCTAssertEqual(tools(checkout("/r/app", "main", upstream: own)), [[.commit, .pull(1), .push(2), .fetch], [.branch, .merge, .stash]])
    XCTAssertEqual(tools(checkout("/r/work", "work", ahead: 5)), [[.commit, .update, .publish(5)], [.branch, .merge, .stash, .cleanUp]])
    let gone = Upstream(name: "origin/work", ahead: 0, behind: 0, isGone: true)
    XCTAssertEqual(tools(checkout("/r/work", "work", upstream: gone))[0], [.commit, .update, .publish(0)])
    XCTAssertEqual(tools(checkout("/r/app", "main"))[0], [.commit, .publish(0), .fetch], "It can’t be updated from itself")
    XCTAssertEqual(tools(checkout("/r/app", "main"), remotes: []), [[.commit], [.branch, .merge, .stash]])
    XCTAssertEqual(tools(checkout("/r/app", "main"), remotes: nil)[0], [.commit], "Git couldn’t say")
    XCTAssertEqual(tools(checkout("/r/work", nil)), [[.commit, .fetch], [.branch, .stash, .cleanUp]])
    XCTAssertEqual(tools(checkout("/r/work", "work", location: .unreachable)), [[], [.cleanUp]])
    let empty = CheckoutEntry(status: CheckoutStatus(path: "/r/app", branch: "main", head: String(repeating: "0", count: 40)))
    XCTAssertEqual(tools(empty), [[.commit, .fetch], []])
  }

  // MARK: New branches

  private func branch(_ name: String, isRemote: Bool = false, upstream: Upstream? = nil, at time: TimeInterval = 0, isMerged: Bool = false)
    -> Branch
  {
    Branch(
      name: name, isRemote: isRemote, head: "h", upstream: upstream, lastCommitSubject: "", lastCommitAt: Date(timeIntervalSince1970: time),
      isMerged: isMerged)
  }

  func testAWorktreeIsNamedAfterTheLastPartOfItsBranch() {
    let main = checkout("/r/app", "main")
    let repository = repository([main, checkout("/r/app/.worktrees/drift", "fix/drift")])
    var new = NewBranch(name: " feature/log ", chosenStart: .init(name: "main"))
    let action = {
      new.action(
        in: repository, checkout: main, branches: [self.branch("taken"), self.branch("origin/new", isRemote: true)], settings: self.settings
      )
    }
    XCTAssertEqual(action(), .createBranch("feature/log", from: .init(name: "main"), .worktree(folder: ".worktrees", name: "log")))
    new.name = "feature/drift"
    XCTAssertEqual(
      action(), .createBranch("feature/drift", from: .init(name: "main"), .worktree(folder: ".worktrees", name: "feature-drift")))
    new.destination = .here
    XCTAssertEqual(action(), .createBranch("feature/drift", from: .init(name: "main"), .here))
    new.name = "origin/new"
    XCTAssertNotNil(action(), "A remote branch doesn’t take the name")
    for name in ["", " ", "taken"] {
      new.name = name
      XCTAssertNil(action(), name)
    }
    XCTAssertNil(NewBranch(name: "new").action(in: repository, checkout: main, branches: [], settings: settings), "It starts nowhere")
  }

  func testAWorktreeIsOnlyMadeWhereTheConfigurationSays() {
    let main = checkout("/r/app", "main")
    let repository = repository([main])
    var new = NewBranch(name: "new", chosenStart: .init(name: "main"))
    XCTAssertNil(new.action(in: repository, checkout: main, branches: [], settings: nil))
    XCTAssertEqual(new.explanation(in: repository, checkout: main, settings: nil), NewBranch.unknownWorktree)
    new.destination = .here
    XCTAssertNotNil(new.action(in: repository, checkout: main, branches: [], settings: nil))
  }

  func testSaysWhereABranchWillBe() {
    let (main, work) = (checkout("/r/app", "main"), checkout("/r/work", "work"))
    let repository = repository([main, work])
    var (new, settings) = (NewBranch(), settings)
    let text = { new.explanation(in: repository, checkout: $0, settings: settings) }
    XCTAssertEqual(text(main), "The worktree will be in .worktrees.")
    new.name = "feature/drift"
    (settings.worktrees, settings.workspace) = ("~/trees", "personal")
    XCTAssertEqual(text(main), "The worktree will be in ~/trees/drift, as config.yml says for personal.")
    new.destination = .here
    XCTAssertEqual(text(main), "The main checkout changes to the new branch. Uncommitted changes stay as they are.")
    XCTAssertEqual(text(work), "This worktree changes to the new branch. Uncommitted changes stay as they are.")
    new.destination = .nowhere
    XCTAssertEqual(text(work), "The branch is made, and every checkout stays as it is.")
  }

  func testABranchStartsAtTheDefaultOne() {
    let work = checkout("/r/app", "work")
    let start = { (branches: [Branch], name: String?) in
      NewBranch(name: "new").start(in: self.repository([work], defaultBranch: name), checkout: work, branches: branches)
    }
    let (main, copy, own) = (branch("main"), branch("origin/main", isRemote: true), branch("work"))
    XCTAssertEqual(start([own, copy, main], "main"), main.reference)
    XCTAssertEqual(start([own, copy], "main"), copy.reference)
    XCTAssertEqual(start([branch("a"), own], nil), own.reference)
    XCTAssertEqual(start([branch("a")], nil), .init(name: "a"))
    XCTAssertNil(start([], "main"))
    let state = { (ahead: Int, behind: Int, isHere: Bool) in
      [copy, self.branch("main", upstream: Upstream(name: "origin/main", ahead: ahead, behind: behind, isHere: isHere))]
    }
    XCTAssertEqual(start(state(0, 2, false), "main"), copy.reference, "Only older commits are here")
    XCTAssertEqual(start(state(1, 2, false), "main"), main.reference, "It would leave out a commit")
    XCTAssertEqual(start(state(0, 0, false), "main"), main.reference)
    XCTAssertEqual(start(state(0, 2, true), "main"), main.reference, "That is another branch on this Mac")
  }

  func testANewBranchGoesOnFromTheOneWithItsNameOnARemote() {
    let main = checkout("/r/app", "main")
    let repository = repository([main], remotes: ["origin", "fork"])
    let branches = [
      branch("main"), branch("origin/fix", isRemote: true), branch("fork/mine", isRemote: true), branch("gone/old", isRemote: true),
    ]
    var new = NewBranch(name: "fix", destination: .here)
    let action = { new.action(in: repository, checkout: main, branches: branches, settings: nil) }
    XCTAssertEqual(action(), .createBranch("fix", from: .init(name: "origin/fix", isRemote: true), .here))
    new.name = "mine"
    XCTAssertEqual(action(), .createBranch("mine", from: .init(name: "fork/mine", isRemote: true), .here))
    new.name = "old"
    XCTAssertEqual(action(), .createBranch("old", from: .init(name: "main"), .here), "There is no such remote any more")
    (new.name, new.chosenStart) = ("fix", .init(name: "main"))
    XCTAssertNil(action())
    XCTAssertEqual(new.problem(in: repository, branches: branches), "origin/fix has this name already, so the branch can only start there.")
    new.chosenStart = .init(name: "origin/fix", isRemote: true)
    XCTAssertNotNil(action())
  }

  func testARemoteBranchIsCheckedOutUnderItsOwnName() {
    let repository = repository([checkout("/r/app", "main")], remotes: ["origin", "origin/fork"])
    let name = { (branch: Branch, others: [Branch]) in branch.nameForCheckout(among: others, in: repository) }
    XCTAssertEqual(name(branch("origin/feature/x", isRemote: true), []), "feature/x")
    XCTAssertEqual(name(branch("origin/fork/x", isRemote: true), []), "x", "The remote with the longer name has it")
    XCTAssertNil(name(branch("origin/x", isRemote: true), [branch("x")]), "The local one is there for that")
    XCTAssertNil(name(branch("gone/x", isRemote: true), []))
    XCTAssertEqual(name(branch("x"), []), "x")
    XCTAssertNil(name(branch("main"), []), "It is checked out")
  }

  // MARK: Merging

  func testTheSheetBeginsWithTheBranchThatIsMostLikelyWanted() {
    let (main, work) = (checkout("/r/app", "main"), checkout("/r/work", "work"))
    let repository = repository([main, work])
    let copy = branch("origin/main", isRemote: true)
    let first = { (request: CheckoutEditor.MergeRequest, branches: [Branch], checkout: CheckoutEntry) in
      request.branch(among: branches, for: checkout, in: repository)
    }
    let current = branch("main", upstream: Upstream(name: "origin/main", ahead: 3, behind: 0))
    let old = branch("main", upstream: Upstream(name: "origin/main", ahead: 3, behind: 1))
    XCTAssertEqual(first(.defaultBranch, [current, copy], work), current.reference)
    XCTAssertEqual(first(.defaultBranch, [old, copy], work), copy.reference, "It has commits that this Mac’s lacks")
    XCTAssertEqual(first(.defaultBranch, [branch("main"), copy], work), copy.reference)
    XCTAssertEqual(first(.defaultBranch, [branch("main")], work), .init(name: "main"))
    XCTAssertEqual(first(.branch(.init(name: "x")), [branch("x")], work), .init(name: "x"))
    XCTAssertNil(first(.branch(.init(name: "gone")), [branch("x")], work))
    let others = [branch("work", at: 9), branch("older", at: 1), branch("newer", at: 5), branch("done", at: 7, isMerged: true), copy]
    XCTAssertEqual(first(.anyBranch, others + [branch("main", at: 8)], main), .init(name: "work"))
    XCTAssertEqual(first(.anyBranch, others, work), .init(name: "newer"))
  }

  func testAMergeStartsOnlyWhereItCanEnd() {
    let clean = MergePreview(commitCount: 2, fileCount: 3)
    let conflicted = MergePreview(commitCount: 2, fileCount: 3, conflicts: [.init(path: "a", partCount: 1)])
    XCTAssertEqual(MergeMethod.allCases.map { $0.canStart(clean) }, [true, true, true])
    XCTAssertEqual(MergeMethod.allCases.map { $0.canStart(conflicted) }, [true, false, true])
    XCTAssertEqual(MergeMethod.allCases.map { $0.canStart(.init(commitCount: 2, fileCount: 3, conflicts: nil)) }, [true, true, true])
    XCTAssertEqual(MergeMethod.allCases.map { $0.canStart(.init(commitCount: 0, fileCount: 0)) }, [false, false, false])
  }

  func testAsksBeforeWhatCannotBeUndoneOrIsProtected() {
    let commit = CheckoutAction.commit("m", amending: nil, on: "main")
    XCTAssertNil(commit.question(about: nil))
    XCTAssertEqual(commit.question(about: .protected("main"))?.title, "main is protected in config.yml.")
    XCTAssertEqual(CheckoutAction.push("main", to: "origin/main").question(about: .protected("main"))?.confirm, "Push Anyway")
    XCTAssertEqual(commit.question(about: .unknown("main"))?.title, "main may be protected, but config.yml couldn’t be read.")
    XCTAssertNil(CheckoutAction.pull.question(about: .protected("main")))
    let cancel = CheckoutAction.cancel(.init(kind: .cherryPick, source: nil, message: "")).question(about: nil)
    XCTAssertEqual(cancel?.confirm, "Cancel Cherry-Pick")
    XCTAssertEqual(cancel?.isDestructive, true)
    let rest = CheckoutAction.cancel(.init(kind: .revert, source: nil, message: "", remaining: 2)).question(about: nil)
    XCTAssertEqual(rest?.explanation, "The commits that are made stay. Git forgets the 2 commits that it still has to do.")
    let tag = Tag.Reference(name: "v1", object: "t")
    XCTAssertEqual(CheckoutAction.pushTag(tag, to: "origin").question(about: nil)?.title, "Push v1 to origin?")
    XCTAssertNil(CheckoutAction.deleteTag(tag).question(about: .protected("main")), "It can be undone")
  }

  func testSaysWhatIsUnfinishedAndWhoseLinesAreWhose() {
    let main = checkout("/r/app", "work")
    let describe = { (kind: UnfinishedMerge.Kind, count: Int) in
      UnfinishedMerge(kind: kind, source: "main", message: "").summary(conflictCount: count)
    }
    XCTAssertEqual(describe(.merge, 1), "Merging main into this branch. 1 file still has conflicts.")
    XCTAssertEqual(describe(.revert, 2), "Reverting main. 2 files still have conflicts.")
    XCTAssertEqual(describe(.cherryPick, 0), "Applying main to this branch. Commit it to finish.")
    XCTAssertEqual(describe(.squash, 0), "Another branch is staged as one change. Commit it to finish.")
    XCTAssertTrue(describe(.rebase, 0).contains("git rebase --continue"))
    let several = { (kind: UnfinishedMerge.Kind, source: String?, remaining: Int) in
      UnfinishedMerge(kind: kind, source: source, message: "", remaining: remaining).summary(conflictCount: 0)
    }
    XCTAssertEqual(
      several(.cherryPick, "main", 2),
      "Applying main to this branch. Commit it, then go on with 2 more commits with the command git cherry-pick --continue.")
    XCTAssertEqual(
      several(.revert, nil, 1), "1 more commit is still to be reverted. Go on with the command git revert --continue, or cancel it.")
    let sides = { (unfinished: UnfinishedMerge?, isMain: Bool) in
      let sides = ConflictSides(unfinished, in: main, isMain: isMain)
      return [sides.ours, sides.theirs]
    }
    XCTAssertEqual(sides(.init(kind: .merge, source: "main", message: ""), false), ["work, this worktree", "main, being merged"])
    XCTAssertEqual(sides(.init(kind: .rebase, source: nil, message: ""), true), ["What the commits go onto", "The commit that is moved"])
    XCTAssertEqual(sides(.init(kind: .cherryPick, source: "1234567", message: ""), true), ["work, here", "1234567, being applied"])
    XCTAssertEqual(sides(.init(kind: .revert, source: "1234567", message: ""), true), ["work, here", "Before 1234567"])
    XCTAssertEqual(sides(nil, true), ["work, here", "What is being applied"])
  }
}

/// The toolbar and its forms in the window, over the worktree of `app`, whose remote is a repository next to it.
@MainActor final class CheckoutToolbarTests: RepositoryWindowTestCase {
  private var editor: CheckoutEditor { tabs.editor }
  private var tab: RepositoryTab { get throws { try XCTUnwrap(tabs.repositories.first) } }
  private var remote: URL { root.appendingPathComponent("remote.git") }

  override func setUp() async throws {
    try await super.setUp()
    try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
    try runGit(["init", "-q", "--bare", "-b", "main"], at: remote)
    try git("remote", "add", "origin", remote.path)
    try git("push", "-q", "-u", "origin", "main")
    try git("remote", "set-head", "origin", "main")
    try FileManager.default.removeItem(atPath: work + "/notes.txt")
  }

  @discardableResult private func git(_ arguments: String..., at path: String? = nil) throws -> String {
    String(decoding: try fixtureGit(arguments, at: URL(fileURLWithPath: path ?? app)), as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
  }

  private func commit(_ text: String, to name: String, _ message: String, at path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path + "/" + name))
    try git("add", "--all", at: path)
    try git("commit", "-q", "-m", message, at: path)
  }

  /// The README differs between `main` and `work` in the same line.
  private func makeConflict() throws {
    try commit("theirs\n", to: "README.md", "Theirs", at: app)
    try commit("new\n", to: "new.txt", "New", at: app)
    try commit("mine\n", to: "README.md", "Mine", at: work)
  }

  /// The remote answers only once it is let go, and until then knows how many have asked it something.
  private struct HeldServer {
    let folder: URL
    var askedCount: Int { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count { $0 != "go" }) ?? 0 }
    func letGo() { FileManager.default.createFile(atPath: folder.appendingPathComponent("go").path, contents: nil) }
  }

  private func holdServer() throws -> HeldServer {
    let server = HeldServer(folder: root.deletingLastPathComponent().appendingPathComponent("asked"))
    try FileManager.default.createDirectory(at: server.folder, withIntermediateDirectories: false)
    let script = root.appendingPathComponent("server")
    let text = """
      #!/bin/sh
      : > '\(server.folder.path)'/$$
      while [ ! -e '\(server.folder.path)/go' ]; do sleep 0.02; done
      exec git-upload-pack "$@"

      """
    FileManager.default.createFile(atPath: script.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o755])
    try git("config", "remote.origin.uploadpack", script.path)
    return server
  }

  /// Shows a checkout of `app` in a tab of its own.
  private func show(_ checkout: String, _ section: RepositoryBrowser.Section = .history) async throws {
    await model.rescan()
    open()
    tabs.browser.section = section
    tabs.open(try XCTUnwrap(model.repositories.first { $0.path == app }), at: checkout)
    try await window.waitFor("tool-commit")
  }

  private func waitForSheet() async throws -> NSWindow {
    try await waitUntil { self.window.panel.attachedSheet != nil }
    return try XCTUnwrap(window.panel.attachedSheet)
  }

  private func press(_ name: String, in sheet: NSWindow) async throws {
    try await waitUntil { self.window.isEnabled(name, in: sheet) }
    _ = window.element(name, in: sheet)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
  }

  private func finishWork(in path: String) async throws { try await waitUntil { !self.editor[path].isWorking } }

  func testPushesPullsAndPublishes() async throws {
    try commit("more\n", to: "more.txt", "More", at: app)
    try commit("work\n", to: "work.txt", "Work", at: work)
    try await show(app)
    try await window.press("tool-push")
    try await window.waitFor("Pushed to origin/main")
    XCTAssertEqual(try git("rev-parse", "main", at: remote.path), try git("rev-parse", "main"))
    try git("push", "-q", "--force", "origin", "work:main")
    try await finishWork(in: app)
    try await window.press("tool-pull")
    // `work` lacks the commit that was pushed just now, so the two have to be merged.
    let sheet = try await waitForSheet()
    try await press("merge", in: sheet)
    try await window.waitFor("Merged origin/main")
    try await waitUntil { self.window.panel.attachedSheet == nil }

    try tab.show(.checkout(work), in: try XCTUnwrap(model.repositories.first { $0.path == app }))
    try await window.press("tool-publish")
    try await window.waitFor("Published work")
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "work@{upstream}"), "origin/work")
    try await window.waitFor("tool-pull")
  }

  func testAPullThatHasToMergeBeginsWithTheUpstreamOfTheBranch() async throws {
    try git("push", "-q", "-u", "origin", "work", at: work)
    try commit("theirs\n", to: "theirs.txt", "Theirs", at: work)
    try git("push", "-q", at: work)
    try git("reset", "-q", "--hard", "HEAD~1", at: work)
    try commit("mine\n", to: "mine.txt", "Mine", at: work)
    await model.rescan()
    let editor = CheckoutEditor(
      runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: RepositoryWriter(runtime: fixtureRuntime))
    await editor.perform(.pull, in: work, of: model.workspaces)?.value
    XCTAssertEqual(editor[work].merge, .branch(.init(name: "origin/work", isRemote: true)))
  }

  func testAPushThatFailsSaysWhyInEveryView() async throws {
    try commit("more\n", to: "more.txt", "More", at: app)
    try await show(app)
    try FileManager.default.removeItem(at: remote)
    try await window.press("tool-push")
    for section in [RepositoryBrowser.Section.changes, .history] {
      browser.section = section
      try await window.waitFor("edit-failure")
      XCTAssertTrue(window.text(of: "edit-failure").first?.contains("remote.git") == true, "\(window.text(of: "edit-failure"))")
    }
    XCTAssertTrue(window.isEnabled("tool-push"))
  }

  func testAMergeIsPreparedSolvedAndCommitted() async throws {
    try makeConflict()
    try await show(work, .comparison)
    try await window.waitFor("Merging main now would conflict in 1 file: README.md")
    try await window.press("show-conflict")
    let sheet = try await waitForSheet()
    try await waitUntil { self.window.element("1 of 2 files would conflict", in: sheet) != nil }
    try await press("merge", in: sheet)
    try await window.waitFor("Merging main into this branch. 1 file still has conflicts.")
    XCTAssertEqual(editor[work].message, "Merge branch 'main' into work")
    XCTAssertFalse(window.isEnabled("commit"))
    XCTAssertNil(window.element("toggle-staged-new.txt"), "The merge isn’t complete without it")
    XCTAssertNil(window.element("amend"))
    try await window.press("staged-new.txt")
    try await window.waitFor("Copy")
    XCTAssertNil(window.element("stage-hunk-0"), "It can’t be left out of the merge here either")
    try await waitUntil {
      self.model.repositories.first { $0.path == self.app }?.checkouts.first { $0.id == self.work }?.status.changes?.conflictCount == 1
    }
    await window.settle()
    XCTAssertFalse(window.isEnabled("tool-stash"), "Git would forget the merge")
    try await window.press("file-README.md")
    try await window.press("theirs-0")
    try await window.waitFor("Merging main into this branch. Commit it to finish.")
    try await window.waitFor("1 of 1 solved")
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("commit")
    try await waitUntil { self.window.element("unfinished") == nil }
    XCTAssertEqual(try git("log", "-1", "--format=%s", at: work), "Merge branch 'main' into work")
    XCTAssertEqual(try git("show", "HEAD:README.md", at: work), "theirs")
    XCTAssertEqual(editor[work].steps, [], "Nothing before a merge can be undone after it")
    try Data("later\n".utf8).write(to: URL(fileURLWithPath: work + "/README.md"))
    await model.rescan()
    try await window.press("toggle-file-README.md")
    try await window.waitFor("toggle-staged-README.md")
  }

  func testWhatIsBegunInTheToolbarDoesNotMoveToAnotherCheckout() async throws {
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: work + "/new.txt"))
    try await show(work)
    try await window.press("tool-stash")
    try await waitUntil { self.window.popover(with: "stash-message") != nil }
    try git("worktree", "remove", "--force", work)
    await model.rescan()
    try await waitUntil { self.window.popover(with: "stash-message") == nil }
  }

  func testWhatIsBegunInTheToolbarOfATabDoesNotMoveToAnotherCheckout() async throws {
    for path in [app, work] { try Data("new\n".utf8).write(to: URL(fileURLWithPath: path + "/new.txt")) }
    try await show(work)
    try await window.press("tool-stash")
    try await waitUntil { self.window.popover(with: "stash-message") != nil }
    try tab.show(.checkout(app), in: try XCTUnwrap(model.repositories.first { $0.path == app }))
    try await waitUntil { self.window.popover(with: "stash-message") == nil }
  }

  func testAMergeThatBeginsElsewhereIsNotCommittedIntoTheLastCommit() async throws {
    try makeConflict()
    try await show(work, .changes)
    try await window.press("amend")
    try await waitUntil { self.editor[self.work].message == "Mine" }
    XCTAssertTrue(editor[work].isAmending)
    XCTAssertThrowsError(try git("merge", "-q", "main", at: work))
    await model.rescan()
    try await window.waitFor("unfinished")
    try await waitUntil { !self.editor[self.work].isAmending }
  }

  func testAMergeThatChangesNothingIsCommittedToo() async throws {
    try commit("theirs\n", to: "README.md", "Theirs", at: app)
    try commit("mine\n", to: "README.md", "Mine", at: work)
    XCTAssertThrowsError(try git("merge", "-q", "main", at: work))
    try await show(work, .changes)
    try await window.press("ours-0")
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("commit")
    try await waitUntil { self.window.element("unfinished") == nil }
    XCTAssertEqual(try git("rev-list", "--count", "--merges", "HEAD", at: work), "1")
  }

  func testCancellingAMergeIsAskedAbout() async throws {
    try makeConflict()
    XCTAssertThrowsError(try git("merge", "-q", "main", at: work))
    try await show(work, .changes)
    try await window.press("cancel-unfinished")
    try await waitUntil { self.editor[self.work].confirmation != nil }
    let action = try XCTUnwrap(editor[work].confirmation?.action)
    XCTAssertFalse(try git("status", "--porcelain", at: work).isEmpty)
    await editor.perform(action, in: work, of: model.workspaces)?.value
    try await waitUntil { self.window.element("unfinished") == nil }
    XCTAssertEqual(try git("status", "--porcelain", at: work), "")
  }

  private func protectBothBranches() async throws {
    let workspace = try XCTUnwrap(model.workspaces.first)
    let text = """
      version: 1
      workspaces:
        - name: \(workspace.name)
          root: \(root.path)
          defaults:
            protected: [main, work]
          repositories:
            - app
      """
    try Data(text.utf8).write(to: store.fixtureConfiguration.fileURL)
    await model.refresh()
  }

  func testCommittingOnAProtectedBranchIsAskedAbout() async throws {
    try await protectBothBranches()
    try git("add", "notes.txt", at: work)
    let head = try git("rev-parse", "HEAD", at: work)
    try await show(work, .changes)
    editor[work].message = "Notes"
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("commit")
    try await waitUntil { self.editor[self.work].confirmation?.question.title == "work is protected in config.yml." }
    XCTAssertEqual(try git("rev-parse", "HEAD", at: work), head)
  }

  func testAProtectedBranchIsAskedAboutAndKept() async throws {
    try await protectBothBranches()
    let repository = try XCTUnwrap(model.repositories.first { $0.path == app })
    XCTAssertEqual(model.settings(of: repository).protectedBranches, ["main", "work"])
    try commit("more\n", to: "more.txt", "More", at: app)
    try await show(app)
    let before = try git("rev-parse", "main", at: remote.path)
    try await window.press("tool-push")
    try await waitUntil { self.editor[self.app].confirmation?.question.title == "main is protected in config.yml." }
    XCTAssertFalse(editor[app].isWorking)
    XCTAssertEqual(try git("rev-parse", "main", at: remote.path), before)

    model.showCleanup(.entry(repository: app, branch: "work", worktreePath: work))
    try await waitUntil { !self.model.cleanupCandidates.isEmpty }
    let branch = try XCTUnwrap(model.cleanupCandidates.first { $0.kind == .branch })
    XCTAssertTrue(branch.blockers.contains("work is protected in config.yml."))
    XCTAssertFalse(model.cleanupCandidates.contains { $0.kind == .worktree && $0.blockers.contains("work is protected in config.yml.") })
    model.dismissCleanup()

    editor[app].confirmation = nil
    try await waitUntil { self.window.panel.attachedSheet == nil }
    editor[app].merge = .anyBranch
    let sheet = try await waitForSheet()
    try await waitUntil { self.window.element("merge-protection", in: sheet) != nil }
  }

  func testWithoutAReadableConfigurationAnyBranchCanBeProtected() async throws {
    try commit("more\n", to: "more.txt", "More", at: app)
    try Data("workspaces: 1\n".utf8).write(to: store.fixtureConfiguration.fileURL)
    model = makeModel()
    await model.refresh()
    XCTAssertNotNil(model.configurationError)
    try await show(app)
    try await window.press("tool-push")
    try await waitUntil { self.editor[self.app].confirmation?.question.title == "main may be protected, but config.yml couldn’t be read." }
    XCTAssertFalse(editor[app].isWorking)
    model.showCleanup(.entry(repository: app, branch: "work", worktreePath: work))
    try await waitUntil { !self.model.cleanupCandidates.isEmpty }
    let branch = try XCTUnwrap(model.cleanupCandidates.first { $0.kind == .branch })
    XCTAssertTrue(branch.blockers.contains("work may be protected, but config.yml couldn’t be read."), "\(branch.blockers)")
  }

  func testWithoutAReadableConfigurationNoWorktreeIsMadeForABranch() async throws {
    try git("branch", "ready", "main")
    for isReadable in [true, false] {
      if !isReadable {
        try Data("workspaces: 1\n".utf8).write(to: store.fixtureConfiguration.fileURL)
        window.close()
        model = makeModel()
        await model.refresh()
      }
      await model.rescan()
      open()
      try await window.press(row("app"))
      browser.section = .branches
      let isEnabled = { self.window.menu(of: "branch-local:ready")?.item(withTitle: $0)?.isEnabled }
      try await waitUntil { isEnabled("Check Out in Main Checkout") == true }
      XCTAssertEqual(isEnabled("Check Out in New Worktree"), isReadable)
    }
  }

  func testTheSpinnerIsOnTheButtonThatStartedIt() {
    let started = { (tool: CheckoutTools.Tool, actions: [CheckoutAction]) in actions.filter(tool.starts) }
    let (main, here) = (Branch.Reference(name: "main", isRemote: false), CheckoutAction.checkOut("a", .here))
    let actions: [CheckoutAction] = [
      .commit("m", amending: nil, on: nil), .fetch, .pull, .push("a", to: nil), .update, .merge(main, into: nil, by: .rebase), .stash(""),
      .createBranch("a", from: main, .here), here, .discard([]),
    ]
    let tools: [CheckoutTools.Tool] = [.commit, .fetch, .pull(0), .push(1), .update, .merge, .stash]
    XCTAssertEqual(tools.map { started($0, actions) }, actions.prefix(7).map { [$0] })
    XCTAssertEqual(started(.publish(0), actions), [actions[3]])
    XCTAssertEqual(started(.branch, actions), [actions[7], here])
    XCTAssertEqual(started(.cleanUp, actions), [])
  }

  func testChangesArePutAsideAndAppliedFromTheList() async throws {
    try await show(work)
    XCTAssertFalse(window.isEnabled("tool-stash"), "There is nothing to put aside")
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: work + "/idea.txt"))
    await model.rescan()
    try await waitUntil { self.window.isEnabled("tool-stash") }
    try await window.press("tool-stash")
    try await waitUntil { self.window.popover(with: "stash-message") != nil }
    try await press("stash", in: try XCTUnwrap(window.popover(with: "stash")))
    try await window.waitFor("Put the changes aside")
    XCTAssertEqual(try git("status", "--porcelain", at: work), "")
    let item = try await listedStash()
    try await window.press(item)
    try await window.press("apply-stash")
    try await window.waitFor("toggle-file-idea.txt")
    XCTAssertEqual(try tab.browser.section, .changes, "That is where the changes are")
    try await finishWork(in: work)
    try await window.press(item)
    try await window.press("delete-stash")
    try await window.waitFor("undo")
    XCTAssertEqual(try git("stash", "list"), "")
    try await window.press("undo")
    try await waitUntil { (try? self.git("stash", "list").isEmpty) == false }
  }

  private func listedStash() async throws -> String {
    try await waitUntil { (try? self.git("stash", "list", "--format=stash-%H")).map { self.window.element($0) != nil } ?? false }
    return try git("stash", "list", "--format=stash-%H")
  }

  func testABranchGetsAWorktreeOfItsOwn() async throws {
    try await show(work)
    try await window.press("new-branch-checkouts")
    let sheet = try await waitForSheet()
    try await waitUntil { self.window.element("new-branch-name", in: sheet) != nil }
    XCTAssertFalse(window.isEnabled("create-branch", in: sheet), "It has no name yet")
    window.type("feature/drift", into: sheet)
    try await press("create-branch", in: sheet)
    try await window.waitFor("Created feature/drift")
    XCTAssertEqual(try git("branch", "--show-current", at: app + "/.worktrees/drift"), "feature/drift")
    XCTAssertEqual(try git("status", "--porcelain"), "")
    try await window.waitFor("worktree-" + canonicalWorkspacePath(app + "/.worktrees/drift"))
  }

  func testTheBranchBelowTheNameIsChangedForAnother() async throws {
    for name in ["ready", "theirs"] { try git("branch", name, "main") }
    try git("push", "-q", "origin", "theirs")
    try git("branch", "-q", "-D", "theirs")
    await model.rescan()
    open()
    try await window.press(row("app"))
    try await window.choose("ready", fromMenu: "branch-menu")
    try await window.waitFor("Checked out ready")
    XCTAssertEqual(try git("branch", "--show-current"), "ready")
    try await waitUntil { self.window.item("ready", ofMenu: "branch-menu")?.state == .on }
    try await finishWork(in: app)
    try await window.choose("origin/theirs", fromMenu: "branch-menu")
    try await window.waitFor("Created theirs")
    XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "theirs@{upstream}"), "origin/theirs")
    XCTAssertNil(window.item("Codex is working here", ofMenu: "branch-menu"))
    try await window.choose("work", fromMenu: "branch-menu")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    try await waitUntil { self.window.item("Codex is working here", ofMenu: "branch-menu") != nil }
    for claim in try store.list() { _ = try store.update(id: claim.id, status: .waiting) }
    await model.refresh()
    try await waitUntil { self.window.item("Codex is working here", ofMenu: "branch-menu") == nil }
    XCTAssertEqual(try git("branch", "--show-current"), "theirs", "The one that has it is shown instead")
  }

  func testTheListOfBranchesInTheDetailsHasTheSameActions() async throws {
    try git("branch", "ready", "main")
    await model.rescan()
    open()
    try await window.press(row("app"))
    browser.section = .branches
    try await window.choose("New Branch from Here…", from: "branch-local:ready")
    let sheet = try await waitForSheet()
    try await waitUntil { self.window.element("new-branch-name", in: sheet) != nil }
    window.type("more", into: sheet)
    try await press("create-branch", in: sheet)
    try await window.waitFor("Created more")
    try await window.choose("Check Out in Main Checkout", from: "branch-local:ready")
    try await window.waitFor("Checked out ready")
  }

  func testAWorkspaceIsFetchedPulledAndCleanedUpAtOnce() async throws {
    let id = try XCTUnwrap(model.workspaces.first).id
    try git("remote", "add", "origin", root.path + "/gone.git", at: path("library"))
    try commit("more\n", to: "more.txt", "More", at: work)
    try git("push", "-q", "origin", "work:main")
    try git("update-ref", "refs/remotes/origin/main", "main")
    await model.rescan()
    open()
    try await window.press(row("app"))
    try await window.waitFor("tool-fetch")
    XCTAssertNil(window.element("pull-all-\(id)"), "Nobody knows yet")
    try await window.press("fetch-all-\(id)")
    try await window.waitFor("Fetch didn’t work in 1 of 2: library. It says why when you select it.")
    try await window.press("dismiss-failure")
    try await waitUntil { self.window.element("dismiss-failure") == nil }
    try await window.press(row("library"))
    try await waitUntil { self.window.text(of: "edit-failure").first?.contains("gone.git") == true }

    try await window.press("pull-all-\(id)")
    try await waitUntil { self.editor.rounds.isEmpty && !self.editor[self.app].steps.isEmpty }
    XCTAssertEqual(try git("rev-parse", "main"), try git("rev-parse", "work"))
    XCTAssertNil(editor[app].announcement, "Nobody is looking at it")
    XCTAssertEqual(editor[app].steps.map(\.action), [.pull])
    try await window.press("clean-up-all-\(id)")
    _ = try await waitForSheet()
    XCTAssertEqual(
      model.cleanupPresentation?.scope, .merged([CleanupTarget(repositoryPath: app, branch: "work", worktreePath: work)], in: "personal"))
    try await waitUntil { self.model.cleanupCandidates.contains { $0.kind == .worktree && $0.branch == "work" } }
    model.dismissCleanup()
  }

  func testAPullOfManyLeavesAMergeToTheUser() async throws {
    try commit("more\n", to: "more.txt", "More", at: work)
    try git("push", "-q", "origin", "work:main")
    try commit("mine\n", to: "mine.txt", "Mine", at: app)
    await model.rescan()
    open()
    let workspace = try XCTUnwrap(model.workspaces.first)
    let round = editor.perform(.pull, in: turns([app]), of: workspace, workspaces: model.workspaces)
    XCTAssertNil(editor.perform(.fetch, in: turns([app]), of: workspace, workspaces: model.workspaces), "One at a time")
    await round?.value
    XCTAssertNil(editor[app].merge, "No sheet appears by itself")
    XCTAssertEqual(editor[app].failure, "Both sides have new commits. Choose Pull to see how they can be merged.")
    XCTAssertEqual(editor.rounds[workspace.id]?.failed, [app])
    editor.dismissRound(in: workspace)
    XCTAssertEqual(editor.rounds, [:])
  }

  /// For checkouts that are all there is of each repository.
  private func turns(_ repositories: [String]...) -> [CheckoutEditor.Round.Turn] {
    repositories.map { .init(checkouts: $0, repository: $0) }
  }

  func testAPullOfManyTakesTurnsInARepository() async throws {
    open()
    let workspace = try XCTUnwrap(model.workspaces.first)
    try git("push", "-q", "--set-upstream", "origin", "work", at: work)
    let other = root.appendingPathComponent("other")
    try git("clone", "-q", remote.path, other.path)
    for (name, value) in [("user.name", "Other"), ("user.email", "other@example.com")] { try git("config", name, value, at: other.path) }
    for branch in ["main", "work"] {
      try git("checkout", "-q", branch, at: other.path)
      try commit("new on \(branch)\n", to: "new.txt", "New", at: other.path)
    }
    try git("push", "-q", "origin", "main", "work", at: other.path)
    // Nothing is to be pulled in this one.
    let third = root.path + "/third"
    try git("worktree", "add", "-q", "--detach", third)
    let server = try holdServer()
    defer { server.letGo() }
    var isOther = false
    let begun = editor.perform(.fetch, in: third, of: model.workspaces) { _ in isOther = true }
    let turn = CheckoutEditor.Round.Turn(checkouts: [app, work], repository: [app, work, third])
    let round = editor.perform(.pull, in: [turn], of: workspace, workspaces: model.workspaces)
    XCTAssertEqual(editor.rounds[workspace.id]?.count, 2)
    try await waitUntil { server.askedCount == 1 }
    XCTAssertEqual([app, work, third].map { editor[$0].work }, [nil, nil, .action(.fetch)], "All would get the branches of the remote")
    editor.cancelClone(to: third)
    server.letGo()
    await round?.value
    await begun?.value
    XCTAssertTrue(isOther, "What the user began is not stopped")
    XCTAssertEqual(editor.rounds, [:])
    for path in [app, work] {
      XCTAssertNil(editor[path].failure)
      XCTAssertEqual(editor[path].steps.map(\.action), [.pull], "It waits for what goes on there")
    }
  }

  func testOnlyAFewAskTheirServerAtOnce() async throws {
    open()
    let server = try holdServer()
    defer { server.letGo() }
    let paths = ["a", "b", "c", "d", "e", "f"].map { root.path + "/" + $0 }
    for path in paths where path != paths[1] {
      try git("clone", "-q", remote.path, path)
      try git("config", "remote.origin.uploadpack", root.path + "/server", at: path)
    }
    try git("worktree", "add", "-q", "--detach", paths[1], at: paths[0])
    let workspace = try XCTUnwrap(model.workspaces.first)
    let repositories = turns(Array(paths[...1])) + paths[2...].flatMap { turns([$0]) }
    let round = editor.perform(.fetch, in: repositories, of: workspace, workspaces: model.workspaces)
    try await waitUntil { server.askedCount == 4 }
    XCTAssertEqual(
      paths.filter { editor[$0].isWorking }, [0, 2, 3, 4].map { paths[$0] }, "The second one waits for the first of its repository")
    server.letGo()
    await round?.value
    XCTAssertEqual(editor.rounds, [:])
  }

  func testAPullOfManySaysWhereItDidNotWork() async throws {
    open()
    let workspace = try XCTUnwrap(model.workspaces.first)
    await editor.perform(.pull, in: turns([app, work], ["/gone"]), of: workspace, workspaces: model.workspaces)?.value
    let round = try XCTUnwrap(editor.rounds[workspace.id])
    XCTAssertEqual(
      round.explanation(among: model.repositories), "Pull didn’t work in 2 of 3: gone, work of app. Each says why when you select it.")
    await editor.perform(.pull, in: turns(["/gone"]), of: workspace, workspaces: model.workspaces)?.value
    XCTAssertEqual(
      editor.rounds[workspace.id]?.explanation(among: model.repositories),
      "Pull didn’t work in 1 of 1: gone. It says why when you select it.")
  }

  func testTheMessageOfAMergeGoesWithIt() async throws {
    try makeConflict()
    XCTAssertThrowsError(try git("merge", "-q", "main", at: work))
    for path in [app, work] { try Data("later\n".utf8).write(to: URL(fileURLWithPath: path + "/later.txt")) }
    try await show(work, .changes)
    let repository = try XCTUnwrap(model.repositories.first { $0.path == app })
    try await waitUntil { self.editor[self.work].message == "Merge branch 'main' into work" }
    try tab.show(.checkout(app), in: repository)
    try await waitUntil { self.window.element("unfinished") == nil && self.window.element("commit-message") != nil }
    try git("merge", "--abort", at: work)
    await model.rescan()
    try tab.show(.checkout(work), in: repository)
    try await waitUntil { self.editor[self.work].message.isEmpty }
  }

  func testTheMessageOfASquashIsThereWhenFileStatusAppears() async throws {
    try git("branch", "side")
    try git("checkout", "-q", "side", at: app)
    try commit("more\n", to: "more.txt", "More", at: app)
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: work + "/new.txt"))
    try await show(work, .changes)
    try await window.waitFor("file-new.txt")
    try tab.browser.section = .history
    try await waitUntil { self.window.element("commit-message") == nil }
    await editor.perform(.merge(.init(name: "side"), into: "work", by: .squash), in: work, of: model.workspaces)?.value
    try tab.browser.section = .changes
    try await window.waitFor("staged-more.txt")
    await window.settle()
    XCTAssertEqual(editor[work].message, "More")
  }

  func testABranchFromTheListIsCheckedOutAndMerged() async throws {
    try git("branch", "ready", "main")
    try commit("more\n", to: "more.txt", "More", at: work)
    try git("branch", "-f", "ready", "work")
    try await show(work)
    try await window.choose("Merge into work…", from: "branch-local:main")
    let sheet = try await waitForSheet()
    try await waitUntil { self.window.element("Everything on it is here already.", in: sheet) != nil }
    XCTAssertFalse(window.isEnabled("merge", in: sheet))
    editor[work].merge = nil
    try await waitUntil { self.window.panel.attachedSheet == nil }
    try await window.choose("Check Out in Main Checkout", from: "branch-local:ready")
    try await window.waitFor("Checked out ready")
    XCTAssertEqual(try git("branch", "--show-current"), "ready")
    XCTAssertTrue(window.isSelected("checkout-main"), "That is where it can be seen")
  }
}
