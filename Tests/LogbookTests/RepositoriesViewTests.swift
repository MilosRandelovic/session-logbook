import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

@MainActor final class RepositoriesViewTests: RepositoryWindowTestCase {
  func testPicksAWorktreeAndShowsItsFilesHistoryAndBranches() async throws {
    open()
    try await window.waitFor(row("app"))
    // There is something to look at from the start.
    try await waitUntil { self.browser.subject == .init(repository: self.entry("app").id, place: self.app) }
    XCTAssertNil(window.element("Add app"), "A claim names the folder by its real path, which is the listed one")
    XCTAssertTrue(window.text(of: "worktree-\(work)").contains { $0.contains("Codex, working") }, window.outline)
    try await window.press("worktree-\(work)")
    try await waitUntil { self.browser.subject == .init(repository: self.entry("app").id, place: self.work) }
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    XCTAssertFalse(window.isSelected(row("app")))
    // The changes of the picked worktree are at the top of the history and picked from the start.
    try await window.waitFor("file-notes.txt")
    try await window.waitFor("two")
    browser.section = .changes
    try await window.waitFor("file-notes.txt")
    try await window.waitFor("new file")
    browser.section = .comparison
    try await window.waitFor("No Changes")
    XCTAssertNil(window.element("Branches"))
    browser.section = .branches
    try await window.press(row("app"))
    try await window.waitFor("branch-local:work")
    XCTAssertNil(window.element("Against main"))
    XCTAssertNil(window.element("tool-clean-up"))
    try await window.press(row("library"))
    try await waitUntil { self.window.element("branch-local:work") == nil && self.window.element("branch-local:main") != nil }
    browser.section = .changes
    try await window.waitFor("Nothing to Commit")
  }

  func testShowsWhatABranchHasThatTheDefaultBranchLacks() async throws {
    let (main, worktree) = (root.appendingPathComponent("app"), root.appendingPathComponent("app-work"))
    for subject in ["Mine", "Mine too"] { try runGit(["commit", "-q", "--allow-empty", "-m", subject], at: worktree) }
    let heads = try ["HEAD", "HEAD~1"].map { GitOutput.line(from: try fixtureGit(["rev-parse", $0], at: worktree)) ?? "" }
    await model.rescan()
    open()
    try await window.press("worktree-\(work)")
    browser.section = .comparison
    for head in heads { try await window.waitFor("ahead-\(head)") }
    try await waitUntil { self.window.text(of: "place-note") == ["2 commits ahead"] }
    XCTAssertNotNil(window.element("Changed against main"), "The commits are shown although no file differs")

    for subject in ["Theirs", "Theirs too", "Theirs again"] { try runGit(["commit", "-q", "--allow-empty", "-m", subject], at: main) }
    model.reloadScan()
    try await waitUntil { self.window.text(of: "place-note") == ["2 commits ahead, 3 behind"] }
  }

  func testTheTabsKeepWhatWasPickedInEach() async throws {
    open()
    try await window.press("worktree-\(work)")
    try await window.press("tab-activity")
    try await window.waitFor("activity-search")
    XCTAssertNil(window.element(row("app")))
    try await window.press("tab-repositories")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
  }

  func testTheKeyboardMovesThroughTheListsAndOpensATab() async throws {
    try Data("new\n".utf8).write(to: root.appendingPathComponent("app-work/other.txt"))
    await model.rescan()
    open()
    try await window.moveKeyboard(to: row("app"))
    try await window.press(.downArrow) { self.window.isSelected("worktree-\(self.work)") }
    browser.section = .changes
    try await window.moveKeyboard(to: "file-notes.txt")
    try await window.press(.downArrow) { self.window.isSelected("file-other.txt") }
    try await window.press(.upArrow) { self.window.isSelected("file-notes.txt") }
    browser.section = .history
    try await window.moveKeyboard(to: "history-uncommitted:\(work)")
    let head = try XCTUnwrap(model.repositories.first?.main?.status.head)
    try await window.press(.downArrow) { self.window.isSelected("history-\(head)") }
    try await window.press(.upArrow) { self.window.isSelected("history-uncommitted:\(self.work)") }

    try await window.moveKeyboard(to: "worktree-\(work)")
    try await window.press(.upArrow) { self.window.isSelected(self.row("app")) }
    try await window.press(.downArrow) { self.window.isSelected("worktree-\(self.work)") }
    try await window.press(.returnKey) { self.window.isSelected("tab-\(self.entry("app").id)") }
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
  }

