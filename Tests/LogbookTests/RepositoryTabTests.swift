import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

private let now = Date(timeIntervalSince1970: 2_000_000_000)

private func claim(
  _ id: String, session: String = "one", title: String? = nil, status: WorkStatus = .active, updated age: TimeInterval = 60,
  created: TimeInterval = 7_800, closed: TimeInterval? = nil
) -> WorkItem {
  WorkItem(
    id: id, sessionID: session, sessionTitle: title, harness: "claude-code", theme: "Theme", repositoryPath: "/work/app",
    repositoryName: "app", branch: id, summary: "Work on \(id)", worktreePath: nil, pullRequestURL: nil, pullRequestState: nil,
    checkStatus: .unknown, status: status, createdAt: now.addingTimeInterval(-created), updatedAt: now.addingTimeInterval(-age),
    heartbeatAt: now.addingTimeInterval(-age), closedAt: closed.map { now.addingTimeInterval(-$0) })
}

private func checkout(_ path: String, branch: String) -> CheckoutEntry {
  CheckoutEntry(status: CheckoutStatus(path: path, branch: branch, head: "h"))
}

private func repository(_ name: String, remotes: [String] = ["origin"], sessions: [RepositorySession] = []) -> RepositoryEntry {
  let checkouts = [checkout("/work/\(name)-side", branch: "side"), checkout("/work/\(name)", branch: "main")]
  return RepositoryEntry(
    workspaceID: "personal", path: "/work/" + name,
    status: RepositoryStatus(
      workspaceID: "personal", path: "/work/" + name, defaultBranch: "main", remotes: remotes, checkouts: checkouts.map(\.status)),
    checkouts: checkouts, sessions: sessions)
}

private func branch(_ name: String, isRemote: Bool = false) -> Branch {
  Branch(name: name, isRemote: isRemote, head: "b", lastCommitSubject: "")
}

final class RepositoryOutlineTests: XCTestCase {
  private let stash = Stash(id: "s", message: "Try a lock", createdAt: now)
  private let tag = Tag(name: "v1", commit: "t", subject: "One")

  private func rows(_ outline: RepositoryOutline) -> [String] {
    outline.sections.map { "\($0.title): \($0.rows.map(\.title).joined(separator: " "))" }
  }

  func testABranchHasTheOpenClaimsThatNameItWhereverTheyWork() throws {
    let open = [claim("side", title: "Scan"), claim("other", title: "List")]
    var finished = claim("side", title: "Scan")
    finished.status = .completed
    let sessions = try (open + [finished]).map { try XCTUnwrap(RepositorySession([.init(item: $0, checkout: nil)])) }
    let repository = repository("app", sessions: sessions)
    XCTAssertEqual(repository.openClaims(on: "side").map(\.status), [.active])
    XCTAssertEqual(repository.openClaims(on: "other").map(\.branch), ["other"])
    let side = CheckoutEntry(status: repository.checkouts[0].status, claims: [open[0]])
    XCTAssertEqual(repository.claims(on: .checkout(side)).map(\.branch), ["side"], "It is there once")
  }

  func testListsTheMainCheckoutFirstAndLeavesOutWhatIsEmpty() throws {
    let session = try XCTUnwrap(RepositorySession([.init(item: claim("side", title: "Scan"), checkout: nil)]))
    let branches = [branch("main"), branch("side"), branch("origin/main", isRemote: true)]
    let outline = RepositoryOutline(repository: repository("app", sessions: [session]), branches: branches, stashes: [stash], tags: [tag])
    XCTAssertEqual(
      rows(outline), ["Checkouts: main side", "Sessions: Scan", "Branches: main side", "origin: main", "Stashes: Try a lock", "Tags: v1"])
    XCTAssertEqual(rows(RepositoryOutline(repository: repository("app"))), ["Checkouts: main side"])
  }

