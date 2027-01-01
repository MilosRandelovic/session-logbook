import Foundation
import SQLite3
import XCTest

@testable import LogbookCore

final class CodeReviewTests: XCTestCase {
  private var fixture: MailboxFixture!
  private var store: LogbookStore { fixture.store }
  /// The claim of a session with an inbox.
  private var work: WorkItem { fixture.recipient }
  private var subject: ReviewSubject { .init(repositoryPath: work.repositoryPath, branch: work.branch) }

  override func setUpWithError() throws { fixture = try MailboxFixture() }

  @discardableResult private func comment(_ text: String, _ path: String = "a.swift", line: Int = 1, of subject: ReviewSubject? = nil)
    throws -> ReviewComment
  { try store.addComment(text, at: .init(path: path, line: line, code: "let a = \(line)"), of: subject ?? self.subject) }

  func testCommentsStayWithTheUserUntilTheyAreSent() throws {
    let second = try comment("  Second\n", line: 20)
    try comment("First", line: 3)
    XCTAssertEqual(try store.reviews().comments.map(\.text), ["Second", "First"])
    XCTAssertEqual(try store.review(ofWork: work.id).comments, [])
    try store.changeComment(second.id, to: "Changed")
    fixture.clock.set(fixture.clock().addingTimeInterval(60))

    let message = try XCTUnwrap(store.sendReview(of: subject, toWork: work.id))
    XCTAssertEqual(message.recipient.key, fixture.recipientAddress.key)
    XCTAssertEqual(message.sender.key, SessionAddress.desktopUser.key)
    XCTAssertTrue(message.text.hasPrefix("I reviewed recipient in "), message.text)
    XCTAssertTrue(message.text.contains("There are 2 comments."))
    let places = try ["a.swift, line 3:\n> let a = 3\nFirst", "a.swift, line 20:\n> let a = 20\nChanged"].map {
      try XCTUnwrap(message.text.range(of: $0), $0).lowerBound
    }
    XCTAssertEqual(places, places.sorted(), "In the order of the lines")
    XCTAssertTrue(message.text.contains("commentId: \(second.id)"))
    XCTAssertTrue(message.text.contains("workId \(work.id)"))

    let sent = try store.review(ofWork: work.id).comments
    XCTAssertEqual(sent.map(\.text), ["First", "Changed"])
    XCTAssertEqual(sent.map(\.sentAt), [fixture.clock(), fixture.clock()])
    assertMailboxError(try store.changeComment(second.id, to: "Late"), "This comment was sent already.")
    try store.deleteComment(second.id)
    XCTAssertEqual(try store.review(ofWork: work.id).comments.map(\.text), ["First"])
    assertMailboxError(try store.changeComment(second.id, to: "Gone"), "This comment no longer exists.", notFound: true)
  }

  func testASecondReviewHasOnlyWhatIsNew() throws {
    try comment("First")
    _ = try store.sendReview(of: subject, toWork: work.id)
    let first = try store.reviews().comments[0]
    fixture.clock.set(fixture.clock().addingTimeInterval(60))
    try comment("Second")
    let message = try XCTUnwrap(store.sendReview(of: subject, toWork: work.id))
    XCTAssertTrue(message.text.contains("There is 1 comment."), message.text)
    XCTAssertTrue(message.text.contains("Second"))
    XCTAssertEqual(try store.reviews().comments[0], first)
  }

  func testOnlyTheCommentsOfTheBranchAreSent() throws {
    try comment("Here")
    try comment("Elsewhere", of: .init(repositoryPath: subject.repositoryPath, branch: "other"))
    try comment("Another repository", of: .init(repositoryPath: "/other", branch: subject.branch))
    _ = try store.sendReview(of: subject, toWork: work.id)
    XCTAssertEqual(try store.reviews().comments.map { $0.sentAt != nil }, [true, false, false])
    XCTAssertEqual(try store.review(ofWork: work.id).comments.map(\.text), ["Here"])
    XCTAssertEqual(try store.review(ofWork: fixture.sender.id).comments, [])
  }

  func testASessionWithoutAnInboxReadsItsReviewItself() throws {
    XCTAssertEqual(try store.reachableWork(), [fixture.sender.id, work.id])
    try store.setMessagingEnabled(false)
    XCTAssertEqual(try store.reachableWork(), [])
    try comment("Here")
    XCTAssertNil(try store.sendReview(of: subject, toWork: work.id))
    XCTAssertEqual(try store.review(ofWork: work.id).comments.map(\.text), ["Here"])
    try store.setMessagingEnabled(true)
    try comment("Again")
    XCTAssertNil(try store.sendReview(of: subject, toWork: work.id), "Nobody has opened an inbox since")
    XCTAssertEqual(try store.mailboxSnapshot().messages.count, 0)
  }

  func testNothingIsSentWhenTheInboxIsFull() throws {
    for index in 0..<LogbookStore.maximumRecipientMessages { _ = try fixture.send(requestID: "\(index)") }
    try comment("Here")
    try store.requestReview(ofWork: work.id)
    assertMailboxError(
      try store.sendReview(of: subject, toWork: work.id), "Inbox capacity reached; resolve or clear conversations before sending more")
    XCTAssertNil(try store.reviews().comments[0].sentAt)
    XCTAssertTrue(try store.reviews().requests[0].isOpen)
  }