  func testEveryKeyMovesOnAlsoWhenTwoComeAtOnce() async throws {
    for name in ["other.txt", "third.txt"] { try Data("new\n".utf8).write(to: root.appendingPathComponent("app-work/" + name)) }
    try runGit(["commit", "--allow-empty", "-q", "-m", "Second"], at: root.appendingPathComponent("app"))
    await model.rescan()
    open()
    let pressTwice = { (row: String) in
      self.window.press(.downArrow)
      try await self.window.press(.downArrow) { self.window.isSelected(row) }
    }
    try await window.moveKeyboard(to: row("app"))
    try await pressTwice(row("library"))
    try await window.press("worktree-\(work)")
    browser.section = .changes
    try await window.moveKeyboard(to: "file-notes.txt")
    try await pressTwice("file-third.txt")
    browser.section = .history
    try await window.moveKeyboard(to: "history-uncommitted:\(work)")
    try await pressTwice("history-\(try XCTUnwrap(model.repositories.first?.worktrees.first?.status.head))")
  }

  func testAWorktreeThatIsGoneGivesWayToTheMainCheckoutUntilItIsBack() async throws {
    let app = root.appendingPathComponent("app")
    open()
    try await window.press("worktree-\(work)")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    try runGit(["worktree", "remove", "--force", work], at: app)
    model.reloadScan()
    try await waitUntil { self.window.element("worktree-\(self.work)") == nil && self.window.isSelected(self.row("app")) }
    try runGit(["worktree", "add", "-q", work, "work"], at: app)
    model.reloadScan()
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") && !self.window.isSelected(self.row("app")) }
  }

  func testTheHistoryScrollsToTheCheckoutThatIsPicked() async throws {
    let app = root.appendingPathComponent("app")
    for number in 1...60 { try runGit(["commit", "-q", "--allow-empty", "-m", "\(number)"], at: app) }
    await model.rescan()
    let heads = try XCTUnwrap(model.repositories.first).checkouts.map(\.status.head)
    let isVisible: (_ commit: String) -> Bool = { commit in
      self.window.location(of: "history-\(commit)").map { (0...1_000).contains($0.y) } ?? false
    }
    open()
    try await window.press(row("app"))
    try await waitUntil { isVisible(heads[0]) && !isVisible(heads[1]) }
    try FileManager.default.removeItem(atPath: work + "/notes.txt")
    await model.rescan()
    try await window.press("worktree-\(work)")
    try await waitUntil { isVisible(heads[1]) && !isVisible(heads[0]) }
    XCTAssertTrue(window.isSelected("history-\(heads[1])"))

    // A scan that adds a row leaves the list where it was scrolled to.
    try await window.waitFor("file-README.md")
    await window.settle()
    window.scrollToTop(around: "history-\(heads[1])")
    try await waitUntil { isVisible(heads[0]) && !isVisible(heads[1]) }
    try Data("new\n".utf8).write(to: app.appendingPathComponent("new.txt"))
    await model.rescan()
    try await window.waitFor("history-uncommitted:\(self.app)")
    await window.settle()
    XCTAssertTrue(isVisible(heads[0]))
    XCTAssertFalse(isVisible(heads[1]))
  }

  func testSaysThatACheckoutHasNoCommitYet() async throws {
    let worktree = URL(fileURLWithPath: work)
    try runGit(["checkout", "-q", "--orphan", "fresh"], at: worktree)
    try runGit(["rm", "-rfq", "."], at: worktree)
    try FileManager.default.removeItem(at: worktree.appendingPathComponent("notes.txt"))
    await model.rescan()
    let head = try XCTUnwrap(model.repositories.first?.main?.status.head)
    open()
    try await window.press("worktree-\(work)")
    try await window.waitFor("No Commit Selected")
    XCTAssertTrue(window.outline.contains("fresh has no commits yet."), window.outline)
    try await window.press("history-\(head)")
    try await window.waitFor("file-README.md")
    browser.section = .comparison
    try await window.waitFor("fresh has nothing to compare yet.")
  }

  func testSaysThatTheFolderOfAWorktreeIsGone() async throws {
    try FileManager.default.removeItem(atPath: work)
    await model.rescan()
    open()
    try await window.press("worktree-\(work)")
    browser.section = .changes
    try await window.waitFor("Its folder is gone")
    XCTAssertTrue(window.outline.contains("git worktree prune"), window.outline)
  }

  func testRemembersWhatIsFoldedUpAndFiltered() async throws {
    open()
    try await window.press("Hide worktrees of app")
    try await waitUntil { self.window.element("worktree-\(self.work)") == nil }
    window.close()
    open()
    try await window.waitFor("Show worktrees of app")
    XCTAssertNil(window.element("worktree-\(work)"))
    try await window.press("Show worktrees of app")
    try await window.waitFor("worktree-\(work)")
    window.close()

    var state = RepositorySidebarState()
    state.options.worktrees = .with
    preferences.set(try JSONEncoder().encode(state), forKey: "repositorySidebar")
    open()
    try await window.waitFor("View options, 1 in use")
    let library = row("library")
    XCTAssertNil(window.element(library))
    try await window.press("Remove filter With worktrees")
    try await window.waitFor(library)
    window.close()

    preferences.set(Data("from another version".utf8), forKey: "repositorySidebar")
    open()
    try await window.waitFor("View options")
    try await window.waitFor(library)
  }