  func testTagsThatDifferFromTheRemoteComeFirst() throws {
    let differences: [(String, Tag.Difference?)] = [("v4", nil), ("v3", .onlyHere), ("v2", nil), ("v1", .deleted)]
    let tags = differences.map { Tag(name: $0, commit: "t", subject: "", difference: $1) }
    let section = { try XCTUnwrap(RepositoryOutline(repository: repository("app"), tags: tags, search: $0).sections.last) }
    XCTAssertEqual(try section("").rows.map(\.title), ["v3", "v1", "v4", "v2"])
    XCTAssertEqual(try section("").differing, 2)
    XCTAssertEqual(try section("v1").differing, 1)
  }

  func testARemoteKeepsItsNameWhateverIsInIt() {
    let names = ["team/fork/fix", "team/fork/feature/a", "team/b", "origin/main", "removed/old"]
    let outline = RepositoryOutline(
      repository: repository("app", remotes: ["origin", "team", "team/fork"]), branches: names.map { branch($0, isRemote: true) })
    XCTAssertEqual(rows(outline).dropFirst(), ["origin: main", "removed: old", "team: b", "team/fork: fix feature/a"])
    for remotes in [["origin"], []] {
      let accented = RepositoryOutline(
        repository: repository("app", remotes: remotes), branches: [branch("origin/\u{301}a", isRemote: true)])
      XCTAssertEqual(accented.sections.last?.id, "remote:origin")
      XCTAssertEqual(accented.sections.last?.rows.map { Array($0.title.utf8) }, [Array("\u{301}a".utf8)])
    }
  }

  func testASearchLooksInEverySectionAndUnfoldsThem() throws {
    let branches = [branch("main"), branch("side"), branch("origin/side", isRemote: true)]
    let outline: (_ search: String) -> RepositoryOutline = { [tag] in
      RepositoryOutline(repository: repository("app"), branches: branches, tags: [tag], search: $0)
    }
    XCTAssertEqual(rows(outline(" SIDE ")), ["Checkouts: side", "Branches: side", "origin: side"])
    XCTAssertEqual(rows(outline("nowhere")), [])
    let remote = { (outline: RepositoryOutline) in try XCTUnwrap(outline.sections.first { $0.title == "origin" }) }
    XCTAssertFalse(outline("").isExpanded(try remote(outline("")), toggled: []))
    XCTAssertTrue(outline("").isExpanded(try remote(outline("")), toggled: ["remote:origin"]))
    XCTAssertTrue(outline("side").isExpanded(try remote(outline("side")), toggled: []))
  }

  func testTheArrowKeysPassOverWhatIsFolded() {
    let outline = RepositoryOutline(
      repository: repository("app"), branches: [branch("main"), branch("origin/main", isRemote: true)], stashes: [stash])
    let next = { (item: RepositoryOutline.Item?, isBelow: Bool) in outline.visibleItems(toggled: []).neighbour(of: item, isBelow: isBelow) }
    XCTAssertEqual(next(.checkout("/work/app"), true), .checkout("/work/app-side"))
    XCTAssertEqual(next(.branch("local:main"), true), .stash("s"), "The remote is folded")
    XCTAssertEqual(next(.stash("s"), true), .stash("s"))
    XCTAssertEqual(next(.stash("s"), false), .branch("local:main"))
    XCTAssertEqual(next(.checkout("/work/app"), false), .checkout("/work/app"))
    XCTAssertEqual(next(.branch("remote:origin/main"), true), .checkout("/work/app"))
    XCTAssertEqual(next(nil, false), .stash("s"))
    XCTAssertEqual(
      outline.visibleItems(toggled: ["checkouts", "branches"]).neighbour(of: .checkout("/work/app"), isBelow: true), .stash("s"))
  }
}

