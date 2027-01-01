import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

/// Reviewing what an agent did on a branch.
final class ReviewWindowTests: RepositoryWindowTestCase {
  private let base = "one\ntwo\nthree\nfour\n"
  private var subject: ReviewSubject { ReviewSubject(repositoryPath: canonicalWorkspacePath(app), branch: "work") }
  private var claim: WorkItem!
  private var reviews: ReviewModel { model.reviews }

  override func setUp() async throws {
    try await super.setUp()
    try commit(base, to: "a.txt", "Base", at: app)
    try runGit(["merge", "-q", "--ff-only", "main"], at: URL(fileURLWithPath: work))
    try commit("one\n2\nthree\nfour\n", to: "a.txt", "Change", at: work)
    claim = try XCTUnwrap(store.snapshot().items.first)
    await model.rescan()
  }

  private func commit(_ text: String, to name: String, _ message: String, at place: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: place).appendingPathComponent(name))
    try runGit(["add", "--", name], at: URL(fileURLWithPath: place))
    try runGit(["commit", "-q", "-m", message], at: URL(fileURLWithPath: place))
  }

  private func openInbox() throws {
    try store.setMessagingEnabled(true)
    _ = try store.openInbox(
      workID: claim.id, expectedAddress: SessionAddress(harness: claim.harness, sessionID: claim.sessionID), delivery: .pull)
  }

  private func show(_ section: RepositoryBrowser.Section, of place: String? = nil) {
    open()
    browser.section = section
    browser.show(place ?? work, of: entry("app"))
  }

  private func write(_ text: String, on line: String) async throws {
    try await window.press(line)
    try await window.waitFor("comment-text")
    let editor = try XCTUnwrap(reviews.openEditors.first)
    reviews.edit(editor, text: text)
    try await waitUntil { self.window.isEnabled("save-comment") }
    try await window.press("save-comment")
    try await waitUntil { self.reviews.openEditors.isEmpty }
  }

  private func text(_ name: String) -> String? { window.text(of: name).first }

  // MARK: Comments

  func testCommentsOnALineAndSendsThemToTheSession() async throws {
    try openInbox()
    show(.comparison)
    try await window.waitFor("line-0-2")
    XCTAssertNil(window.element("review-summary"), "There is nothing to say yet")
    try await write("Why a number?", on: "line-0-2")
    try await window.waitFor("review-summary")
    let comment = try XCTUnwrap(reviews.snapshot.comments.first)
    XCTAssertEqual(comment.place, .init(path: "a.txt", line: 2, code: "2"))
    XCTAssertEqual(comment.subject, subject)
    XCTAssertEqual(text("review-summary"), "1 comment not sent yet.")
    XCTAssertNil(window.element("review-note"), "Its inbox is open")

    try await window.press("edit-\(comment.id)")
    try await window.waitFor("comment-text")
    XCTAssertEqual(reviews.texts[.existing(comment.id)], "Why a number?")
    reviews.edit(.existing(comment.id), text: "Why not a word?")
    try await window.press("save-comment")
    try await waitUntil { self.reviews.snapshot.comments.first?.text == "Why not a word?" }

    try await window.press("send-review")
    try await waitUntil { self.window.element("review-summary") == nil }
    XCTAssertEqual(try store.review(ofWork: claim.id).comments.map(\.text), ["Why not a word?"])
    XCTAssertEqual(try store.mailboxSnapshot().messages.map(\.recipient.sessionID), [claim.sessionID])
    XCTAssertNil(window.element("edit-\(comment.id)"), "It was sent")
    try await window.press("delete-\(comment.id)")
    try await waitUntil { self.reviews.snapshot.comments.isEmpty }
  }

  func testAnEditorClosesAgainOnlyWhileNothingIsWritten() async throws {
    show(.comparison)
    try await window.press("line-0-1")
    try await window.waitFor("comment-text")
    XCTAssertFalse(window.isEnabled("save-comment"))
    let editor = try XCTUnwrap(reviews.openEditors.first)
    XCTAssertEqual(editor, .new(subject, .init(path: "a.txt", isRemoved: true, line: 2, code: "two")))
    try await window.press("line-0-1")
    try await waitUntil { self.reviews.openEditors.isEmpty }
    try await window.press("line-0-1")
    reviews.edit(editor, text: "Hm")
    try await window.press("line-0-1")
    XCTAssertEqual(reviews.texts[editor], "Hm")
    try await window.press("cancel-comment")
    try await waitUntil { self.reviews.openEditors.isEmpty }
    XCTAssertEqual(try store.reviews().comments, [])
  }

  func testSaysWhoAskedForAReviewAndFinishesIt() async throws {
    try store.requestReview(ofWork: claim.id, note: "The second line")
    await model.refresh()
    show(.comparison)
    try await window.waitFor("review-summary")
    XCTAssertEqual(text("review-summary"), "Codex asked for a review just now. ")
    XCTAssertEqual(text("review-note"), "The second line")
    XCTAssertTrue(window.outline.contains("Codex, asked for a review"))
    try await window.press("send-review")
    try await waitUntil { self.window.element("review-summary") == nil }
    XCTAssertNotNil(try store.review(ofWork: claim.id).request?.reviewedAt)
    XCTAssertFalse(window.outline.contains("asked for a review"))
  }

  func testFinishesAReviewOfTheDefaultBranch() async throws {
    let main = try registerWork(in: store, sessionID: "main", repositoryPath: canonicalWorkspacePath(app), branch: "main")
    try store.requestReview(ofWork: main.id, note: nil)
    await model.refresh()
    open()
    tabs.open(entry("app"), showing: .checkout(app))
    tabs.repositories.first?.browser.section = .comparison
    try await window.press("send-review")
    try await waitUntil { self.window.element("review-summary") == nil }
    XCTAssertNotNil(try store.review(ofWork: main.id).request?.reviewedAt)
  }

  func testSaysWhenTheSessionGetsNoMessage() async throws {
    try store.addComment("Here", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    await model.refresh()
    show(.comparison)
    try await window.waitFor("review-note")
    XCTAssertEqual(text("review-note"), "Its inbox isn’t open, so Codex finds your comments when it reads the review.")
    try await window.press("send-review")
    try await waitUntil { self.reviews.snapshot.comments.first?.sentAt != nil }
  }

  func testCopiesTheCommentsWhenNobodyWorksOnTheBranch() async throws {
    _ = try store.update(id: claim.id, status: .completed)
    try store.addComment("Here", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    await model.refresh()
    show(.comparison)
    try await window.waitFor("copy-review")
    XCTAssertNil(window.element("send-review"))
    XCTAssertEqual(text("review-note"), "No session works on this branch. You can copy the comments and give them to one.")
  }

  func testShowsWhatCameOfEachComment() async throws {
    let solved = try store.addComment("First", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    let gone = try store.addComment("Second", at: .init(path: "a.txt", line: 9, code: "nine"), of: subject)
    let other = try store.addComment("Third", at: .init(path: "gone.txt", line: 1, code: "x"), of: subject)
    _ = try store.sendReview(of: subject, toWork: claim.id)
    try store.answerComment(solved.id, forWork: claim.id, text: "Done", commit: "4c1d2e3aaaa", isSolved: true)
    try store.answerComment(gone.id, forWork: claim.id, text: "No", isSolved: false)
    await model.refresh()
    show(.comparison)
    try await window.waitFor("card-\(solved.id)")
    try await window.waitFor("card-\(gone.id)")
    for text in ["Solved in 4c1d2e3", "Done", "Line 9 has changed since. It was:", "nine", "No"] {
      XCTAssertTrue(window.outline.contains(text), text)
    }
    let list = window.outline.split(separator: "\n").filter { $0.hasPrefix("comment-") }.map(String.init)
    XCTAssertEqual(list.count, 3)
    for (row, text) in zip(list, ["Answered by Codex, line 9", "Sent, its file is no longer changed", "Solved by Codex in 4c1d2e3"]) {
      XCTAssertTrue(row.contains(text), row)
    }
    try await window.press("comment-\(other.id)")
    XCTAssertEqual(reviews.pickedComment, other.id)
    try await window.press("comment-\(gone.id)")
    try await waitUntil { self.browser.compared.file?.path == "a.txt" }
  }

  func testScrollsToACommentInAnotherFile() async throws {
    try commit((1...400).map { "line \($0)\n" }.joined(), to: "long.txt", "Long", at: work)
    let comment = try store.addComment("Far down", at: .init(path: "long.txt", line: 390, code: "line 390"), of: subject)
    await model.rescan()
    await model.refresh()
    show(.comparison)
    try await window.waitFor("line-0-1")
    XCTAssertEqual(browser.compared.file?.path, "a.txt")
    try await window.press("comment-\(comment.id)")
    try await window.waitFor("card-\(comment.id)")
    try await window.press("file-a.txt")
    try await waitUntil { self.browser.compared.file?.path == "a.txt" }
    XCTAssertNil(reviews.pickedComment)
  }

  func testAViewedFileIsNewAgainOnceItChanges() async throws {
    show(.comparison)
    try await window.waitFor("0 of 1 viewed")
    try await window.press("toggle-file-a.txt")
    try await window.waitFor("1 of 1 viewed")
    try await waitUntil { (try? self.store.reviews().viewed.map(\.path)) == ["a.txt"] }
    try commit("one\n2\nthree\n4\n", to: "a.txt", "Again", at: work)
    model.rescanAfterChange()
    try await window.waitFor("0 of 1 viewed")
    try await window.press("toggle-file-a.txt")
    try await window.waitFor("1 of 1 viewed")
    try await window.press("toggle-file-a.txt")
    try await window.waitFor("0 of 1 viewed")
  }

  func testSaysWhenSomethingCouldNotBeKept() async throws {
    let comment = try store.addComment("Here", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    try await reviews.refresh()
    try store.deleteComment(comment.id)
    reviews.edit(.existing(comment.id), text: "Changed")
    await reviews.save(.existing(comment.id))?.value
    XCTAssertEqual(reviews.failure, "This comment no longer exists.")
    XCTAssertEqual(reviews.texts[.existing(comment.id)], "Changed", "It can be copied")
    show(.comparison)
    try await window.press("dismiss-failure")
    try await waitUntil { self.reviews.failure == nil }
  }

  func testPicksTheSessionThatAskedOrElseTheOneThatWorks() throws {
    let blocked = try registerWork(in: store, sessionID: "blocked", harness: "grok", branch: "work")
    _ = try store.update(id: blocked.id, status: .blocked)
    let claims = try [XCTUnwrap(store.snapshot().items.first { $0.id == blocked.id }), XCTUnwrap(claim)]
    let date = fixtureRuntime.now()
    XCTAssertEqual(reviews.recipient(among: claims, at: date)?.id, claim.id)
    XCTAssertEqual(reviews.recipient(among: [claims[0]], at: date)?.id, blocked.id)
    XCTAssertNil(reviews.recipient(among: [], at: date))
    XCTAssertEqual(
      reviews.recipient(among: claims, at: date.addingTimeInterval(WorkItem.staleInterval + 1))?.id, blocked.id, "Both are stale")
  }

  func testTellsTheSessionThatAskedAlsoWhenAnotherOneWorks() async throws {
    let asking = try registerWork(in: store, sessionID: "asking", harness: "grok", branch: "work")
    _ = try store.update(id: asking.id, status: .blocked)
    try store.requestReview(ofWork: asking.id)
    try await reviews.refresh()
    XCTAssertEqual(reviews.recipient(among: [claim, asking], at: fixtureRuntime.now())?.id, asking.id)
    XCTAssertEqual(reviews.openRequest(of: [claim, asking])?.workID, asking.id)
    XCTAssertNil(reviews.openRequest(of: [claim]))
    XCTAssertEqual(reviews.askingHarness(among: [claim, asking]), "grok")
    XCTAssertNil(reviews.askingHarness(among: [claim]))
    for last in [claim!, asking] {
      try store.requestReview(ofWork: last.id)
      try await reviews.refresh()
      XCTAssertEqual(reviews.openRequest(of: [claim, asking])?.workID, last.id, "The newest one")
    }
  }

  func testTellsACodexSessionThatSomethingArrived() async throws {
    try openInbox()
    try store.addComment("Here", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    let notified = MailboxResponses()
    let reviews = ReviewModel(store: store) { notified.queued($0.recipient.sessionID, notice: $0.text) }
    let sending = reviews.send(subject, to: claim)
    XCTAssertNil(reviews.send(subject, to: claim), "The session would hear of no comments next")
    await sending?.value
    XCTAssertNil(reviews.failure)
    XCTAssertEqual(notified.queued.count, 1)
    XCTAssertFalse(reviews.isSending)
  }

}

final class ReviewTextTests: XCTestCase {
  private func hunk(_ lines: [(FileDifference.Line.Kind, String, Int?, Int?)]) -> FileDifference.Hunk {
    FileDifference.Hunk(heading: "", lines: lines.map { .init(kind: $0.0, text: $0.1, oldNumber: $0.2, newNumber: $0.3) })
  }

  func testFindsALineAgainThatMoved() {
    let placement = CommentPlacement([
      hunk([(.context, "a", 1, 1), (.removed, "b", 2, nil), (.added, "b", nil, 2), (.added, "}", nil, 3)]),
      hunk([(.context, "}", 20, 21), (.context, "b", 21, 22)]),
    ])
    let line = { (isRemoved: Bool, number: Int, code: String) in
      placement.line(of: .init(path: "x", isRemoved: isRemoved, line: number, code: code))
    }
    XCTAssertEqual(line(false, 2, "b"), .init(hunk: 0, index: 2))
    XCTAssertEqual(line(true, 2, "b"), .init(hunk: 0, index: 1))
    XCTAssertEqual(line(false, 14, "}"), .init(hunk: 1, index: 0), "The nearest")
    XCTAssertEqual(line(false, 8, "}"), .init(hunk: 0, index: 3))
    XCTAssertNil(line(false, 2, "c"))
    XCTAssertNil(line(true, 1, "a"), "An unchanged line counts as one that is there")
  }
}