  func testFoldsUpAWorkspace() async throws {
    open()
    let workspace = try XCTUnwrap(model.workspaces.first)
    try await window.press("workspace-section-\(workspace.id)")
    try await waitUntil { self.window.element(self.row("app")) == nil }
    try await window.press("workspace-section-\(workspace.id)")
    try await window.waitFor(row("app"))
  }

  func testAddsARepositoryThatOnlyAClaimNames() async throws {
    let new = root.appendingPathComponent("new")
    try initializeRepository(at: new)
    _ = try registerWork(in: store, sessionID: "other", repositoryPath: new.path, branch: "main", worktreePath: new.path)
    await model.refresh()
    open()
    try await window.press("Add new")
    try await window.waitFor(row("new"))
    XCTAssertEqual(
      try store.fixtureConfiguration.read()?.configuration.workspaces.first?.repositories.map(\.name), ["app", "library", "new"])
    XCTAssertNil(window.element("Add new"))
  }

  func testOffersToCleanUpARepositoryAndASingleWorktree() async throws {
    open()
    try await window.choose("Clean Up…", from: row("library"))
    XCTAssertEqual(model.cleanup.presentation?.scope, .repository(path("library")))
    try await waitUntil { self.window.panel.attachedSheet != nil }
    model.cleanup.dismiss()
    try await waitUntil { self.window.panel.attachedSheet == nil }
    try await window.choose("Clean Up…", from: "worktree-\(work)")
    try await waitUntil { !self.model.cleanup.candidates.isEmpty }
    XCTAssertEqual(model.cleanup.candidates.compactMap(\.path), [work])
    model.cleanup.dismiss()
    try await waitUntil { self.window.panel.attachedSheet == nil }
  }

  func testReportsAProblemWithTheConfigurationInEveryTab() async throws {
    let file = store.fixtureConfiguration.fileURL
    let configuration = try Data(contentsOf: file)
    try Data("version: 1\nworkspaces: nope\n".utf8).write(to: file)
    await model.refresh()
    open()
    try await window.waitFor("sidebar-scan-status")
    let problem = ["Configuration needs attention, Line 2: “workspaces” must be a list."]
    XCTAssertEqual(window.text(of: "sidebar-scan-status"), problem)
    XCTAssertNotNil(window.element(row("app")), "What was loaded before stays")
    tabs.open(try XCTUnwrap(model.repositories.first))
    try await window.waitFor("checkout-main")
    XCTAssertEqual(window.text(of: "sidebar-scan-status"), problem)
    try configuration.write(to: file)
    try await waitUntil { !self.model.isRefreshing }
    await model.refresh()
    try await waitUntil { self.window.element("sidebar-scan-status") == nil }
  }