final class SessionActivityTests: XCTestCase {
  func testListsWhatHappenedWithTheNewestFirst() {
    let item = claim("a", status: .completed, updated: 50, created: 400, closed: 50)
    let entry = CheckoutEntry(
      status: CheckoutStatus(
        path: "/work/app", branch: "a", head: "h", latestChange: .init(path: "Sources/a.swift", modifiedAt: now.addingTimeInterval(-20)),
        lastCommitSubject: "Read it", lastCommitAt: now.addingTimeInterval(-100)))
    XCTAssertEqual(
      SessionActivity.list(for: item, in: entry).map(\.text),
      ["Last changed file, Sources/a.swift", "Last update from the session", "Finished", "Last commit, Read it", "Registered in Logbook"])
    XCTAssertEqual(SessionActivity.list(for: claim("a"), in: nil).map(\.text), ["Last update from the session", "Registered in Logbook"])
  }

  func testSaysAWorktreeIsGoneOnlyWhenTheRepositoryCouldBeRead() {
    let missing = { RepositoryEntry(workspaceID: "personal", path: "/work/app", status: $0).missingWorktree("/work/app-a") }
    XCTAssertEqual(missing(RepositoryStatus(workspaceID: "personal", path: "/work/app")), "/work/app-a, which no longer has this branch")
    XCTAssertEqual(missing(RepositoryStatus(workspaceID: "personal", path: "/work/app", condition: .unreadable)), "/work/app-a")
    XCTAssertEqual(missing(nil), "/work/app-a")
  }

  func testSaysWhatIsStillToCommitAndPush() {
    let app = repository("app")
    let summary = { (count: Int?, upstream: CheckoutStatus.Upstream?, ahead: Int?) in
      CheckoutEntry(
        status: CheckoutStatus(
          path: "/work/app", branch: "a", head: "h", upstream: upstream, aheadOfDefault: ahead, changes: count.map { .init(count: $0) })
      ).changeSummary(in: app)
    }
    XCTAssertEqual(summary(4, .init(name: "origin/a", ahead: 2), nil), "4 files, 2 commits to push")
    XCTAssertEqual(summary(1, nil, 1), "1 file, 1 commit not on main")
    XCTAssertEqual(summary(0, .init(name: "origin/a", ahead: 2, isGone: true), 3), "3 commits not on main")
    XCTAssertEqual(summary(nil, nil, 1), "Uncommitted files aren’t known, 1 commit not on main")
    XCTAssertEqual(summary(nil, nil, nil), "Uncommitted files aren’t known")
    XCTAssertEqual(summary(0, .init(name: "origin/a", behind: 2), nil), "None")
  }
}

@MainActor final class OpenedTabsTests: XCTestCase {
  private var preferences: UserDefaults!
  private let entries = ["app", "library", "tools"].map { repository($0) }

  override func setUp() async throws {
    let directory = try makeTemporaryDirectory(prefix: "OpenedTabs")
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
  }

  private func makeTabs() -> OpenedTabs {
    OpenedTabs(
      runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: RepositoryWriter(runtime: fixtureRuntime),
      preferences: preferences)
  }
  private func names(_ tabs: OpenedTabs, in entries: [RepositoryEntry]) -> [String] { tabs.listed(in: entries).map(\.repository.name) }

  func testOpensARepositoryOnceAndRemembersIt() throws {
    let tabs = makeTabs()
    tabs.browser.section = .changes
    tabs.open(entries[0], at: "/work/app-side")
    let tab = try XCTUnwrap(tabs.repositories.first)
    XCTAssertEqual(tabs.selection, .repository(entries[0].id))
    XCTAssertEqual(tab.selection(in: entries[0]), .checkout("/work/app-side"))
    XCTAssertEqual(tab.browser.section, .changes)
    tabs.open(entries[1])
    tabs.browser.section = .branches
    tabs.open(entries[0], at: "/work/app")
    XCTAssertEqual(names(tabs, in: entries), ["app", "library"])
    XCTAssertTrue(tabs.repositories[0] === tab)
    XCTAssertEqual(tab.selection(in: entries[0]), .checkout("/work/app"))
    XCTAssertEqual(tab.browser.section, .changes, "A tab has its branches in the sidebar")
    tabs.browser.section = .comparison
    tabs.open(entries[0], at: "/work/app-side")
    XCTAssertEqual(tab.browser.section, .comparison)
    tabs.open(entries[0], at: "/work/app")
    XCTAssertEqual(tab.browser.section, .history, "The Repositories tab shows the history of a main checkout instead")
    tabs.open(entries[0])
    XCTAssertEqual(tab.selection(in: entries[0]), .checkout("/work/app"))
    let again = makeTabs()
    XCTAssertEqual(names(again, in: entries), ["app", "library"])
    XCTAssertEqual(again.selection, .repositories)
  }

