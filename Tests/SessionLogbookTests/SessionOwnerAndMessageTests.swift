import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

final class SessionOwnerAndMessageTests: XCTestCase {
  func testMailboxConversationsKeepIndependentExchangesAndOrderRepliesAtTheSameInstant() throws {
    let fixture = try MailboxFixture()
    let original = try fixture.send(requestID: "original")
    let separate = try fixture.send(requestID: "separate")
    let reply = try fixture.store.sendMessage(
      from: fixture.recipientAddress, toWorkID: fixture.sender.id, text: "Ready for review", requestID: "reply", replyTo: original.id)
    XCTAssertEqual(original.createdAt, reply.createdAt)
    let conversations = MessageConversation.grouped(newestFirst: try fixture.store.mailboxSnapshot().messages.reversed())
    XCTAssertEqual(conversations.map(\.id), [original.conversationID, separate.conversationID])
    XCTAssertEqual(conversations.map { $0.transcript.map(\.id) }, [[original.id, reply.id], [separate.id]])
    XCTAssertEqual(conversations.first?.first.id, original.id)
    XCTAssertEqual(conversations.first?.latest.id, reply.id)
  }

  func testTitlesFollowSessionIdentityAcrossClaimsAndHandoff() throws {
    let f = try MailboxFixture()
    let other = try registerWork(in: f.store, sessionID: f.recipient.sessionID, branch: "other")
    let lookalike = try registerWork(in: f.store, sessionID: f.recipient.sessionID, harness: "grok", branch: "separate")
    _ = try f.store.update(id: f.recipient.id, sessionTitle: " Export progress ")
    XCTAssertEqual(try f.store.item(id: other.id).sessionTitle, "Export progress")
    XCTAssertEqual(try f.store.mailboxContacts().first { $0.workID == f.recipient.id }?.sessionTitle, "Export progress")
    XCTAssertNil(try f.store.item(id: lookalike.id).sessionTitle)
    assertMailboxError(try f.store.update(id: other.id, sessionTitle: "two\nlines"), "sessionTitle must be one line of 1–512 UTF-8 bytes")
    XCTAssertEqual(try f.store.item(id: other.id).sessionTitle, "Export progress")
    XCTAssertEqual(try registerWork(in: f.store, sessionID: f.recipient.sessionID, branch: "other").sessionTitle, "Export progress")
    XCTAssertNil(try f.store.handoff(id: other.id, toSessionID: lookalike.sessionID, harness: lookalike.harness).sessionTitle)
  }