  func testLongReviewsAreCutInTheInboxOnly() throws {
    for line in 1...9 { try comment(String(repeating: "é", count: 1_500), line: line) }
    let message = try XCTUnwrap(store.sendReview(of: subject, toWork: work.id))
    XCTAssertLessThanOrEqual(message.text.utf8.count, LogbookStore.maximumMessageBytes)
    XCTAssertTrue(message.text.contains("line 5:"))
    XCTAssertTrue(message.text.contains("The other 4 did not fit here."), String(message.text.suffix(400)))
    XCTAssertTrue(message.text.hasSuffix("with workId \(work.id)."))
    XCTAssertEqual(try store.review(ofWork: work.id).comments.count, 9)
  }

  func testAMessageNeverGetsTooLongForTheInbox() throws {
    let ids = try (1...6).map { try comment("Here", line: $0).id }
    // In small steps, so that one of them ends just below the limit.
    for length in stride(from: 2_900, through: 3_300, by: 20) {
      for id in ids { try store.changeComment(id, to: String(repeating: "a", count: length)) }
      let text = ReviewMessage.text(try store.reviews().comments, of: subject, for: work.id)
      XCTAssertLessThanOrEqual(text.utf8.count, LogbookStore.maximumMessageBytes, "\(length)")
    }
  }

  func testTheSessionThatGotAReviewFindsItWhereverTheBranchIs() throws {
    let elsewhere = ReviewSubject(repositoryPath: "/moved", branch: "renamed")
    try comment("Here", of: elsewhere)
    _ = try store.sendReview(of: elsewhere, toWork: work.id)
    XCTAssertEqual(try store.review(ofWork: work.id).comments.map(\.text), ["Here"])
  }

  func testAnAgentAsksForAReviewAndIsToldWhenItIsDone() throws {
    try store.requestReview(ofWork: work.id, note: " Look at the parser ")
    XCTAssertEqual(try store.reviews().requests.map(\.note), ["Look at the parser"])
    fixture.clock.set(fixture.clock().addingTimeInterval(60))
    let message = try XCTUnwrap(store.sendReview(of: subject, toWork: work.id))
    XCTAssertTrue(message.text.hasSuffix("have no comments."))
    XCTAssertEqual(try store.review(ofWork: work.id).request?.reviewedAt, fixture.clock())
    try store.requestReview(ofWork: work.id, note: " ")
    let request = try XCTUnwrap(store.review(ofWork: work.id).request)
    XCTAssertTrue(request.isOpen, "It asks again")
    XCTAssertNil(request.note)
    XCTAssertEqual(try store.reviews().requests.count, 1)
    _ = try store.update(id: work.id, status: .completed)
    assertMailboxError(try store.requestReview(ofWork: work.id), "An open work claim is required", notFound: true)
    assertMailboxError(try store.sendReview(of: subject, toWork: work.id), "The session no longer works on this.", notFound: true)
  }

  func testAnswersSayWhatCameOfAComment() throws {
    let question = try comment("Why?")
    _ = try store.sendReview(of: subject, toWork: work.id)
    let draft = try comment("Not sent")
    let answer = { (id: String, workID: String, text: String?, commit: String?, isSolved: Bool) in
      try self.store.answerComment(id, forWork: workID, text: text, commit: commit, isSolved: isSolved)
    }
    XCTAssertFalse(try answer(question.id, work.id, "Because", nil, false).isSolved)
    let solved = try answer(question.id, work.id, nil, "4c1d2e3", true)
    XCTAssertEqual(solved.answer, .init(harness: "codex", text: nil, commit: "4c1d2e3", isSolved: true, answeredAt: fixture.clock()))
    XCTAssertEqual(try store.reviews().comments.map(\.isSolved), [true, false])
    assertRefuses("An answer needs text", try answer(question.id, work.id, "", nil, false))
    for name in ["4c1d2e", "topic/1", String(repeating: "a", count: 65)] {
      assertRefuses("commit must be the hash of a commit", try answer(question.id, work.id, nil, name, true))
    }
    assertMailboxError(try answer(draft.id, work.id, nil, nil, true), "This work has no such comment", notFound: true)
    assertMailboxError(try answer(question.id, fixture.sender.id, nil, nil, true), "This work has no such comment", notFound: true)
    // Another session takes the branch over.
    let next = try registerWork(in: store, sessionID: "next", harness: "grok", branch: work.branch)
    XCTAssertEqual(next.repositoryPath, work.repositoryPath)
    XCTAssertEqual(try answer(question.id, next.id, "Mine now", nil, false).answer?.harness, "grok")
  }

