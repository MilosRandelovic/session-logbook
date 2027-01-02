import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

final class FolderLocationTests: XCTestCase {
  func testFindsTheInnermostCheckoutInsideTheWorkspaces() throws {
    let temporary = try makeTemporaryDirectory(prefix: "FolderLocation")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let root = URL(fileURLWithPath: canonicalPath(temporary))
    let workspace = root.appendingPathComponent("work")
    for folder in ["work/app/.git", "work/app/Sources/Deep", "work/app/emptied", "work/plain", "work/.git", "other/app/.git"] {
      try ScriptFixture.makeDirectory(root.appendingPathComponent(folder))
    }
    try ScriptFixture.makeDirectory(workspace.appendingPathComponent("app/inner/Sources"))
    try Data("gitdir: elsewhere\n".utf8).write(to: workspace.appendingPathComponent("app/inner/.git"))
    for (name, main) in [
      ("worktree", workspace.path + "/app/.git/worktrees"), ("relative", "../app/.git/worktrees"),
      ("foreign", root.path + "/other/app/.git/worktrees"), ("submodule", "../app/.git/modules"),
      // What is left when a main checkout was deleted and its worktree took its place.
      ("itself", ".git/worktrees"), ("of-workspace", "../.git/worktrees"), ("of-moved", "../moved/.git/worktrees"),
      ("of-emptied", "../app/emptied/.git/worktrees"), ("of-disconnected", root.path + "/disconnected/app/.git/worktrees"),
    ] {
      try ScriptFixture.makeDirectory(workspace.appendingPathComponent(name))
      try Data("gitdir: \(main)/\(name)\n".utf8).write(to: workspace.appendingPathComponent(name + "/.git"))
    }
    for (name, target) in [("linked", "work/app/Sources"), ("escape", "other/app")] {
      try FileManager.default.createSymbolicLink(
        at: workspace.appendingPathComponent(name), withDestinationURL: root.appendingPathComponent(target))
    }
    let workspaces = ["work", "disconnected"].map {
      WorkspaceRoot(id: $0, path: root.appendingPathComponent($0).path, name: $0, addedAt: Date(timeIntervalSince1970: 0))
    }
    let app = workspace.appendingPathComponent("app").path
    for (folder, expected) in [
      ("work/app", .checkout(app)), ("work/app/Sources/Deep", .checkout(app)), ("work/linked", .checkout(app)),
      ("work/app/inner/Sources", .checkout(app + "/inner")), ("work/plain", .workspace), ("work", .workspace), ("other/app", .outside),
      ("work/worktree", .checkout(workspace.path + "/worktree", main: app)),
      ("work/relative", .checkout(workspace.path + "/relative", main: app)), ("work/foreign", .checkout(workspace.path + "/foreign")),
      ("work/itself", .workspace), ("work/of-workspace", .checkout(workspace.path + "/of-workspace")),
      ("work/submodule", .checkout(workspace.path + "/submodule")), ("work/of-moved", .workspace), ("work/of-emptied", .workspace),
      ("work/of-disconnected", .workspace), ("work/escape", .outside), ("work/missing", .outside), ("work/../other/app", .outside),
    ] as [(String, FolderLocation)] {
      XCTAssertEqual(FolderLocation(root.appendingPathComponent(folder).path, workspaces: workspaces), expected, folder)
    }
  }
}

