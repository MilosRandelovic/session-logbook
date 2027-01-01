import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

/// The window over a workspace with the repositories `app`, which has a worktree with work in it, and `library`, which is clean.
@MainActor final class RepositoriesViewTests: XCTestCase {
  private var model: LogbookModel!
  private var store: LogbookStore!
  private var root: URL!
  private var preferences: UserDefaults!
  private var browser: RepositoryBrowser!
  private var window: HostedView!
  /// The path the model has for a folder of the workspace.
  private func path(_ name: String) -> String { (model.workspaces.first?.path ?? "") + "/" + name }
  private func entry(_ name: String) -> RepositoryEntry { RepositoryEntry(workspaceID: model.workspaces.first?.id ?? "", path: path(name)) }
  private func row(_ name: String) -> String { "repository-\(entry(name).id)" }
  private var app: String { path("app") }
  private var work: String { canonicalWorkspacePath(path("app-work")) }

  override func setUp() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    self.store = store
    root = URL(fileURLWithPath: canonicalPath(directory)).appendingPathComponent("workspace")
    for name in ["app", "library"] { try initializeRepository(at: root.appendingPathComponent(name)) }
    let work = root.appendingPathComponent("app-work")
    try runGit(["worktree", "add", "-q", "-b", "work", work.path], at: root.appendingPathComponent("app"))
    try Data("one\ntwo\n".utf8).write(to: work.appendingPathComponent("notes.txt"))
    let workspace = LogbookConfiguration.Workspace(
      name: "personal", root: root.path, repositories: [.init(name: "app"), .init(name: "library")])
    let text = try LogbookConfiguration.editing("", with: .addWorkspace(workspace)).text
    try Data(text.utf8).write(to: store.fixtureConfiguration.fileURL)
    try store.fixtureConfiguration.synchronize(store)
    _ = try registerWork(in: store, repositoryPath: root.appendingPathComponent("app").path, branch: "work", worktreePath: work.path)
    preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: GitDiscovery(runtime: fixtureRuntime),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
  }

  override func tearDown() async throws {
    window?.close()
    window = nil
    await model.cancelActions()
  }

  /// Afterwards the window refreshes the model itself, so a test makes its changes before.
  private func open() {
    browser = RepositoryBrowser(reader: RepositoryReader(runtime: fixtureRuntime))
    window = HostedView(ContentView(model: model, preferences: preferences, browser: browser))
  }

  func testPicksAWorktreeAndShowsItsFilesHistoryAndBranches() async throws {
    open()
    try await window.waitFor(row("app"))
    // There is something to look at from the start.
    try await waitUntil { self.browser.subject == .init(repository: self.entry("app").id, checkout: self.app) }
    XCTAssertNil(window.element("Add app"), "A claim names the folder by its real path, which is the listed one")
    XCTAssertTrue(window.text(of: "worktree-\(work)").contains { $0.contains("Codex, working") }, window.outline)
    try await window.press("worktree-\(work)")
    try await waitUntil { self.browser.subject == .init(repository: self.entry("app").id, checkout: self.work) }
    try await waitUntil { self.window.isSelected("worktree-\(self.work)") }
    XCTAssertFalse(window.isSelected(row("app")))
    // The changes of the picked worktree are at the top of the history and picked from the start.
    try await window.waitFor("file-notes.txt")
    try await window.waitFor("two")
    browser.section = .changes
    try await window.waitFor("file-notes.txt")
    browser.section = .branches
    try await window.waitFor("branch-local:work")
    try await window.press(row("library"))
    try await waitUntil { self.window.element("branch-local:work") == nil && self.window.element("branch-local:main") != nil }
    browser.section = .changes
    try await window.waitFor("Nothing to Commit")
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
    XCTAssertEqual(model.cleanupPresentation?.scope, .repository(path("library")))
    try await waitUntil { self.window.panel.attachedSheet != nil }
    model.dismissCleanup()
    try await waitUntil { self.window.panel.attachedSheet == nil }
    try await window.choose("Clean Up…", from: "worktree-\(work)")
    try await waitUntil { !self.model.cleanupCandidates.isEmpty }
    XCTAssertEqual(model.cleanupCandidates.compactMap(\.path), [work])
    model.dismissCleanup()
    try await waitUntil { self.window.panel.attachedSheet == nil }
  }

  func testSaysWhyARepositoryHasNothingToShow() async throws {
    try FileManager.default.removeItem(at: root.appendingPathComponent("library"))
    await model.rescan()
    open()
    try await window.press(row("library"))
    try await window.waitFor("Not on this Mac")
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