  func testSaysWhyThereIsNothingToListWhenTheConfigurationHasAMistake() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    self.store = store
    let empty = makeModel()
    await empty.refresh()
    window = HostedView(
      ContentView(
        model: empty, preferences: preferences,
        tabs: OpenedTabs(
          runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: RepositoryWriter(runtime: fixtureRuntime),
          preferences: preferences)))
    try await window.waitFor("No Workspaces")
    try Data("version: 1\nworkspaces: nope\n".utf8).write(to: store.fixtureConfiguration.fileURL)
    await empty.refresh()
    try await window.waitFor("Line 2: “workspaces” must be a list.")
    XCTAssertNil(window.element("No Workspaces"))
    XCTAssertNil(window.element("sidebar-scan-status"), "The same is not said twice")
    await empty.cancelActions()
  }

  func testShowsWhatAScanCouldNotRead() async throws {
    try Data().write(to: root.appendingPathComponent("library/.git/HEAD"))
    await model.rescan()
    open()
    try await window.press(row("library"))
    try await window.waitFor("Couldn’t be read")
    XCTAssertTrue(window.text(of: "sidebar-scan-status").contains("Scan incomplete"), window.outline)
    try await window.press("Show what couldn’t be read")
    try await waitUntil { self.window.popover(with: "scan-diagnostics-reload") != nil }
    let details = try XCTUnwrap(window.popover(with: "scan-diagnostics-reload"))
    defer { details.close() }
    XCTAssertTrue(window.text(in: details).contains("personal · library"), "\(window.text(in: details))")
  }

  func testKeepsAProblemInViewWhileTheNextScanRuns() async throws {
    let discovery = HeldDiscovery()
    await model.cancelActions()
    model = makeModel(discovery: discovery)
    try Data().write(to: root.appendingPathComponent("library/.git/HEAD"))
    await model.refresh()
    open()
    try await window.waitFor("sidebar-scan-status")
    await discovery.hold()
    model.reloadScan()
    try await waitUntil { await discovery.isWaiting }
    await window.settle()
    XCTAssertEqual(model.sidebarScanStatus, .scanning)
    XCTAssertTrue(window.text(of: "sidebar-scan-status").contains("Scan incomplete"), window.outline)
    XCTAssertNotNil(window.element("Show what couldn’t be read"))
    await discovery.release()
  }

  func testTheDetailsOfAProblemStayOpenInActivityWhileTheNextScanRuns() async throws {
    let discovery = HeldDiscovery()
    await model.cancelActions()
    model = makeModel(discovery: discovery)
    try Data().write(to: root.appendingPathComponent("library/.git/HEAD"))
    await model.refresh()
    open()
    tabs.selection = .activity
    try await window.waitFor("activity-search")
    try await window.press("sidebar-scan-status")
    try await waitUntil { self.window.popover(with: "scan-diagnostics-reload") != nil }
    let details = try XCTUnwrap(window.popover(with: "scan-diagnostics-reload"))
    defer { details.close() }
    let isReloadEnabled = { self.window.element("scan-diagnostics-reload", in: details)?.value(forKey: "accessibilityEnabled") as? Bool }
    await discovery.hold()
    let before = model.scanRevision
    model.reloadScan()
    try await waitUntil { await discovery.isWaiting }
    try await waitUntil { self.window.text(of: "sidebar-scan-status").contains { $0.contains(SidebarScanStatus.scanning.title) } }
    try await waitUntil { isReloadEnabled() == false }
    await discovery.release()
    try await waitUntil { self.model.scanRevision > before && isReloadEnabled() == true }
    await window.settle()
    XCTAssertTrue(details.isVisible)
  }

  func testAClaimInActivityOpensTheCheckoutItWorksIn() async throws {
    let claim = try XCTUnwrap(model.items.first)
    _ = try registerWork(in: store, sessionID: "other", repositoryPath: root.appendingPathComponent("new").path, branch: "main")
    await model.refresh()
    open()
    tabs.selection = .activity
    try await window.waitFor("activity-search")
    let other = try XCTUnwrap(model.items.first { $0.id != claim.id })
    XCTAssertNil(window.element("open-claim-\(other.id)"), "Its repository isn’t listed")
    try await window.press("open-claim-\(claim.id)")
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    XCTAssertEqual(tabs.selection, .repository(entry("app").id))
  }

  func testTheDetailsOfAWorktreeOfferToMessageItsSessionAndToCleanItUp() async throws {
    open()
    try await window.press("worktree-\(work)")
    try await window.waitFor("message-worker")
    try await window.press("tool-clean-up")
    try await waitUntil { self.window.panel.attachedSheet != nil }
    XCTAssertEqual(model.cleanup.presentation?.scope, .entry(repository: app, branch: "work", worktreePath: work))
    model.cleanup.dismiss()
    try await waitUntil { self.window.panel.attachedSheet == nil }
  }

  func testOnlyASessionWithAClaimCanBeWrittenTo() async throws {
    let now = fixtureRuntime.now()
    let detected = DetectedHarnessActivity(sessionID: "found", harness: "grok", workingDirectory: app, activityAt: now)
    let checkout = CheckoutEntry(status: CheckoutStatus(path: app, branch: "main", head: "h"), detected: detected)
    window = HostedView(WorkingBar(checkout: checkout, date: now))
    try await waitUntil { self.window.outline.contains("Grok") }
    XCTAssertNil(window.element("message-worker"))
  }

  func testSaysThatARepositoryIsMissing() async throws {
    try FileManager.default.removeItem(at: root.appendingPathComponent("library"))
    await model.rescan()
    open()
    try await window.press(row("library"))
    try await window.waitFor("missing-repository")
    XCTAssertNil(window.element("repository-section"))
  }
}

final class WindowLayoutTests: XCTestCase {
  func testASplitKeepsItsLengthInRangeAndRoomForTheOtherSide() {
    let shown: (_ length: Double, _ available: CGFloat) -> CGFloat = {
      SplitArrangement(axis: .horizontal, length: $0, range: 200...400).shownLength(in: $1)
    }
    XCTAssertEqual(shown(300, 1_000), 300)
    XCTAssertEqual(shown(100, 1_000), 200)
    XCTAssertEqual(shown(900, 1_000), 400)
    XCTAssertEqual(shown(400, 500), 340)
    XCTAssertEqual(shown(400, 100), 200, "A window too small for both keeps the first one usable")
  }
}