final class CommandTests: XCTestCase {
  func testOpensAFolderInTheAppItBelongsTo() throws {
    let temporary = try makeTemporaryDirectory(prefix: "Logbook Command")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let root = URL(fileURLWithPath: canonicalPath(temporary))
    let contents = try BundleFixture.assemble(at: root)
    let command = contents.appendingPathComponent("Resources/bin/logbook").path
    let stubs = root.appendingPathComponent("stubs")
    try ScriptFixture.writeExecutable("#!/bin/sh\nprintf '[%s]' \"$@\"\n", to: stubs.appendingPathComponent("open"))
    for folder in ["here/with a space", "here/-dash", "elsewhere/with a space"] {
      try ScriptFixture.makeDirectory(root.appendingPathComponent(folder))
    }
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("here/link"), withDestinationURL: root.appendingPathComponent("elsewhere"))
    let info = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: contents.appendingPathComponent("Info.plist")), format: nil)
        as? [String: Any])
    let identifier = try XCTUnwrap(info["CFBundleIdentifier"] as? String)
    let types = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
    XCTAssertEqual(types.map { $0["LSItemContentTypes"] as? [String] }, [["public.folder"]])
    XCTAssertEqual(types.map { $0["LSHandlerRank"] as? String }, ["Alternate"], "Finder stays the one that opens folders")

    let here = root.appendingPathComponent("here").path
    let run = { (arguments: [String]) in
      // `cd` prints nothing and doesn't search other folders, whatever the shell of the caller is set up for.
      try ScriptFixture.bash(
        ["-c", #"cd "$1" && shift && exec "$@""#, "run", here, command] + arguments,
        environment: ["CDPATH": root.appendingPathComponent("elsewhere").path], stubs: stubs)
    }
    for (arguments, folder) in [
      ([], here), (["with a space"], here + "/with a space"), ([here + "/with a space/"], here + "/with a space"), ([".."], root.path),
      (["--", "-dash"], here + "/-dash"), (["link"], root.appendingPathComponent("elsewhere").path),
    ] as [([String], String)] {
      let result = try run(arguments)
      XCTAssertEqual(result.standardOutput, "[-b][\(identifier)][\(folder)]", "\(arguments)")
      XCTAssertEqual(result.status, 0, "\(arguments)")
    }
    for (arguments, status, message) in [
      (["missing"], 1, "logbook: missing isn’t a folder"), (["-x"], 64, "Usage: logbook"), (["a", "b"], 64, "Usage: logbook"),
    ] as [([String], Int32, String)] {
      let result = try run(arguments)
      XCTAssertEqual(result.standardOutput, "", "\(arguments)")
      XCTAssertEqual(result.status, status, "\(arguments)")
      XCTAssertTrue(result.standardError.hasPrefix(message), "\(arguments) \(result.standardError)")
    }
    let help = try run(["--help"])
    XCTAssertTrue(help.standardOutput.hasPrefix("Usage: logbook [folder]\n"), help.standardOutput)
    XCTAssertEqual(help.status, 0)
  }
}

@MainActor final class FolderOpeningTests: RepositoryWindowTestCase {
  private func open(_ folder: String) { tabs.folder = root.appendingPathComponent(folder) }

  /// Waits for an alert with this title and answers it.
  private func answer(_ title: String, with button: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func alert() -> [NSView] { window.panel.attachedSheet?.contentView.map(views) ?? [] }
    try await waitUntil(file: file, line: line) { alert().contains { ($0 as? NSTextField)?.stringValue == title } }
    let buttons = alert().compactMap { $0 as? NSButton }
    try XCTUnwrap(buttons.first { $0.title == button }, "\(buttons.map(\.title))", file: file, line: line).performClick(nil)
    try await waitUntil(file: file, line: line) { self.window.panel.attachedSheet == nil }
  }

  func testOpensTheCheckoutAFolderIsIn() async throws {
    try ScriptFixture.makeDirectory(root.appendingPathComponent("app-work/Sources"))
    open()
    open("app-work/Sources")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("app").id)") && self.window.isSelected("worktree-\(self.work)") }
    XCTAssertNil(tabs.folder)

