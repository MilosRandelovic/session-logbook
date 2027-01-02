import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

final class TagTextTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 2_000_000_000)
  private let commit = Commit(id: "c", parents: [], subject: "One", author: "A", authoredAt: .distantPast)

  private func tag(_ difference: Tag.Difference?) -> Tag { Tag(name: "v1", commit: "c", subject: "One", difference: difference) }

  func testSaysHowATagDiffers() {
    let marks = [.onlyHere, .moved(to: "d"), .deleted, nil].map { tag($0).mark(remote: "origin") }
    XCTAssertEqual(marks.map { $0?.text }, ["Only here", "Moved on origin", "Deleted on origin", nil])
    XCTAssertEqual(marks.map { $0?.isWarning }, [false, true, true, nil])
  }

  func testSaysWhenTheRemoteWasLastAsked() {
    let note = { (difference: Tag.Difference?, age: TimeInterval) in
      TagList(tags: [], remote: "origin", checkedAt: self.now.addingTimeInterval(-age)).note(on: self.tag(difference), at: self.now)
    }
    XCTAssertEqual(note(.onlyHere, 240), "Only on this Mac. origin didn’t have this tag when you fetched 4 min ago.")
    XCTAssertEqual(note(.onlyHere, 5), "Only on this Mac. origin didn’t have this tag when you fetched just now.")
    let day = now.addingTimeInterval(-864_000).formatted(date: .abbreviated, time: .omitted)
    XCTAssertEqual(note(.onlyHere, 864_000), "Only on this Mac. origin didn’t have this tag when you fetched on \(day).")
    XCTAssertEqual(note(.deleted, 240), "origin had this tag at an earlier fetch, and no longer does.")
    XCTAssertNil(note(.moved(to: "d"), 240))
    XCTAssertNil(note(nil, 240))
    XCTAssertNil(TagList(tags: []).note(on: tag(.deleted), at: now))
  }

  func testANewTagNeedsANameOfItsOwn() {
    let list = TagList(tags: [tag(nil)], remote: "origin")
    XCTAssertNil(NewTag(name: "  ").action(on: commit, besides: list))
    XCTAssertNil(NewTag(name: " v1 ").action(on: commit, besides: list))
    XCTAssertEqual(
      NewTag(name: " v2 ", message: "Two\n").action(on: commit, besides: list), .createTag("v2", message: "Two", on: "c", pushingTo: nil))
    XCTAssertEqual(
      NewTag(name: "v2", isPushed: true).action(on: commit, besides: list), .createTag("v2", message: "", on: "c", pushingTo: "origin"))
    XCTAssertEqual(
      NewTag(name: "v2", isPushed: true).action(on: commit, besides: nil), .createTag("v2", message: "", on: "c", pushingTo: nil))
  }
}

/// The tags of `app`, whose remote is a folder beside the workspace.
@MainActor final class TagWindowTests: RepositoryWindowTestCase {
  private var editor: CheckoutEditor { tabs.editor }
  private var server: URL { root.deletingLastPathComponent().appendingPathComponent("server.git") }

  override func setUp() async throws {
    try await super.setUp()
    let app = root.appendingPathComponent("app")
    try runGit(["init", "-q", "--bare", server.path], at: root)
    try runGit(["remote", "add", "origin", server.path], at: app)
    try runGit(["push", "-q", "--set-upstream", "origin", "main"], at: app)
  }