  func testClosingTheTabInFrontShowsTheNextOne() {
    let tabs = makeTabs()
    for entry in entries { tabs.open(entry) }
    tabs.selection = .repository(entries[1].id)
    tabs.close(entries[1].id, in: entries)
    XCTAssertEqual(tabs.selection, .repository(entries[2].id))
    tabs.close(entries[2].id, in: entries)
    XCTAssertEqual(tabs.selection, .repository(entries[0].id), "The last one gives way to the one before it")
    tabs.open(entries[1])
    tabs.close(entries[0].id, in: entries)
    XCTAssertEqual(tabs.selection, .repository(entries[1].id), "Another tab stays in front")
    tabs.close(entries[1].id, in: entries)
    XCTAssertEqual(tabs.selection, .repositories)
    XCTAssertEqual(makeTabs().repositories.map(\.id), [])
  }

  func testATabWaitsForARepositoryThatLeftTheConfiguration() {
    let tabs = makeTabs()
    for entry in entries { tabs.open(entry) }
    let others = Array(entries.dropLast())
    XCTAssertEqual(tabs.current(in: others), .repositories)
    XCTAssertEqual(names(tabs, in: others), ["app", "library"])
    XCTAssertEqual(tabs.current(in: entries), .repository(entries[2].id))
    tabs.selection = .repository(entries[1].id)
    tabs.close(entries[1].id, in: others)
    XCTAssertEqual(tabs.selection, .repository(entries[0].id), "Only a tab that can be seen comes to the front")
  }