    XCTAssertTrue(window.pressCommand("k"))
    try await window.waitFor("window-search")
    open("library")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("library").id)") }
    XCTAssertNil(window.element("window-search"))
    open("app")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("app").id)") && self.window.isSelected("checkout-main") }
    open("")
    try await window.waitFor("repository-search")
    XCTAssertEqual(tabs.repositories.map(\.id), [entry("app").id, entry("library").id])
  }

  func testWaitsForTheWorkspacesWhenTheAppStartsWithAFolder() async throws {
    let library = entry("library").id
    await model.cancelActions()
    model = makeModel()
    open()
    open("library")
    try await waitUntil { self.window.isSelected("tab-\(library)") }
    XCTAssertNil(window.panel.attachedSheet)
  }

  func testFindsAWorktreeThatIsNewerThanTheLastScan() async throws {
    open()
    try await window.waitFor(row("app"))
    let new = root.appendingPathComponent("app-new")
    try runGit(["worktree", "add", "-q", "-b", "new", new.path], at: root.appendingPathComponent("app"))
    open("app-new")
    try await waitUntil { self.window.isSelected("worktree-\(new.path)") }
    XCTAssertNil(tabs.folder)
  }

  func testFindsAWorktreeThatIsNewerThanAScanUnderWay() async throws {
    let discovery = HeldDiscovery()
    await model.cancelActions()
    model = makeModel(discovery: discovery)
    await model.refresh()
    open()
    try await window.waitFor(row("app"))
    await discovery.hold()
    model.reloadScan()
    try await waitUntil { await discovery.isWaiting }
    let new = root.appendingPathComponent("app-new")
    try runGit(["worktree", "add", "-q", "-b", "new", new.path], at: root.appendingPathComponent("app"))
    open("app-new")
    // The folder is looked for once before the scan that can't know it ends.
    let before = model.claimReviewRevision
    try await waitUntil { self.model.claimReviewRevision > before }
    await discovery.release()
    try await waitUntil { self.window.isSelected("worktree-\(new.path)") }
    XCTAssertNil(window.panel.attachedSheet)
  }

  func testStopsWaitingAlsoWhenOneScanFollowsAnother() async throws {
    try initializeRepository(at: root.appendingPathComponent("new"))
    open()
    try await window.waitFor(row("app"))
    // Without a pause in between, so that one is always under way when the window looks for the folder.
    let scans = Task {
      while !Task.isCancelled {
        await model.rescan()
        if model.isDiscovering { await Task.yield() }
      }
    }
    try await waitUntil { self.model.isDiscovering }
    open("new")
    try await answer("“new” Isn’t in Logbook", with: "Cancel")
    scans.cancel()
    await scans.value
  }

  func testASecondFolderWaitsForAScanOfItsOwn() async throws {
    let discovery = HeldDiscovery()
    await model.cancelActions()
    model = makeModel(discovery: discovery)
    await model.refresh()
    try initializeRepository(at: root.appendingPathComponent("new"))
    open()
    try await window.waitFor(row("app"))
    await discovery.hold()
    open("new")
    try await waitUntil { await discovery.isWaiting }
    let second = root.appendingPathComponent("app-second")
    try runGit(["worktree", "add", "-q", "-b", "second", second.path], at: root.appendingPathComponent("app"))
    let before = model.claimReviewRevision
    open("app-second")
    try await waitUntil { self.model.claimReviewRevision > before }
    await discovery.release()
    try await waitUntil { self.window.isSelected("worktree-\(second.path)") }
    XCTAssertNil(window.panel.attachedSheet)
  }

  func testOffersTheMainCheckoutOfAWorktree() async throws {
    let new = root.appendingPathComponent("new")
    try initializeRepository(at: new)
    let worktree = root.appendingPathComponent("new-work")
    try runGit(["worktree", "add", "-q", "-b", "side", worktree.path], at: new)
    open()
    open("new-work")
    try await answer("“new” Isn’t in Logbook", with: "Add Repository")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("new").id)") && self.window.isSelected("worktree-\(worktree.path)") }
    XCTAssertEqual(
      try store.fixtureConfiguration.read()?.configuration.workspaces.first?.repositories.map(\.name), ["app", "library", "new"])
  }

  func testShowsTheRepositoryOfAWorktreeThatGitHasLost() async throws {
    let moved = root.appendingPathComponent("app-moved")
    try FileManager.default.moveItem(at: URL(fileURLWithPath: work), to: moved)
    open()
    open("app-moved")
    try await answer("“app-moved” Isn’t Among the Worktrees of “app”", with: "OK")
    XCTAssertTrue(window.isSelected("tab-\(entry("app").id)"))
    XCTAssertNil(tabs.folder)
  }

  func testLeavesItToTheTabToSayThatTheRepositoryOfAWorktreeCannotBeRead() async throws {
    try FileManager.default.moveItem(at: URL(fileURLWithPath: work), to: root.appendingPathComponent("app-moved"))
    try Data("broken\n".utf8).write(to: root.appendingPathComponent("app/.git/HEAD"))
    open()
    open("app-moved")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("app").id)") && self.tabs.folder == nil }
    try await window.waitFor("Couldn’t be read")
    await window.settle()
    XCTAssertNil(window.panel.attachedSheet)
  }

  func testOffersToAddARepositoryThatIsNotListed() async throws {
    try initializeRepository(at: root.appendingPathComponent("new"))
    open()
    open("new")
    try await answer("“new” Isn’t in Logbook", with: "Cancel")
    XCTAssertNil(tabs.folder)
    XCTAssertEqual(tabs.repositories.map(\.id), [])
    open("new")
    try await answer("“new” Isn’t in Logbook", with: "Add Repository")
    try await waitUntil { self.window.isSelected("tab-\(self.entry("new").id)") }
    XCTAssertEqual(
      try store.fixtureConfiguration.read()?.configuration.workspaces.first?.repositories.map(\.name), ["app", "library", "new"])
  }

  func testSaysThatAFolderIsInNoWorkspace() async throws {
    let other = root.deletingLastPathComponent().appendingPathComponent("other")
    try initializeRepository(at: other)
    open()
    tabs.folder = other
    try await answer("“other” Isn’t in a Workspace", with: "Cancel")
    XCTAssertEqual(tabs.repositories.map(\.id), [])
    XCTAssertNil(tabs.folder)
  }
}