  func testKnowsWhichFilesWereViewedUntilTheyChange() throws {
    try store.setViewed("a.swift", contents: "1..2", of: subject)
    try store.setViewed("b.swift", contents: "1..2", of: subject)
    try store.setViewed("a.swift", contents: "1..3", of: subject)
    XCTAssertEqual(
      try store.reviews().viewed,
      [.init(subject: subject, path: "a.swift", contents: "1..3"), .init(subject: subject, path: "b.swift", contents: "1..2")])
    try store.setViewed("a.swift", contents: nil, of: .init(repositoryPath: subject.repositoryPath, branch: "other"))
    try store.setViewed("b.swift", contents: nil, of: subject)
    XCTAssertEqual(try store.reviews().viewed.map(\.path), ["a.swift"])
  }

  func testReadingWritesNothing() throws {
    try comment("Here")
    let run = CheckRun(checkout: "/a", head: "1", startedAt: fixture.clock(), commands: ["make"])
    try store.save(run)
    var hooks = LogbookStoreTestHooks()
    hooks.connectionPrepared = { XCTAssertEqual(sqlite3_exec($0, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK) }
    let reading = LogbookStore(
      runtime: fixtureRuntime.replacingNow(fixture.clock.callAsFunction), databaseURL: store.databaseURL, testHooks: hooks)
    XCTAssertEqual(try reading.reviews().comments.map(\.text), ["Here"])
    XCTAssertEqual(try reading.review(ofWork: work.id).comments, [])
    XCTAssertEqual(try reading.checkRun(in: "/a"), run)
    assertRefuses("attempt to write a readonly database", try reading.save(run))
  }

  func testWhatNobodyTouchesIsRemovedAfterAWhile() throws {
    try comment("Old")
    let kept = try comment("Kept")
    try store.setViewed("a.swift", contents: "1..2", of: subject)
    try store.requestReview(ofWork: work.id)
    try store.save(CheckRun(checkout: "/a", head: "1", startedAt: fixture.clock(), commands: ["make"]))
    fixture.clock.set(fixture.clock().addingTimeInterval(LogbookStore.reviewRetention - 1))
    XCTAssertEqual(try store.reviews().comments.count, 2)
    try store.changeComment(kept.id, to: "Changed")
    fixture.clock.set(fixture.clock().addingTimeInterval(1))
    let reviews = try store.reviews()
    XCTAssertEqual(reviews.comments.map(\.text), ["Changed"])
    XCTAssertEqual(reviews.requests, [])
    XCTAssertEqual(reviews.viewed, [])
    XCTAssertNil(try store.checkRun(in: "/a"))
  }

  func testFindsTheChecksOfACheckoutByAnyPathThatLeadsToIt() throws {
    let root = try makeTemporaryDirectory(prefix: "CheckRuns")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let (folder, link) = (root.appendingPathComponent("folder"), root.appendingPathComponent("link"))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    try store.addWorkspace(path: root.path)
    for (written, read) in [(folder.path, link.path), (link.path, folder.path)] {
      let run = CheckRun(checkout: written, head: written, startedAt: fixture.clock(), commands: ["make"])
      try store.save(run)
      XCTAssertEqual(try store.checkRun(in: read), run)
    }
  }

  func testRefusesCommentsThatSayNothingOrTooMuch() throws {
    for text in ["", " \n", "a\0", String(repeating: "a", count: LogbookStore.maximumCommentBytes + 1)] {
      assertRefuses("A comment needs some text", try comment(text))
    }
    try comment("Here")
    try store.withDatabase { database in
      try store.executeRaw(
        database,
        sql: """
          WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(LogbookStore.maximumComments - 1))
          INSERT INTO review_comments SELECT 'copy' || i, repository, branch, work_id, touched_at, payload FROM review_comments, n
          """)
    }
    assertMailboxError(try comment("One more"), "This branch has too many comments. Delete some that are solved.")
    XCTAssertNoThrow(try comment("Here", of: .init(repositoryPath: subject.repositoryPath, branch: "other")))
  }

  func testTellsBranchesApartByTheirBytes() {
    let (composed, decomposed) = (
      ReviewSubject(repositoryPath: "/a", branch: "\u{E9}"), ReviewSubject(repositoryPath: "/a", branch: "e\u{301}")
    )
    XCTAssertNotEqual(composed, decomposed)
    XCTAssertEqual(Set([composed, decomposed, composed]).count, 2)
  }

  func testQuotesLongLinesInPart() {
    let comment = ReviewComment(
      id: "1", subject: subject, position: .init(path: "a", isRemoved: true, line: 2, code: String(repeating: "x", count: 300)),
      text: "Why?", createdAt: fixture.clock())
    XCTAssertEqual(ReviewMessage.quoted(comment), "a, removed line 2:\n> \(String(repeating: "x", count: 200))…\nWhy?")
  }

  func testKeepsTheLastChecksOfACheckout() throws {
    var run = CheckRun(checkout: "/a/b", head: "1", changeCount: 2, startedAt: fixture.clock(), commands: ["make lint", "make test"])
    try store.save(run)
    run.results[0].outcome = .ended(0)
    run.results[1].outcome = .failed("Too slow")
    try store.save(run)
    XCTAssertEqual(try store.checkRun(in: "/a/b"), run)
    XCTAssertEqual(run.failures.map(\.command), ["make test"])
    XCTAssertNil(try store.checkRun(in: "/a"))
  }
}