  func testWhatIsGoneGivesWayToTheMainCheckout() {
    let tab = RepositoryTab(id: entries[0].id, runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    let main = RepositoryTab.Detail.place(.checkout(entries[0].checkouts[1]))
    XCTAssertEqual(tab.detail(in: entries[0]), main)
    XCTAssertEqual(tab.selection(in: entries[0]), .checkout("/work/app"))
    for item in [RepositoryOutline.Item.checkout("/gone"), .session("gone"), .branch("local:gone"), .stash("gone"), .tag("gone")] {
      tab.show(item, in: entries[0])
      XCTAssertEqual(tab.detail(in: entries[0]), main)
      XCTAssertEqual(tab.selection(in: entries[0]), .checkout("/work/app"))
    }
    let unread = RepositoryEntry(workspaceID: "personal", path: "/work/app")
    XCTAssertNil(tab.detail(in: unread))
    XCTAssertNil(tab.selection(in: unread))
  }

  func testAnotherCheckoutStartsFromItsOwnCommit() {
    let tab = RepositoryTab(id: entries[0].id, runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    tab.show(.checkout("/work/app"), in: entries[0])
    tab.browser.pickedRow = "older"
    tab.show(.checkout("/work/app"), in: entries[0])
    XCTAssertEqual(tab.browser.pickedRow, "older")
    tab.show(.checkout("/work/app-side"), in: entries[0])
    XCTAssertNil(tab.browser.pickedRow)
  }

  func testTheDotSaysWhatNeedsAttention() {
    let state = { (changes: [Int], behind: Int) in
      let checkouts = changes.enumerated().map { index, count in
        CheckoutEntry(
          status: CheckoutStatus(
            path: index == 0 ? "/work/app" : "/work/other", branch: "b", head: "h",
            upstream: .init(name: "origin/b", behind: index == 0 ? behind : 9), changes: .init(count: count)))
      }
      return RepositoryEntry(workspaceID: "personal", path: "/work/app", checkouts: checkouts).tabState
    }
    XCTAssertNil(state([0, 0], 0), "Only the main checkout is expected to follow its remote")
    XCTAssertEqual(state([0, 2], 3), .changed)
    XCTAssertEqual(state([0, 0], 3), .behind)
  }

  func testAWorktreeInsideTheRepositoryHasAShortName() {
    XCTAssertEqual(entries[0].folder(of: "/work/app/.worktrees/one"), ".worktrees/one")
    XCTAssertEqual(entries[0].folder(of: "/work/app-side"), "/work/app-side")
  }
}

@MainActor final class WindowTabStripTests: XCTestCase {
  func testTheSearchStaysInTheWindowHoweverManyTabsAreOpen() async throws {
    let repositories = (1...40).map { RepositoryEntry(workspaceID: "personal", path: "/work/repository-\($0)") }
    let directory = try makeTemporaryDirectory(prefix: "WindowTabStrip")
    defer { try? FileManager.default.removeItem(at: directory) }
    var places: [CGFloat] = []
    for count in [2, 40] {
      let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("\(count)").path))
      let tabs = OpenedTabs(
        runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: RepositoryWriter(runtime: fixtureRuntime),
        preferences: preferences)
      for repository in repositories.prefix(count) { tabs.open(repository) }
      let strip = WindowTabStrip(tabs: tabs, workspaces: [], repositories: repositories, isFullScreen: false, search: {})
      let window = HostedView(strip, width: 900, height: 60)
      defer { window.close() }
      let last = "tab-\(repositories[count - 1].id)"
      try await window.waitFor(last)
      let search = try XCTUnwrap(window.location(of: "window-search-open")?.x)
      places.append(search)
      try await waitUntil { window.location(of: last).map { (300...search).contains($0.x) } == true }
      XCTAssertTrue(window.isSelected(last))
      let activity = try XCTUnwrap(window.location(of: "tab-activity")?.x)
      XCTAssertTrue((200...300).contains(activity), "\(activity)")
    }
    XCTAssertEqual(places[0], places[1], accuracy: 1)
    XCTAssertTrue((800...900).contains(places[0]), "\(places[0])")
  }
}

/// The opened tab of `app`, in the window the Repositories tab is tested in.
@MainActor final class RepositoryTabViewTests: RepositoryWindowTestCase {
  private var tab: String { "tab-\(entry("app").id)" }