  @discardableResult private func git(_ arguments: String..., at path: String? = nil) throws -> String {
    String(decoding: try fixtureGit(arguments, at: URL(fileURLWithPath: path ?? app)), as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
  }

  /// The remote has `old` no longer, and `nightly` on another commit, while `own` and `own-too` never were there.
  private func makeDifferences() throws {
    for name in ["same", "old", "nightly"] { try git("tag", name) }
    try git("push", "-q", "origin", "same", "old", "nightly")
    try fetch()
    try git("commit", "-q", "--allow-empty", "-m", "Tonight")
    try git("push", "-q", "--force", "origin", "HEAD:refs/tags/nightly", ":refs/tags/old")
    try git("reset", "-q", "--hard", "HEAD~1")
    for name in ["own", "own-too"] { try git("tag", name) }
    try fetch()
  }

  private func fetch() throws { try RepositoryWriter(runtime: fixtureRuntime).fetch(at: app, in: model.workspaces) }

  private func show(showsTags: Bool = true) async throws {
    await model.rescan()
    open()
    tabs.open(try XCTUnwrap(model.repositories.first { $0.path == app }), at: app)
    if showsTags { try await window.press("section-tags") }
  }

  private func confirm() async throws {
    try await waitUntil { self.editor[self.app].confirmation != nil }
    let action = try XCTUnwrap(editor[app].confirmation?.action)
    editor[app].confirmation = nil
    await editor.perform(action, in: app, of: model.workspaces)?.value
  }
  private func sheet() async throws -> NSWindow {
    try await waitUntil { self.window.panel.attachedSheet != nil }
    return try XCTUnwrap(window.panel.attachedSheet)
  }
  private func press(_ name: String, in sheet: NSWindow) async throws {
    try await waitUntil { self.window.isEnabled(name, in: sheet) }
    _ = window.element(name, in: sheet)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
  }
  private func says(_ text: String, _ name: String) -> Bool { window.text(of: name).contains { $0.contains(text) } }

  func testTagsThatDifferComeFirstWithWhatIsDifferent() async throws {
    try makeDifferences()
    try await show(showsTags: false)
    try await waitUntil { self.says("5, 4 differ, collapsed", "section-tags") }
    try await window.press("section-tags")
    try await waitUntil { self.says("Only here", "tag-own") }
    XCTAssertTrue(says("Moved on origin", "tag-nightly"), window.outline)
    XCTAssertTrue(says("Deleted on origin", "tag-old"), window.outline)
    XCTAssertFalse(says("origin", "tag-same"), window.outline)
    let tags = tabs.repositories[0].outline(of: try XCTUnwrap(model.repositories.first)).sections.last?.rows.map(\.title)
    XCTAssertEqual(tags?.last, "same")
    XCTAssertEqual(tags?.count, 5)
    try await window.press("tag-same")
    try await waitUntil { self.window.isSelected("tag-same") }
    XCTAssertNil(window.element("push-tag"))
    XCTAssertNil(window.element("tag-note"))
  }

  func testATagIsPushedAfterAQuestion() async throws {
    try makeDifferences()
    try await show()
    try await window.press("tag-own")
    try await waitUntil { self.says("origin didn’t have this tag", "tag-note") }
    try await window.press("push-tag")
    try await waitUntil { self.editor[self.app].confirmation?.question.title == "Push own to origin?" }
    XCTAssertEqual(try git("tag", at: server.path), "nightly\nsame")
    try await confirm()
    try await window.waitFor("Pushed own to origin")
    XCTAssertEqual(try git("tag", at: server.path), "nightly\nown\nsame")
    try await waitUntil { self.window.element("tag-note") == nil && !self.says("Only here", "tag-own") }
    XCTAssertTrue(says("Only here", "tag-own-too"), window.outline)
  }

  func testATagIsDeletedHereFromItsMenuAndComesBack() async throws {
    try makeDifferences()
    try await show()
    try await window.waitFor("tag-own")
    try await window.choose("Delete Here", from: "tag-own")
    try await window.waitFor("Deleted own")
    try await waitUntil { self.window.element("tag-own") == nil }
    try await window.press("undo")
    try await window.waitFor("tag-own")
  }

  func testWhatWasDeletedThereCanBeDeletedHere() async throws {
    try makeDifferences()
    try await show()
    try await window.press("tag-old")
    try await waitUntil { self.says("no longer does", "tag-note") }
    try await window.waitFor("Push Again…")
    try await window.press("delete-tag")
    try await window.waitFor("Deleted old")
    XCTAssertEqual(try git("tag", "--list", "old"), "")
  }

  func testAMovedTagIsComparedAndTakenOver() async throws {
    try makeDifferences()
    let theirs = try git("rev-parse", "nightly", at: server.path)
    try await show()
    try await window.press("tag-nightly")
    try await waitUntil { self.window.outline.contains("Points to another commit than on origin") }
    try await waitUntil { self.window.outline.contains("Tonight") }
    XCTAssertTrue(window.outline.contains(theirs.prefix(7)), window.outline)
    XCTAssertNil(window.element("file-README.md"))
    try await window.press("replace-tag")
    try await window.waitFor("Changed nightly")
    XCTAssertEqual(try git("rev-parse", "nightly"), theirs)
    try await window.press("undo")
    try await waitUntil { (try? self.git("rev-parse", "nightly")) != theirs }
    XCTAssertNil(editor[app].failure)
  }

  func testATagThatOnlyHasAnotherMessageThereIsSaidToBeOnTheSameCommit() async throws {
    try git("tag", "-a", "-m", "First", "v1")
    try git("push", "-q", "origin", "v1")
    try git("tag", "-f", "-a", "-m", "Second", "v1")
    try fetch()
    try await show()
    try await window.press("tag-v1")
    try await waitUntil { self.window.outline.contains("On the same commit as on origin, but not the same tag") }
  }

  func testAPushSaysWhichTagItLeavesHere() async throws {
    try fetch()
    for name in ["One", "Two"] { try git("commit", "-q", "--allow-empty", "-m", name) }
    try git("tag", "v1")
    try await show(showsTags: false)
    try await window.press("tool-push")
    try await waitUntil { self.says("Pushed 2 commits. v1 is still only here.", "announcement") }
    try await window.press("push-tag-left")
    try await confirm()
    try await window.waitFor("Pushed v1 to origin")
    XCTAssertEqual(try git("rev-parse", "v1", at: server.path), try git("rev-parse", "HEAD"))

    try git("commit", "-q", "--allow-empty", "-m", "Three")
    for name in ["v2", "v3"] { try git("tag", name) }
    await model.rescan()
    try await waitUntil { self.says("1", "tool-push") }
    try await window.press("tool-push")
    try await waitUntil { self.says("Pushed 1 commit.", "announcement") }
    XCTAssertTrue(says("and 1 other tag are still only here", "announcement"), window.outline)
    XCTAssertNil(window.element("push-tag-left"))
  }

  func testACommitGetsATagFromTheHistory() async throws {
    try git("tag", "taken")
    let first = try git("rev-parse", "HEAD")
    try git("commit", "-q", "--allow-empty", "-m", "Later")
    try await show(showsTags: false)
    try await window.waitFor("history-\(first)")
    try await window.choose("New Tag…", from: "history-\(first)")
    let form = try await sheet()
    try await waitUntil { self.window.element("new-tag-push", in: form) != nil }
    XCTAssertFalse(window.isEnabled("create-tag", in: form), "It has no name")
    await window.settle()
    window.type("taken", into: form)
    try await waitUntil { self.window.element("new-tag-taken", in: form) != nil }
    XCTAssertFalse(window.isEnabled("create-tag", in: form))
    window.type("-not", into: form)
    try await press("create-tag", in: form)
    try await window.waitFor("Created taken-not")
    XCTAssertEqual(try git("rev-parse", "taken-not"), first)
    XCTAssertEqual(try git("tag", at: server.path), "")
    try await window.press("undo")
    try await waitUntil { (try? self.git("tag")) == "taken" }
  }

  func testATagIsMadeAndPushedAtOnce() async throws {
    open()
    let head = try git("rev-parse", "HEAD")
    let isDone = { self.editor[self.app].announcement?.text == "Pushed v1 to origin" || self.editor[self.app].failure != nil }
    await editor.perform(.createTag("v1", message: "One", on: head, pushingTo: "origin"), in: app, of: model.workspaces)?.value
    try await waitUntil { isDone() }
    XCTAssertNil(editor[app].failure)
    XCTAssertEqual(editor[app].steps, [], "Others can have it by now")
    XCTAssertEqual(try git("rev-parse", "v1", at: server.path), try git("rev-parse", "v1"))

    try git("remote", "set-url", "origin", server.path + "-gone")
    await editor.perform(.createTag("v2", message: "", on: head, pushingTo: "origin"), in: app, of: model.workspaces)?.value
    try await waitUntil { self.editor[self.app].failure != nil }
    XCTAssertEqual(editor[app].steps.map(\.action.name), ["Create Tag"], "It is still only here")
  }
}
