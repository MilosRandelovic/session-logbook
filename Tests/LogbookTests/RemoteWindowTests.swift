import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

/// Repositories that are not as the configuration has them: with another remote, or not on this Mac.
final class RemoteWindowTests: RepositoryWindowTestCase {
  private var workspace: String { model.configured?.workspaces.first { $0.repositories.contains { $0.name == "app" } }?.name ?? "" }
  private var listed: [LogbookConfiguration.Repository] { model.configured?.workspaces.flatMap(\.repositories) ?? [] }
  private func text(_ name: String) -> String? { window.text(of: name).first }

  @discardableResult private func git(_ arguments: String..., at place: String? = nil) throws -> String {
    String(decoding: try fixtureGit(arguments, at: URL(fileURLWithPath: place ?? app)), as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private func configure(_ edits: @escaping @Sendable (_ workspace: String) -> [ConfigurationEdit]) async throws {
    try store.fixtureConfiguration.update(for: store) { edits($0.workspaces[0].name) }
    try await waitUntil { !self.model.isRefreshing }
    await model.refresh()
    await model.rescan()
  }

  /// What the model has, unlike `entry`, which only names it.
  private func found(_ name: String) -> RepositoryEntry? { model.repositories.first { $0.path == path(name) } }

  private func show(_ name: String) {
    open()
    browser.show(path(name), of: entry(name))
  }

  func testKeepsTheRemoteThatTheRepositoryHas() async throws {
    try git("remote", "add", "origin", "git@host:me/app.git")
    try await configure {
      [.setWorkspace($0, .remote("git@host-mine:me/{name}.git")), .setRepository("library", in: $0, .remote(.noRemote))]
    }
    show("app")
    try await window.waitFor("remote-question")
    XCTAssertEqual(text("remote-current"), "git@host:me/app.git")
    XCTAssertEqual(text("remote-configured"), "git@host-mine:me/app.git")
    XCTAssertTrue(window.outline.contains("What \(workspace) repositories use"))
    XCTAssertTrue(window.outline.contains("Its remote isn’t the one in config.yml"))
    try await window.press("remote-keep")
    try await waitUntil { self.window.element("remote-question") == nil }
    XCTAssertEqual(listed.first { $0.name == "app" }?.remote, .address("git@host:me/app.git"))
    XCTAssertEqual(try git("config", "remote.origin.url"), "git@host:me/app.git")
    try await waitUntil { !self.window.outline.contains("Its remote isn’t the one in config.yml") }
  }

  func testGivesTheRepositoryTheRemoteOfTheConfigurationAndBack() async throws {
    try git("remote", "add", "origin", "git@host:me/app.git")
    try await configure { [.setRepository("app", in: $0, .remote(.address("git@host-mine:me/app.git")))] }
    show("app")
    try await window.press("remote-switch")
    try await waitUntil { self.window.element("remote-question") == nil }
    XCTAssertEqual(try git("config", "remote.origin.url"), "git@host-mine:me/app.git")
    await tabs.editor.undo(in: app, of: model.workspaces)?.value
    XCTAssertEqual(try git("config", "remote.origin.url"), "git@host:me/app.git")
    try await window.waitFor("remote-question")
    XCTAssertTrue(window.outline.contains("What config.yml says"))
  }

  func testShowsNoPasswordAndStillUsesIt() async throws {
    let address = "https://me:token@host/app.git"
    try await configure {
      [
        .addRepositories(["missing"], to: $0), .setRepository("app", in: $0, .remote(.address(address))),
        .setRepository("missing", in: $0, .remote(.address(address))),
      ]
    }
    show("app")
    try await window.waitFor("remote-question")
    XCTAssertEqual(text("remote-configured"), "https://host/app.git")
    XCTAssertFalse(window.outline.contains("token"), window.outline)
    try await window.press("remote-switch")
    try await waitUntil { self.window.element("remote-question") == nil }
    XCTAssertEqual(try git("config", "remote.origin.url"), address)
    show("missing")
    try await window.waitFor("https://host/app.git")
    XCTAssertFalse(window.outline.contains("token"), window.outline)
  }

  func testDecidesLater() async throws {
    try await configure { [.setWorkspace($0, .remote("git@host:me/{name}.git"))] }
    show("app")
    try await window.waitFor("remote-question")
    XCTAssertEqual(text("remote-current"), "No remote")
    try await window.press("remote-later")
    try await waitUntil { self.window.element("remote-question") == nil }
    XCTAssertTrue(window.outline.contains("Its remote isn’t the one in config.yml"), "It is still to be decided")
    model.postponedRemotes = []
    try await window.press("remote-keep")
    try await waitUntil { self.window.element("remote-question") == nil }
    XCTAssertEqual(listed.first { $0.name == "app" }?.remote, .noRemote)
  }

  func testDoesNotTakeARemoteAway() async throws {
    try git("remote", "add", "origin", "git@host:me/app.git")
    try await configure { [.setRepository("app", in: $0, .remote(.noRemote))] }
    show("app")
    try await window.waitFor("remote-question")
    XCTAssertEqual(text("remote-configured"), "No remote")
    XCTAssertNil(window.element("remote-switch"))
  }

  func testAsksWithTheMainCheckoutOnly() async throws {
    try await configure { [.setWorkspace($0, .remote("git@host:me/{name}.git"))] }
    open()
    browser.show(work, of: entry("app"))
    try await window.waitFor("repository-section")
    XCTAssertNil(window.element("remote-question"))
  }

  // MARK: Not on this Mac

  /// Lists a repository that can be cloned from the one that is here.
  private func listMissing(_ name: String = "copy") async throws {
    let source = app
    try await configure { [.addRepositories([name], to: $0), .setRepository(name, in: $0, .remote(.address(source)))] }
  }

  func testClonesARepositoryThatIsMissing() async throws {
    try await listMissing()
    show("copy")
    try await window.waitFor("missing-repository")
    XCTAssertEqual(text("missing-repository"), "copy isn’t on this Mac")
    XCTAssertTrue(window.outline.contains(app), "Where it comes from")
    try await window.press("clone")
    try await waitUntil { self.found("copy")?.main != nil }
    XCTAssertEqual(try git("rev-parse", "HEAD", at: entry("copy").path), try git("rev-parse", "HEAD"))
    try await window.waitFor("repository-section")
    XCTAssertNil(window.element("clone-copy"))
  }

  func testClonesFromTheList() async throws {
    try await listMissing()
    show("app")
    try await window.press("clone-copy")
    try await waitUntil { self.found("copy")?.main != nil }
    XCTAssertEqual(browser.shownSubject(in: model.repositories)?.repository, entry("copy").id)
  }

  func testSaysWhyACloneFailedAndLeavesItToTryAgain() async throws {
    let nowhere = app + "-nowhere"
    try await configure { [.addRepositories(["copy"], to: $0), .setRepository("copy", in: $0, .remote(.address(nowhere)))] }
    show("copy")
    try await window.press("clone")
    try await window.waitFor("dismiss-failure")
    XCTAssertTrue(tabs.editor[entry("copy").path].failure?.contains("does not exist") ?? false)
    try await window.waitFor("clone")
  }

  func testStopsACloneWithoutCallingItAFailure() async throws {
    try await listMissing()
    var writer = RepositoryWriter(runtime: fixtureRuntime)
    writer.capture = { _ in
      while true {
        try Task.checkCancellation()
        usleep(1_000)
      }
    }
    let editor = CheckoutEditor(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: writer)
    let path = entry("copy").path
    let clone = editor.clone(app, to: path, of: model.workspaces)
    XCTAssertTrue(editor[path].isWorking)
    XCTAssertNil(editor.clone(app, to: path, of: model.workspaces), "One at a time")
    editor.cancelClone(to: path)
    await clone?.value
    XCTAssertFalse(editor[path].isWorking)
    XCTAssertNil(editor[path].failure)
    XCTAssertNil(editor[path].announcement)
  }

  func testSaysWhenNobodyWroteDownWhereItIs() async throws {
    try await configure { [.addRepositories(["copy"], to: $0)] }
    show("copy")
    try await window.waitFor("missing-repository")
    XCTAssertNil(window.element("clone"))
    XCTAssertNil(window.element("clone-copy"))
    XCTAssertTrue(window.outline.contains("but config.yml doesn’t say where it can be cloned from."))
    try await window.press("remove-repository")
    try await waitUntil { !self.listed.contains { $0.name == "copy" } }
  }

  func testFindsARepositoryInAnotherFolder() async throws {
    try await listMissing()
    let copy = entry("copy")
    let root = URL(fileURLWithPath: app).deletingLastPathComponent()
    for (folder, reason) in [
      (root.deletingLastPathComponent(), "isn’t inside"), (root.appendingPathComponent("library/.git"), "isn’t a Git repository."),
      (root.appendingPathComponent("library"), "“library” is listed twice"),
    ] {
      await model.relocate(copy, to: folder)?.value
      XCTAssertTrue(model.refusedChange?.contains(reason) ?? false, "\(folder.path) \(model.refusedChange ?? "")")
      model.refusedChange = nil
    }
    let found = root.appendingPathComponent("old/copy")
    try runGit(["clone", "-q", app, found.path], at: root)
    await model.relocate(copy, to: found)?.value
    XCTAssertNil(model.refusedChange)
    XCTAssertEqual(listed.first { $0.name == "old/copy" }?.remote, .address(app), "With its settings")
    XCTAssertFalse(listed.contains { $0.name == "copy" })
  }
}

final class RemoteDifferenceTests: XCTestCase {
  private func difference(
    _ current: String?, _ decision: LogbookConfiguration.Remote?, names: [String]? = nil, condition: RepositoryStatus.Condition = .read
  ) -> RepositoryEntry.RemoteDifference? {
    RepositoryEntry(
      workspaceID: "1", path: "/a",
      status: RepositoryStatus(
        workspaceID: "1", path: "/a", condition: condition, remotes: names ?? (current == nil ? [] : ["origin"]), remoteAddress: current),
      remoteDecision: decision.map { .init(remote: $0, isForWorkspace: false) }
    ).remoteDifference
  }

  func testComparesOnlyWhatIsKnown() {
    XCTAssertNil(difference("h:a", nil), "Nothing is written down")
    XCTAssertNil(difference("h:a.git", .address("h:a")))
    XCTAssertNil(difference(nil, .noRemote))
    XCTAssertNil(difference(nil, .address("h:a"), names: ["origin"]), "It has one, and where it is isn’t known")
    XCTAssertNil(difference("h:a", .address("h:b"), condition: .unreadable))
    XCTAssertEqual(difference("h:a", .address("h:b"))?.current, "h:a")
    XCTAssertEqual(difference("h:a", .noRemote)?.current, "h:a")
    XCTAssertNotNil(difference(nil, .address("h:a")))
    XCTAssertNil(
      RepositoryEntry(workspaceID: "1", path: "/a", remoteDecision: .init(remote: .address("h:a"), isForWorkspace: true)).remoteDifference)
  }

  func testSaysSoOnTheMainCheckoutOnly() {
    let main = CheckoutEntry(status: CheckoutStatus(path: "/a", branch: "main", head: "1"))
    let worktree = CheckoutEntry(status: CheckoutStatus(path: "/b", branch: "b", head: "1"))
    let entry = { (decision: LogbookConfiguration.Remote) in
      RepositoryEntry(
        workspaceID: "1", path: "/a", status: RepositoryStatus(workspaceID: "1", path: "/a", remotes: []), checkouts: [main, worktree],
        remoteDecision: .init(remote: decision, isForWorkspace: false))
    }
    XCTAssertEqual(RepositoryBadge.badges(for: main, in: entry(.address("h:a"))), [.otherRemote])
    XCTAssertEqual(RepositoryBadge.badges(for: worktree, in: entry(.address("h:a"))), [])
    XCTAssertEqual(RepositoryBadge.badges(for: main, in: entry(.noRemote)), [.noRemote])
  }
}