  func testExistingCodexClaimGetsLatestIndexedTitleAndExplicitTitleWins() throws {
    let f = try MailboxFixture()
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, codexTitleDirectory: f.directory)
    let index = f.directory.appendingPathComponent("session_index.jsonl")
    let rows = ["Before", "After"].map { "{\"id\":\"\(f.recipient.sessionID)\",\"thread_name\":\"\($0)\"}" }
    try Data(rows.joined(separator: "\n").utf8).write(to: index)
    XCTAssertEqual(try store.snapshot().items.first { $0.id == f.recipient.id }?.sessionTitle, "After")
    XCTAssertEqual(try store.mailboxSnapshot().contacts.first { $0.workID == f.recipient.id }?.sessionTitle, "After")
    let discovered = try store.register(
      WorkRegistration(sessionID: f.recipient.sessionID, harness: "codex", repositoryPath: "/work", branch: "automatic", summary: "Feature")
    )
    XCTAssertEqual(discovered.sessionTitle, "After", "A client without a visible title first lets the server discover it")
    let named = try store.register(
      WorkRegistration(
        sessionID: f.recipient.sessionID, harness: "codex", sessionTitle: "Chosen", repositoryPath: "/work", branch: "topic",
        summary: "Feature"))
    XCTAssertEqual(named.sessionTitle, "Chosen")
    XCTAssertEqual(try store.snapshot().items.first { $0.id == f.recipient.id }?.sessionTitle, "Chosen")
    try FileManager.default.removeItem(at: index)
    let target = f.directory.appendingPathComponent("valid-index.jsonl")
    try Data(rows.joined(separator: "\n").utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: index, withDestinationURL: target)
    XCTAssertTrue(SessionTitles.codex(in: f.directory, matching: [f.recipient.sessionID]).isEmpty)
  }

  func testTitleValidationBoundariesRollbackRegistrationAndUpdate() throws {
    let f = try MailboxFixture()
    let valid = String(repeating: "é", count: 256)
    XCTAssertEqual(try f.store.update(id: f.recipient.id, sessionTitle: valid).sessionTitle, valid)
    let boundary = try f.store.register(
      WorkRegistration(
        sessionID: f.recipient.sessionID, harness: "codex", sessionTitle: valid, repositoryPath: "/work", branch: "boundary",
        summary: "Boundary"))
    XCTAssertEqual(boundary.sessionTitle, valid)
    for title in [
      "   ", "Export\0progress", "Export\u{2028}progress", "Export\u{2029}progress", "two\nlines", String(repeating: "é", count: 256) + "a",
    ] {
      let before = try mailboxFixtureBytes(f.store.snapshot().items)
      assertMailboxError(
        try f.store.update(id: f.recipient.id, summary: "Changed", sessionTitle: title),
        "sessionTitle must be one line of 1–512 UTF-8 bytes")
      XCTAssertEqual(try mailboxFixtureBytes(f.store.snapshot().items), before)
      assertMailboxError(
        try f.store.register(
          WorkRegistration(
            sessionID: f.recipient.sessionID, harness: "codex", sessionTitle: title, repositoryPath: "/work", branch: "invalid",
            summary: "Changed")), "sessionTitle must be one line of 1–512 UTF-8 bytes")
      XCTAssertEqual(try mailboxFixtureBytes(f.store.snapshot().items), before)
    }
  }

  func testCodexTitleTailBoundsAlignmentsAndDirectoryReplacement() throws {
    let f = try MailboxFixture()
    let index = f.directory.appendingPathComponent("session_index.jsonl")
    let id = f.recipient.sessionID
    let row = "{\"id\":\"\(id)\",\"thread_name\":\"Tail\"}\n"
    let oldID = "00000000-0000-0000-0000-000000000009"
    let old = "{\"id\":\"\(oldID)\",\"thread_name\":\"Outside\"}\n"
    // The retained record starts exactly at the tail boundary, then inside a partial leading record.
    for extra in [0, 7] {
      let tail = row + String(repeating: " ", count: 1_048_576 - row.utf8.count - extra)
      try Data((old + String(repeating: "x", count: 40) + "\n" + tail).utf8).write(to: index)
      let titles = SessionTitles.codex(in: f.directory, matching: [id, oldID])
      XCTAssertEqual(titles[id], "Tail")
      XCTAssertNil(titles[oldID])
    }
    let moved = f.directory.appendingPathExtension("moved")
    defer { try? FileManager.default.removeItem(at: moved) }
    let titles = SessionTitles.codex(
      in: f.directory, matching: [id],
      beforePublication: {
        try FileManager.default.moveItem(at: f.directory, to: moved)
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false)
      })
    XCTAssertTrue(titles.isEmpty)
  }

  func testCodexAutomaticTitlesRejectInvalidMetadata() throws {
    let f = try MailboxFixture()
    let id = f.recipient.sessionID
    let index = f.directory.appendingPathComponent("session_index.jsonl")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, codexTitleDirectory: f.directory)
    let titles: [Any] = ["two\nlines", "embedded\u{0001}control", String(repeating: "é", count: 257), 42, "Valid"]
    for title in titles {
      try JSONSerialization.data(withJSONObject: ["id": id, "thread_name": title]).write(to: index)
      XCTAssertEqual(SessionTitles.codex(in: f.directory, matching: [id])[id], title as? String == "Valid" ? "Valid" : nil)
      let item = try XCTUnwrap(store.snapshot().items.first { $0.id == f.recipient.id })
      XCTAssertEqual(item.sessionTitle, title as? String == "Valid" ? "Valid" : nil)
      XCTAssertEqual(item.heartbeatAt, f.recipient.heartbeatAt)

    }
  }

  func testFallbackTitleSurvivesActivityAdoptionAndPreservesDestination() throws {
    for destination: String? in [nil, "Existing destination"] {
      let f = try MailboxFixture()
      let repo = f.directory.appendingPathComponent("repo")
      try initializeRepository(at: repo, branch: "topic")
      _ = try f.store.addWorkspace(path: f.directory.path)
      if let destination {
        _ = try f.store.register(
          WorkRegistration(
            sessionID: "actual", harness: "codex", sessionTitle: destination, repositoryPath: repo.path, branch: "closed", summary: "Old"))
        let item = try XCTUnwrap(try f.store.snapshot().items.first { $0.sessionID == "actual" })
        _ = try f.store.update(id: item.id, status: .completed)
      }
      let fallback = try f.store.register(
        WorkRegistration(
          sessionID: "generated", harness: "codex", sessionTitle: "Fallback", repositoryPath: repo.path, branch: "topic", summary: "Work"))
      let adopted = try f.store.observeActivity(
        sessionID: "actual", harness: "codex", workingDirectory: repo.path, fallbackSessionID: "generated")
      XCTAssertEqual(adopted.first?.id, fallback.id)
      XCTAssertEqual(adopted.first?.sessionTitle, destination ?? "Fallback")
      XCTAssertEqual(
        try registerWork(in: f.store, sessionID: "actual", repositoryPath: repo.path, branch: "another").sessionTitle,
        destination ?? "Fallback")
    }
  }

  @MainActor func testDesktopSendQueuesCodexWakeWithCommittedMessage() async throws {
    let f = try MailboxFixture()
    try f.store.setAutomaticWake(true, for: .codex)
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    let queue = MailboxResponses()
    let model = MessagesModel(
      runtime: fixtureRuntime, store: f.store,
      queueCodex: { sessionID, notice in
        queue.queued(sessionID, notice: notice)
        return true
      })
    await model.perform(.refresh)
    let contact = try XCTUnwrap(model.contacts.first { $0.workID == f.recipient.id })
    let sent = await model.perform(.send(contact, "Progress?", "desktop-wake"))
    let id = try XCTUnwrap(sent)
    let message = try XCTUnwrap(f.store.mailboxSnapshot().messages.first { $0.id == id })
    XCTAssertEqual(message.deliveryState, .queueAccepted)
    XCTAssertEqual(queue.queued, [f.recipient.sessionID + ":" + message.wakeNotice])
    XCTAssertEqual(model.messages.map(\.id), [message.id])
    let repeated = await model.perform(.send(contact, "Progress?", "desktop-wake"))
    XCTAssertEqual(repeated, id)
    XCTAssertEqual(queue.queued, [f.recipient.sessionID + ":" + message.wakeNotice])
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.map(\.id), [id])
  }

  @MainActor func testCancelledDesktopSendKeepsCommittedMessageWithoutPublishingNavigation() async throws {
    let fixture = try MailboxFixture()
    try fixture.store.setAutomaticWake(true, for: .codex)
    _ = try fixture.store.openInbox(workID: fixture.recipient.id, expectedAddress: fixture.recipientAddress, delivery: .codexQueue)
    let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
    defer { gate.resume.signal() }
    let model = MessagesModel(
      runtime: fixtureRuntime, store: fixture.store,
      queueCodex: { _, _ in
        gate.pauseIfArmed()
        return true
      })
    await model.perform(.refresh)
    let contact = try XCTUnwrap(model.contacts.first { $0.workID == fixture.recipient.id })
    model.sentConversationID = "previous-conversation"
    gate.arm()
    let operation = Task { await model.perform(.send(contact, "Committed before cancellation", "cancelled-desktop")) }
    try await waitUntil { gate.didEnter }
    let committed = try XCTUnwrap(fixture.store.mailboxSnapshot().messages.first)
    XCTAssertEqual(committed.text, "Committed before cancellation")
    operation.cancel()
    try await waitUntil { gate.wasCancelled }
    gate.resume.signal()
    let sentID = await operation.value
    XCTAssertEqual(sentID, committed.id)
    XCTAssertEqual(model.sentConversationID, "previous-conversation")
    XCTAssertNil(model.error)
    XCTAssertFalse(model.isLoading)
    XCTAssertEqual(try fixture.store.mailboxSnapshot().messages.map(\.id), [committed.id])
  }

  @MainActor func testUserComposesToPullSessionAndOnlyRecipientCanReply() async throws {
    let f = try MailboxFixture()
    let model = MessagesModel(runtime: fixtureRuntime, store: f.store)
    await model.perform(.refresh)
    let contact = try XCTUnwrap(model.contacts.first { $0.workID == f.recipient.id })
    let id = await model.perform(.send(contact, "How is the export going?", "manual-1"))
    let original = try XCTUnwrap(try f.store.readInbox(address: f.recipientAddress).first { $0.id == id })
    XCTAssertEqual(original.sender.key, SessionAddress.desktopUser.key)
    XCTAssertTrue(original.wakeNotice.contains("A person sent"))
    XCTAssertFalse(original.wakeNotice.contains(original.text))
    XCTAssertEqual(
      try f.store.sendUserMessage(toWorkID: contact.workID, recipient: contact.address, text: original.text, requestID: "manual-1").id,
      original.id)
    let before = try mailboxFixtureBytes(f.store.mailboxSnapshot().messages)
    assertMailboxError(
      try f.store.sendUserMessage(toWorkID: contact.workID, recipient: f.senderAddress, text: "Wrong recipient", requestID: "manual-2"),
      "This session’s inbox is no longer connected to this work.")
    assertMailboxError(
      try f.store.sendMessage(
        from: SessionAddress.desktopUser, toWorkID: contact.workID, text: "Impersonation", requestID: "spoof", replyTo: nil),
      "Open your inbox before sending")
    let replyError = "Reply must reference an unresolved message from this recipient to you"
    assertMailboxError(
      try f.store.sendMessage(from: f.senderAddress, toWorkID: contact.workID, text: "Intercepted", requestID: "bad", replyTo: original.id),
      replyError)
    assertMailboxError(
      try f.store.sendMessage(
        from: f.recipientAddress, toWorkID: f.sender.id, text: "Wrong work", requestID: "wrong-work", replyTo: original.id), replyError)
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), before)
    XCTAssertNil(try f.store.acknowledgeMessage(id: original.id, recipient: f.recipientAddress).resolvedAt)
    let reply = try f.store.sendMessage(
      from: f.recipientAddress, toWorkID: contact.workID, text: "Ready to review.", requestID: "reply", replyTo: original.id)
    XCTAssertEqual(reply.recipient.key, SessionAddress.desktopUser.key)
    XCTAssertEqual(reply.conversationID, original.conversationID)
    XCTAssertEqual(reply.expiresAt, original.expiresAt)
    await model.perform(.refresh)
    XCTAssertEqual(model.messages.first?.text, "Ready to review.")
    try f.store.setMessagingEnabled(false)
    let retained = try mailboxFixtureBytes(f.store.mailboxSnapshot().messages)
    assertMailboxError(
      try f.store.sendUserMessage(toWorkID: contact.workID, recipient: contact.address, text: "Disabled", requestID: "more"),
      "Enable session messaging in the app's Messages window first")
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), retained)
  }
}
