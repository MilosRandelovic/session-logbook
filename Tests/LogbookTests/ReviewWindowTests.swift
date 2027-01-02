import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

/// Reviewing what an agent did on a branch, and running the checks there.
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

  private func openInbox(_ delivery: MailboxDelivery = .pull) throws {
    try store.setMessagingEnabled(true)
    _ = try store.openInbox(
      workID: claim.id, expectedAddress: SessionAddress(harness: claim.harness, sessionID: claim.sessionID), delivery: delivery)
  }

  private func show(_ section: RepositoryBrowser.Section, of place: String? = nil) {
    open()
    browser.section = section
    browser.show(place ?? work, of: entry("app"))
  }

  private func setChecks(_ commands: [String]) async throws {
    try store.fixtureConfiguration.update(for: store) { _ in [.setRepository("app", in: "personal", .checks(commands))] }
    // Only one runs at a time.
    try await waitUntil { !self.model.isRefreshing }
    await model.refresh()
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
    XCTAssertEqual(comment.position, .init(path: "a.txt", line: 2, code: "2"))
    XCTAssertEqual(comment.subject, subject)
    XCTAssertEqual(text("review-summary"), "1 comment not sent yet.")
    XCTAssertNil(window.element("review-note"), "Its inbox is open")
    XCTAssertNil(window.element("review-run-checks"), "There are none")
    try await window.press("line-0-3")
    reviews.edit(try XCTUnwrap(reviews.openEditors.first), text: "And")
    try await waitUntil { self.text("review-summary") == "1 comment not sent yet. 1 still being written." }
    try await window.press("cancel-comment")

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
    try await waitUntil { self.window.panel.attachedSheet != nil }
    XCTAssertEqual(reviews.snapshot.comments.count, 1, "Nothing would bring it back")
    reviews.delete(try XCTUnwrap(reviews.deletion))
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

  func testALineIsCommentedOnWithTheKeyboard() async throws {
    show(.comparison)
    try await window.press("line-0-1")
    try await window.waitFor("comment-text")
    try await window.press("line-0-1")
    try await waitUntil { self.reviews.openEditors.isEmpty }
    window.press(.downArrow)
    await window.settle()
    window.type(" ")
    try await window.waitFor("comment-text")
    let editor = try XCTUnwrap(reviews.openEditors.first)
    XCTAssertEqual(editor, .new(subject, .init(path: "a.txt", line: 2, code: "2")))
    await window.settle()
    window.type("a b")
    try await waitUntil { self.reviews.texts[editor] == "a b" }
    try await waitUntil { self.window.isEnabled("save-comment") }
    try await window.press("save-comment")
    try await waitUntil { self.reviews.openEditors.isEmpty && self.reviews.snapshot.comments.map(\.text) == ["a b"] }
    await window.settle()
    window.press(.downArrow)
    await window.settle()
    window.type(" ")
    try await waitUntil { self.reviews.openEditors == [.new(self.subject, .init(path: "a.txt", line: 3, code: "three"))] }
  }

  func testACommentIsAddedOnceHoweverOftenTheButtonIsPressed() async throws {
    let editor = ReviewModel.Editor.new(subject, .init(path: "a.txt", line: 2, code: "2"))
    reviews.edit(editor, text: "Why?")
    let saving = reviews.save(editor)
    XCTAssertNil(reviews.save(editor))
    reviews.edit(editor, text: "Why? It would be lost")
    XCTAssertEqual(reviews.texts[editor], "Why?")
    await saving?.value
    XCTAssertEqual(try store.reviews().comments.map(\.text), ["Why?"])
    XCTAssertTrue(reviews.openEditors.isEmpty)
    reviews.edit(editor, text: "And")
    XCTAssertEqual(reviews.texts[editor], "And", "It can be used again")
    reviews.edit(editor, text: " ")
    let existing = ReviewModel.Editor.existing(try XCTUnwrap(reviews.snapshot.comments.first).id)
    for (text, count) in [("Why?", 0), ("Why not?", 1)] {
      reviews.edit(existing, text: text)
      XCTAssertEqual(reviews.unfinishedCount(on: subject), count, text)
    }
  }

  func testARequestIsSeenWhereverTheSessionWorks() async throws {
    try runGit(["worktree", "remove", "--force", work], at: URL(fileURLWithPath: app))
    let elsewhere = try registerWork(in: store, sessionID: "other", repositoryPath: path("unlisted"), branch: "main")
    let ended = try registerWork(in: store, sessionID: "ended", repositoryPath: path("unlisted"), branch: "ended")
    try store.requestReview(ofWork: ended.id)
    _ = try store.update(id: ended.id, status: .completed)
    try store.requestReview(ofWork: claim.id, note: "The second line")
    try store.requestReview(ofWork: elsewhere.id)
    await model.rescan()
    await model.refresh()
    open()
    tabs.selection = .activity
    try await window.waitFor("asked-\(claim.id)")
    try await window.waitFor("asked-\(elsewhere.id)")
    XCTAssertTrue(window.text(of: "asked-\(claim.id)").contains("Asked for a review: The second line"), window.outline)
    let repository = try XCTUnwrap(model.repositories.first { $0.path == app })
    tabs.open(repository)
    try await window.press("branch-local:work")
    try await waitUntil { self.window.text(of: "branch-local:work").contains { $0.contains("asked for a review") } }
    tabs.repositories[0].browser.section = .comparison
    try await window.press("send-review")
    try await waitUntil { Set(self.reviews.openRequests.keys) == [elsewhere.id, ended.id] }
  }

  func testAnEndedClaimAsksForNothing() async throws {
    try store.requestReview(ofWork: claim.id)
    _ = try store.update(id: claim.id, status: .completed)
    await model.refresh()
    open()
    tabs.selection = .activity
    model.selectedScope = .archived
    try await window.waitFor(claim.summary)
    XCTAssertNil(window.element("asked-\(claim.id)"))
  }

  func testARequestIsSeenInAnotherWorktreeOfItsBranch() async throws {
    let again = path("again")
    try runGit(["worktree", "remove", "--force", work], at: URL(fileURLWithPath: app))
    try runGit(["worktree", "add", "-q", again, "work"], at: URL(fileURLWithPath: app))
    try store.requestReview(ofWork: claim.id)
    await model.rescan()
    await model.refresh()
    open()
    let row = "worktree-" + canonicalWorkspacePath(again)
    let isAsking = { self.window.text(of: row).contains { $0.contains("asked for a review") } }
    try await waitUntil { isAsking() }
    tabs.open(entry("app"))
    try await window.waitFor("checkout-main")
    try await waitUntil { isAsking() }
  }

  func testARequestIsSeenWhereItsBranchIsCheckedOutLater() async throws {
    try runGit(["worktree", "remove", "--force", work], at: URL(fileURLWithPath: app))
    try runGit(["checkout", "-q", "work"], at: URL(fileURLWithPath: app))
    try store.requestReview(ofWork: claim.id)
    await model.rescan()
    await model.refresh()
    open()
    try await waitUntil { self.window.text(of: self.row("app")).contains { $0.contains("review requested") } }
    tabs.open(entry("app"))
    try await waitUntil { self.window.text(of: "checkout-main").contains { $0.contains("review requested") } }
    tabs.repositories[0].browser.section = .comparison
    try await window.press("send-review")
    try await waitUntil { self.reviews.openRequests.isEmpty }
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
    try store.answerComment(gone.id, forWork: claim.id, text: "It stays as it is", isSolved: false)
    await model.refresh()
    show(.comparison)
    try await window.waitFor("card-\(solved.id)")
    try await window.waitFor("card-\(gone.id)")
    for text in ["Solved in 4c1d2e3", "Done", "Line 9 has changed since. It was:", "nine", "It stays as it is"] {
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

  func testOnlyAnEditorThatWasJustOpenedTakesTheKeyboard() {
    let positions = [1, 2].map { ReviewComment.Position(path: "a.txt", line: $0, code: "") }
    let editors = positions.map { ReviewModel.Editor.new(subject, $0) }
    for (position, editor) in zip(positions, editors) {
      reviews.toggleEditor(at: position, of: subject)
      XCTAssertTrue(reviews.takesKeyboard(editor))
    }
    for editor in editors {
      reviews.edit(editor, text: "More")
      XCTAssertFalse(reviews.takesKeyboard(editor), "It only came back into view")
    }
  }

  func testTheLastTickCountsHoweverFastTheyFollowEachOther() async throws {
    for last in [true, false] {
      for isViewed in [true, false, true, false, last] { reviews.setViewed(isViewed, "a.txt", contents: "1..2", of: subject) }
      reviews.setViewed(true, "b.txt", contents: "1..2", of: subject)
      await reviews.savingTicks?.value
      XCTAssertEqual(try store.reviews().viewed.map(\.path).sorted(), last ? ["a.txt", "b.txt"] : ["b.txt"])
      XCTAssertEqual(reviews.isViewed("a.txt", contents: "1..2", of: subject), last)
      XCTAssertNil(reviews.failure)
    }
  }

  func testTellsACodexSessionThatSomethingArrived() async throws {
    claim = try registerWork(in: store, sessionID: UUID().uuidString, repositoryPath: app, branch: "work", worktreePath: work)
    try openInbox(.codexQueue)
    try store.addComment("Here", at: .init(path: "a.txt", line: 2, code: "2"), of: subject)
    let notified = MailboxResponses()
    model = makeModel {
      notified.queued($0, notice: $1)
      return true
    }
    let sending = reviews.send(subject, to: claim)
    XCTAssertNil(reviews.send(subject, to: claim), "The session would hear of no comments next")
    await sending?.value
    XCTAssertNil(reviews.failure)
    XCTAssertEqual(notified.queued.count { $0.hasPrefix(claim.sessionID + ":") }, 1)
    XCTAssertFalse(reviews.isSending)

    var run = CheckRun(checkout: work, head: "0123456789", startedAt: fixtureRuntime.now(), commands: ["make"])
    run.results[0].outcome = .ended(2)
    let output = model.checks.send(run.results[0], of: run, to: claim)
    XCTAssertNil(model.checks.send(run.results[0], of: run, to: claim), "The session would get it twice")
    await output?.value
    XCTAssertNil(model.checks.failure)
    XCTAssertFalse(model.checks.isSending)
    XCTAssertEqual(notified.queued.count { $0.hasPrefix(claim.sessionID + ":") }, 2)
    XCTAssertEqual(try store.mailboxSnapshot().messages.map(\.deliveryState), [.queueAccepted, .queueAccepted])
  }

  // MARK: Checks

  private func printed(_ index: Int) -> String? { model.checks.runs[work]?.results[index].output }

  func testAsksBeforeItRunsChecksForTheFirstTimeAndWhenTheyChange() async throws {
    let (ran, start) = (root.appendingPathComponent("ran"), root.appendingPathComponent("start"))
    try await setChecks([
      "until [ -e '\(start.path)' ]; do sleep 0.05; done; echo one | tee -a '\(ran.path)'", "echo 'a: error: two'; exit 3",
    ])
    show(.comparison)
    try store.requestReview(ofWork: claim.id)
    try await window.press("review-run-checks")
    try await waitUntil { self.model.checks.confirmation != nil }
    XCTAssertEqual(browser.section, .checks)
    XCTAssertNil(model.checks.runs[work])
    let confirmation = try XCTUnwrap(model.checks.confirmation)
    XCTAssertEqual(confirmation.commands.count, 2)
    try await waitUntil { self.window.panel.attachedSheet != nil }
    try await window.press("confirm-checks", in: window.panel.attachedSheet)
    try await waitUntil { self.model.checks.confirmation == nil && self.model.checks.running.contains(self.work) }
    XCTAssertNil(model.checks.approve(confirmation, workspaces: model.workspaces, preferences: preferences), "They are running")
    try Data().write(to: start)
    try await window.waitFor("first-error")
    let run = try XCTUnwrap(model.checks.runs[work])
    XCTAssertEqual(run.results.map(\.outcome), [.ended(0), .ended(3)])
    XCTAssertEqual(run.results.map(\.output), ["one\n", "a: error: two\n"])
    XCTAssertEqual(try store.checkRun(in: work), run)
    XCTAssertEqual(text("checks-summary"), "1 of 2 checks failed, just now on 1 uncommitted change")
    XCTAssertTrue(window.isSelected("check-1"), "The one that failed")
    XCTAssertNil(window.element("send-output"), "Nobody gets messages")
    try await window.press("check-0")
    try await waitUntil { self.text("check-result")?.hasPrefix("Passed after") == true }

    try await window.press("run-checks")
    try await waitUntil { (try? String(contentsOf: ran, encoding: .utf8)) == "one\none\n" && self.model.checks.running.isEmpty }
    XCTAssertNil(model.checks.confirmation, "These were agreed to")
    try await setChecks(["echo three"])
    try await window.waitFor("config.yml lists other checks since they last ran here.")
    try await window.press("run-checks")
    try await waitUntil { self.model.checks.confirmation?.commands == ["echo three"] }
  }

  func testTheSessionsBarRunsTheChecksWhereverItIsShown() async throws {
    try await setChecks(["echo one"])
    show(.changes)
    try await window.press("run-checks-here")
    try await waitUntil { self.model.checks.confirmation?.checkout.id == self.work }
    model.checks.confirmation = nil
    try runGit(["clean", "-q", "-f"], at: URL(fileURLWithPath: work))
    await model.rescan()
    browser.section = .changes
    try await window.waitFor("Nothing to Commit")
    XCTAssertNotNil(window.element("message-worker"), "It is above the files, not one of them")
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: work + "/new.txt"))
    await model.rescan()
    show(.history, of: app)
    try await window.press("history-uncommitted:\(work)")
    try await window.press("run-checks-here")
    try await waitUntil { self.model.checks.confirmation?.checkout.id == self.work }
    XCTAssertEqual(browser.section, .checks)
    XCTAssertEqual(browser.subject?.place, work, "Their output is there")
    model.checks.confirmation = nil
  }

  func testTheResultIsAboutTheCommitThatIsCheckedOutWhenTheyStart() async throws {
    try await setChecks(["true"])
    let checkout = try XCTUnwrap(model.repositories.first { $0.path == app }?.checkouts.first { $0.id == work })
    try commit("newer\n", to: "a.txt", "Newer", at: work)
    for (name, text) in [("new.txt", ""), ("a.txt", "staged\n")] { try Data(text.utf8).write(to: URL(fileURLWithPath: work + "/" + name)) }
    try runGit(["add", "a.txt"], at: URL(fileURLWithPath: work))
    try Data("later\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
    preferences.set([entry("app").id: ["true"]], forKey: CheckModel.approvalKey)
    await model.checks.request(["true"], in: checkout, of: entry("app"), workspaces: model.workspaces, preferences: preferences)?.value
    let head = GitOutput.line(from: try fixtureGit(["rev-parse", "HEAD"], at: URL(fileURLWithPath: work)))
    XCTAssertEqual(try store.checkRun(in: work)?.head, head)
    XCTAssertEqual(try store.checkRun(in: work)?.changeCount, 3, "A file is one, however much of it is staged")
    await model.checks.request(["true"], in: checkout, of: entry("app"), workspaces: [], preferences: preferences)?.value
    XCTAssertEqual(model.checks.runs[work]?.failures.count, 1, "Nobody can say what they would be about")
  }

  func testAnOlderResultDoesNotReplaceOneThatIsNew() async throws {
    try await setChecks(["true"])
    preferences.set([entry("app").id: ["true"]], forKey: CheckModel.approvalKey)
    let checkout = try XCTUnwrap(model.repositories.first { $0.path == app }?.checkouts.first { $0.id == work })
    try store.save(CheckRun(checkout: work, head: "0123456789", startedAt: fixtureRuntime.now(), commands: ["old"]))
    // The answer comes once the checks that were started after the question are over.
    let (asked, areOver) = (expectation(description: "It was asked"), DispatchSemaphore(value: 0))
    defer { areOver.signal() }
    let stored = model.checks.stored
    model.checks.stored = { checkout in
      let run = try stored(checkout)
      asked.fulfill()
      areOver.wait()
      return run
    }
    let loading = Task { await model.checks.load(work) }
    await fulfillment(of: [asked], timeout: 60)
    await model.checks.request(["true"], in: checkout, of: entry("app"), workspaces: model.workspaces, preferences: preferences)?.value
    areOver.signal()
    await loading.value
    XCTAssertEqual(model.checks.runs[work]?.results.map(\.command), ["true"])
    XCTAssertEqual(try store.checkRun(in: work)?.results.map(\.outcome), [.ended(0)])
  }

  func testStopsTheChecks() async throws {
    try await setChecks(["echo started; sleep 30", "echo never"])
    preferences.set([entry("app").id: ["echo started; sleep 30", "echo never"]], forKey: CheckModel.approvalKey)
    show(.checks)
    try await window.press("run-checks")
    try await waitUntil { self.printed(0) == "started\n" }
    XCTAssertEqual(text("checks-summary"), "Running check 1 of 2")
    await model.checks.load(work)
    XCTAssertEqual(model.checks.runs[work]?.results.map(\.outcome), [nil, nil], "They still run")
    XCTAssertEqual(try store.checkRun(in: work)?.results.map(\.outcome), [nil, nil], "An agent can see that they run")
    try await window.press("stop-checks")
    try await waitUntil { self.model.checks.running.isEmpty }
    XCTAssertEqual(try store.checkRun(in: work)?.results.map(\.outcome), [.stopped, .stopped])
    XCTAssertEqual(printed(1), "")
    XCTAssertNil(model.checks.runs[work]?.results[1].startedAt, "It never ran")
    try await waitUntil { self.text("checks-summary")?.hasPrefix("The checks were stopped, ") == true }
  }

  func testShowsTheLastResultAfterARestart() async throws {
    try await setChecks(["make"])
    var run = CheckRun(checkout: work, head: "0123456789", changeCount: 0, startedAt: fixtureRuntime.now(), commands: ["make"])
    try store.save(run)
    await model.checks.load(work)
    XCTAssertEqual(model.checks.runs[work]?.results.map(\.outcome), [.stopped], "Nothing runs any more")
    XCTAssertEqual(try store.checkRun(in: work), model.checks.runs[work], "An agent would wait for them")
    run.results[0].outcome = .ended(0)
    try store.save(run)
    show(.checks)
    try await waitUntil { self.text("checks-summary") == "The check passed, just now on an older commit, 0123456" }
  }

  func testSendsTheOutputOfACheckToTheSession() async throws {
    try openInbox()
    try await setChecks(["echo broken; exit 1"])
    preferences.set([entry("app").id: ["echo broken; exit 1"]], forKey: CheckModel.approvalKey)
    show(.checks)
    try await window.press("run-checks")
    try await window.press("send-output")
    try await waitUntil { (try? self.store.mailboxSnapshot().messages.isEmpty) == false }
    let text = try XCTUnwrap(store.mailboxSnapshot().messages.first?.text)
    XCTAssertTrue(text.hasPrefix("I ran `echo broken; exit 1` in \(work), on "), text)
    XCTAssertTrue(text.contains("with 1 uncommitted change. Ended with code 1 after"), text)
    XCTAssertTrue(text.hasSuffix("This is its output:\n\nbroken"), text)
  }

  func testSaysWhenASessionHasNoInboxAnyMore() async throws {
    var result = CheckRun.Result(command: "make")
    result.outcome = .ended(1)
    let run = CheckRun(checkout: work, head: "0123456789", startedAt: fixtureRuntime.now(), commands: ["make"])
    try openInbox()
    _ = try store.update(id: claim.id, status: .completed)
    await model.checks.send(result, of: run, to: claim)?.value
    XCTAssertEqual(model.checks.failure, "Codex has closed its inbox.")
  }

  func testOffersChecksOnlyWhereTheyCanRun() async throws {
    show(.checks)
    try await window.waitFor("repository-section")
    XCTAssertNil(window.element("run-checks"), "There are none")
    try await setChecks(["make"])
    try await window.waitFor("run-checks")
    XCTAssertEqual(text("checks-summary"), "The checks haven’t run here yet.")
    let repository = try XCTUnwrap(model.repositories.first { $0.path == app })
    let branch = RepositoryPlace.branch(Branch(name: "x", isRemote: false, head: "1", lastCommitSubject: ""))
    XCTAssertFalse(repository.sections(of: branch, inOwnTab: true, hasChecks: true).contains(.checks))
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

  func testFindsTheLinesThatSayWhatIsWrong() {
    var result = CheckRun.Result(command: "make")
    let lines: [Substring] = [
      "a.swift:3: error: no", "0 errors", "ERROR: x", "error[E0308]: mismatched", "fatal: not a repository",
      "thread 'main' panicked at src", "  ✗ adds", "FAIL src/a.test.ts", "--- FAIL: TestA", "not ok 3", "failure is fine", "no failures",
    ]
    result.outcome = .ended(1)
    XCTAssertEqual(result.errorLines(in: lines), [0, 2, 3, 4, 5, 6, 7, 8, 9])
    result.outcome = .ended(0)
    XCTAssertEqual(result.errorLines(in: lines), [])
  }

  func testSaysHowChecksWent() {
    var run = CheckRun(checkout: "/a", head: "1", startedAt: .distantPast, commands: ["a", "b"])
    run.results[0].startedAt = .distantPast
    XCTAssertEqual(run.summary, "Running check 1 of 2")
    XCTAssertEqual(run.results.map(\.summary), ["Running", "Waiting"])
    (run.results[0].outcome, run.results[0].seconds) = (.ended(0), 3.6)
    run.results[1].outcome = .ended(0)
    XCTAssertEqual(run.summary, "All 2 checks passed")
    XCTAssertEqual(run.results.map(\.summary), ["Passed after 4 s", "Passed"])
    (run.results[1].outcome, run.results[1].seconds) = (.ended(2), 72)
    XCTAssertEqual(run.summary, "1 of 2 checks failed")
    XCTAssertEqual(run.results[1].summary, "Ended with code 2 after 1 min 12 s")
    run.results[1].outcome = .failed("It took too long.")
    XCTAssertEqual(run.results[1].summary, "It took too long.")
    run.results[1].outcome = .stopped
    XCTAssertEqual(run.summary, "The checks were stopped")
    run.results[0].outcome = .failed("No shell")
    XCTAssertEqual(run.summary, "1 of 2 checks failed before they were stopped")
    XCTAssertEqual(run.failures.count, 1, "Stopping says nothing about the code")
    run.results[0].outcome = nil
    run.results[0].startedAt = nil
    XCTAssertEqual(run.summary, "The checks have not finished")
    var single = CheckRun(checkout: "/a", head: "1", startedAt: .distantPast, commands: ["a"])
    single.results[0].outcome = .ended(1)
    XCTAssertEqual(single.summary, "The check failed")
  }

  func testSendsTheEndOfALongOutput() {
    var result = CheckRun.Result(command: "make")
    (result.outcome, result.output) = (.ended(1), String(repeating: "x", count: 20_000) + "\nthe end\n")
    let run = CheckRun(checkout: "/a", head: "0123456789", changeCount: 0, startedAt: .distantPast, commands: ["make"])
    let text = CheckModel.message(about: result, of: run)
    XCTAssertTrue(text.hasPrefix("I ran `make` in /a, on 0123456. Ended with code 1. This is the end of its output:\n\nxxx"), text)
    XCTAssertTrue(text.hasSuffix("the end"))
    XCTAssertLessThan(text.utf8.count, LogbookStore.maximumMessageBytes)
  }
}