  func testNothingIsDrawnOverTheTabsWhereTheTitleBarIs() async throws {
    open(styleMask: [.titled, .resizable, .fullSizeContentView])
    try await window.waitFor("tab-activity")
    let view = try XCTUnwrap(window.panel.contentView)
    XCTAssertGreaterThan(view.safeAreaInsets.top, 0)
    let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)
    let scale = CGFloat(image.pixelsWide) / view.bounds.width
    let colors = try ["tab-repositories", "tab-activity"].map { name in
      let center = try XCTUnwrap(window.location(of: name))
      // Above the title of the tab.
      return try XCTUnwrap(image.colorAt(x: Int(center.x * scale), y: Int((view.bounds.height - center.y - 15) * scale)))
    }
    XCTAssertNotEqual(colors[0], colors[1], "Only the tab in front has the colour of what is below it")
  }

  func testADoubleClickOpensACheckoutInATab() async throws {
    open()
    try await window.doubleClick("worktree-\(work)") { self.window.isSelected(self.tab) }
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    XCTAssertNil(window.element("repository-search"))
    try await window.press("tab-repositories")
    try await window.waitFor("repository-search")
    XCTAssertEqual(tabs.browser.subject?.place, work)
    try await window.doubleClick(row("library")) { self.window.isSelected("tab-\(self.entry("library").id)") }
    XCTAssertEqual(tabs.repositories.map(\.id), [entry("app").id, entry("library").id])
  }

  func testOpensFromTheDetailsAndTheMenuAndClosesAgain() async throws {
    open()
    try await window.press("open-in-tab")
    try await waitUntil { self.window.isSelected(self.tab) }
    try await window.press("Close app")
    try await window.waitFor("repository-search")
    XCTAssertNil(window.element(tab))
    try await window.choose("Open in Tab", from: "worktree-\(work)")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") && self.window.isSelected(self.tab) }
    XCTAssertTrue(window.pressCommand("w"))
    try await window.waitFor("repository-search")
    XCTAssertFalse(window.pressCommand("w"), "Without an opened tab in front the window takes it")
  }

  func testSaysWhatFailedAndStaysAtTheLastCheckoutWhateverIsShown() async throws {
    let repository = URL(fileURLWithPath: app)
    for name in ["v1", "v2"] { try runGit(["tag", name], at: repository) }
    try runGit(["branch", "idle"], at: repository)
    open()
    let entry = try XCTUnwrap(model.repositories.first)
    tabs.open(entry, at: work)
    let (tab, editor) = (tabs.repositories[0], tabs.editor)
    let session = try XCTUnwrap(entry.sessions.first)
    try await window.press("section-tags")
    for item in ["session-\(session.id)", "tag-v1", "branch-local:idle"] {
      try await window.press(item)
      XCTAssertEqual(tab.checkout(in: entry)?.id, work)
      // The sidebar can do this while any of them is shown.
      await editor.perform(.createBranch("main", from: .init(name: "main"), .here), in: work, of: model.workspaces)?.value
      try await window.waitFor("edit-failure")
      XCTAssertTrue(window.text(of: "edit-failure").first?.contains("already exists") == true, item)
      try await window.press("dismiss-failure")
      try await waitUntil { self.window.element("edit-failure") == nil }
    }
    tab.show(.checkout(app), in: entry)
    XCTAssertEqual(tab.checkout(in: entry)?.id, app)
  }

  func testActionsGoWhereABranchIsCheckedOutMeanwhile() async throws {
    let repository = URL(fileURLWithPath: app)
    for name in ["idle", "other"] { try runGit(["branch", name], at: repository) }
    try runGit(["tag", "v1"], at: repository)
    open()
    tabs.open(try XCTUnwrap(model.repositories.first), at: work)
    let tab = tabs.repositories[0]
    try await window.press("branch-local:idle")
    let new = canonicalWorkspacePath(app) + "/.trees/idle"
    try runGit(["worktree", "add", "-q", new, "idle"], at: repository)
    await model.rescan()
    let entry = try XCTUnwrap(model.repositories.first { $0.path == app })
    try await waitUntil { tab.checkout(in: entry)?.id == new }
    tabs.editor[new].confirmation = .init(
      action: .fetch, question: .init(title: "About the new one", explanation: "", confirm: "Yes", cancel: "No"))
    try await waitUntil { self.window.panel.attachedSheet != nil }
    tabs.editor[new].confirmation = nil
    try await waitUntil { self.window.panel.attachedSheet == nil }
    tab.show(.tag("v1"), in: entry)
    XCTAssertEqual(tab.checkout(in: entry)?.id, new, "It was shown last")
    tab.show(.checkout(new), in: entry)
    try runGit(["worktree", "remove", "--force", new], at: repository)
    await model.rescan()
    let without = try XCTUnwrap(model.repositories.first { $0.path == app })
    XCTAssertEqual(tab.checkout(in: without)?.id, app, "That is what is shown in its place")
  }

  func testShowsEverythingInTheRepository() async throws {
    let repository = root.appendingPathComponent("app")
    try Data("put aside\n".utf8).write(to: repository.appendingPathComponent("later.txt"))
    try runGit(["stash", "push", "-q", "--include-untracked", "-m", "For later"], at: repository)
    try runGit(["tag", "v1"], at: repository)
    try runGit(["branch", "idle"], at: repository)
    try runGit(["update-ref", "refs/remotes/origin/main", "main"], at: repository)
    open()
    tabs.open(try XCTUnwrap(model.repositories.first), at: app)
    try await window.press(
      "stash-\(try GitOutput.line(from: String(decoding: fixtureGit(["rev-parse", "stash"], at: repository), as: UTF8.self)))")
    try await window.waitFor("file-later.txt")
    try await window.waitFor("put aside")
    XCTAssertNil(window.element("tag-v1"))
    try await window.press("section-tags")
    try await window.press("tag-v1")
    try await window.waitFor("file-README.md")
    // A branch that isn’t checked out has no files, so its history stands in for File Status until a checkout is picked again.
    tabs.repositories[0].browser.section = .changes
    try await window.press("branch-local:idle")
    try await waitUntil { self.window.outline.contains("Not checked out") }
    try await window.waitFor("Against main")
    try await window.waitFor("history-" + (model.repositories.first?.main?.status.head ?? ""))
    XCTAssertNil(window.element("File Status"))
    try await window.press("section-remote:origin")
    try await window.press("branch-remote:origin/main")
    try await waitUntil { self.window.outline.contains("On a remote") }
    // A branch in a worktree is shown through it.
    try await window.press("branch-local:work")
    try await window.waitFor("File Status")
    XCTAssertTrue(window.isSelected("branch-local:work"))
    XCTAssertTrue(window.text(of: "branch-local:work").contains { $0.contains("Worktree") }, window.outline)
    try await window.waitFor("file-notes.txt")
    tabs.repositories[0].browser.section = .comparison
    try await window.waitFor("No Changes")
    try await window.press("checkout-main")
    try await window.waitFor("This Is main")

    tabs.repositories[0].search = "idle"
    try await waitUntil { self.window.element("checkout-main") == nil && self.window.element("branch-local:idle") != nil }
    tabs.repositories[0].search = "nowhere"
    try await window.waitFor("Nothing Found")
  }

  func testSaysWhichPartOfTheRepositoryCouldNotBeRead() async throws {
    var reader = RepositoryReader(runtime: fixtureRuntime)
    let capture = reader.capture
    let unreadable = ["refs/heads", "stash", "refs/tags"]
    reader.capture = { query in
      if let name = unreadable.first(where: { name in query.arguments.contains { $0.contains(name) } }) {
        throw LogbookError.invalid("No \(name).")
      }
      return try capture(query)
    }
    open(reader: reader)
    tabs.open(try XCTUnwrap(model.repositories.first), at: app)
    for failure in [
      "Branches couldn’t be read. No refs/heads.", "Stashes couldn’t be read. No stash.", "Tags couldn’t be read. No refs/tags.",
    ] { try await window.waitFor(failure) }
    XCTAssertNotNil(window.element("checkout-main"), "What the scan found stays")
  }

  func testTheComparisonFollowsTheDefaultBranch() async throws {
    let worktree = root.appendingPathComponent("app-work")
    try runGit(["add", "notes.txt"], at: worktree)
    try runGit(["commit", "-q", "-m", "Take notes"], at: worktree)
    await model.rescan()
    open()
    tabs.browser.section = .comparison
    tabs.open(try XCTUnwrap(model.repositories.first), at: work)
    try await window.waitFor("file-notes.txt")
    try runGit(["merge", "-q", "--ff-only", "work"], at: root.appendingPathComponent("app"))
    await model.rescan()
    try await window.waitFor("No Changes")
  }

  func testASessionLeadsToItsWorktree() async throws {
    open()
    let repository = try XCTUnwrap(model.repositories.first)
    let session = try XCTUnwrap(repository.sessions.first)
    XCTAssertEqual(session.claims.map(\.checkout), [work])
    tabs.open(repository)
    try await window.press("session-\(session.id)")
    try await window.waitFor("Where It Works")
    XCTAssertTrue(window.outline.contains("1 file"), window.outline)
    XCTAssertNotNil(window.element("message-session"))
    try await window.press("show-checkout")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    XCTAssertNil(window.element("Where It Works"))
    try await window.press("tool-clean-up")
    try await waitUntil { self.window.panel.attachedSheet != nil }
    XCTAssertEqual(model.cleanup.presentation?.scope, .entry(repository: app, branch: "work", worktreePath: work))
    model.cleanup.dismiss()
    try await waitUntil { self.window.panel.attachedSheet == nil }
  }

  func testASessionSaysWhenItsWorktreeIsGoneAndLinksItsPullRequest() async throws {
    _ = try registerWork(
      in: store, sessionID: "other", repositoryPath: root.appendingPathComponent("app").path, branch: "gone", summary: "Move it",
      worktreePath: root.appendingPathComponent("app-gone").path, pullRequestURL: "https://github.com/owner/app/pull/7",
      pullRequestState: .merged)
    await model.refresh()
    open()
    let repository = try XCTUnwrap(model.repositories.first)
    let session = try XCTUnwrap(repository.sessions.first { $0.title == "Move it" })
    tabs.open(repository)
    try await window.press("session-\(session.id)")
    try await waitUntil { self.window.outline.contains("which no longer has this branch") }
    XCTAssertNil(window.element("show-checkout"))
    XCTAssertTrue(window.outline.contains("#7"), window.outline)
    XCTAssertTrue(window.outline.contains("Merged"), window.outline)
  }

  func testTheArrowKeysAndCleanUpWorkInTheTab() async throws {
    try runGit(["branch", "zoo"], at: root.appendingPathComponent("app"))
    open()
    tabs.open(try XCTUnwrap(model.repositories.first))
    try await window.moveKeyboard(to: "branch-local:main")
    window.press(.downArrow)
    try await window.press(.downArrow) { self.window.isSelected("branch-local:zoo") }
    try await window.press(.upArrow) { self.window.isSelected("branch-local:work") }
    try await window.choose("Clean Up…", from: "worktree-\(work)")
    try await waitUntil { self.window.panel.attachedSheet != nil }
    XCTAssertEqual(model.cleanup.presentation?.scope, .entry(repository: app, branch: "work", worktreePath: work))
    model.cleanup.dismiss()
    try await waitUntil { self.window.panel.attachedSheet == nil }
  }

  func testRemembersWhatIsFoldedAndOpened() async throws {
    open()
    tabs.open(try XCTUnwrap(model.repositories.first))
    try await window.press("section-checkouts")
    try await waitUntil { self.window.element("checkout-main") == nil }
    window.close()
    open()
    try await window.press(tab)
    try await window.waitFor("section-checkouts")
    XCTAssertNil(window.element("checkout-main"))
    try await window.press("section-checkouts")
    try await window.waitFor("checkout-main")
  }

  func testSaysThatAnOpenedRepositoryIsMissing() async throws {
    try FileManager.default.removeItem(at: root.appendingPathComponent("library"))
    await model.rescan()
    open()
    tabs.open(try XCTUnwrap(model.repositories.last))
    try await window.waitFor("missing-repository")
  }

  func testSaysThatAnOpenedRepositoryCannotBeRead() async throws {
    try Data("[".utf8).write(to: root.appendingPathComponent("library/.git/config"))
    await model.rescan()
    open()
    tabs.open(try XCTUnwrap(model.repositories.last))
    try await window.waitFor("Nothing to Show")
    XCTAssertTrue(window.outline.contains("Git couldn’t read"))
  }
}
