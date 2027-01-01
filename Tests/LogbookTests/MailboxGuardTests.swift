import CSQLite
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

func assertMailboxError<T>(
  _ expression: @autoclosure () throws -> T, _ reason: String, notFound: Bool = false, file: StaticString = #filePath, line: UInt = #line
) {
  XCTAssertThrowsError(try expression(), file: file, line: line) { error in
    switch error {
    case LogbookError.invalid(let message) where !notFound, LogbookError.notFound(let message) where notFound:
      XCTAssertEqual(message, reason, file: file, line: line)
    default: XCTFail("Wrong error: \(error)", file: file, line: line)
    }
  }
}

// The lock protects the one-shot gate and worker outcomes; native semaphores bound each arranged wait.
final class MailboxRaceGate: @unchecked Sendable {
  private let lock = NSLock()
  private var armed = true
  private var outcomes: [Result<Bool, Error>] = []
  let entered = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  let contender = DispatchSemaphore(value: 0)
  func contenderEntered(within seconds: TimeInterval) -> Bool { contender.wait(timeout: .now() + seconds) == .success }
  func pause() {
    guard
      lock.withLock({
        let value = armed;
        armed = false;
        return value
      })
    else { return }
    entered.signal()
    XCTAssertEqual(release.wait(timeout: .now() + 30), .success, "Mailbox writer release")
  }
  func append(_ value: Result<Bool, Error>) { lock.withLock { outcomes.append(value) } }
  var results: [Result<Bool, Error>] { lock.withLock { outcomes } }
}

final class MailboxGuardTests: XCTestCase {
  func testIdentityValidationAndReplacementContacts() throws {
    let f = try MailboxFixture()
    let stable = "Messaging requires a stable harness session identity"
    for (session, harness) in [
      ("mcp-fallback", "codex"), (String(repeating: "x", count: 257), "codex"), ("bad\0id", "codex"),
      ("id", String(repeating: "h", count: 65)), ("id", "bad\0harness"),
    ] {
      let item = try registerWork(in: f.store, sessionID: session, harness: harness, branch: UUID().uuidString)
      assertMailboxError(
        try f.store.openInbox(workID: item.id, expectedAddress: .init(harness: harness, sessionID: session), delivery: .pull), stable)
      XCTAssertEqual(try f.store.mailboxContacts().count, 2)
    }
    let invalidCodex = try registerWork(in: f.store, sessionID: "not-a-uuid", harness: "codex", branch: "uuid")
    assertMailboxError(
      try f.store.openInbox(
        workID: invalidCodex.id, expectedAddress: .init(harness: "codex", sessionID: invalidCodex.sessionID), delivery: .codexQueue),
      "Codex queue delivery requires a Codex session UUID")
    let nonCodex = try registerWork(
      in: f.store, sessionID: "00000000-0000-0000-0000-000000000002", harness: "claude-code", branch: "non-codex")
    let contactsBefore = try mailboxFixtureBytes(f.store.mailboxContacts())
    assertMailboxError(
      try f.store.openInbox(
        workID: nonCodex.id, expectedAddress: .init(harness: nonCodex.harness, sessionID: nonCodex.sessionID), delivery: .codexQueue),
      "Codex queue delivery requires a Codex session UUID")
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxContacts()), contactsBefore)
    let replacement = try registerWork(in: f.store, sessionID: f.recipient.sessionID, harness: f.recipient.harness, branch: "new-claim")
    _ = try f.store.openInbox(workID: replacement.id, expectedAddress: f.recipientAddress, delivery: .pull)
    XCTAssertEqual(try f.store.mailboxContacts().filter { $0.address.key == f.recipientAddress.key }.map(\.workID), [replacement.id])
    assertMailboxError(try f.send(), "Recipient has not opened an inbox for this work")
    _ = try f.store.update(id: replacement.id, status: .completed)
    XCTAssertEqual(try f.store.mailboxContacts().map(\.workID), [f.sender.id])
    assertMailboxError(
      try f.store.sendMessage(from: f.senderAddress, toWorkID: replacement.id, text: "closed", requestID: "closed", replyTo: nil),
      "Recipient has not opened an inbox for this work")
    XCTAssertTrue(try f.store.mailboxSnapshot().messages.isEmpty)
  }

  func testIneligibleHandoffOmitsOnlyOldContactAndPreservesDatabaseErrors() throws {
    let f = try MailboxFixture()
    let stale = try registerWork(in: f.store, sessionID: "stale", branch: "stale")
    _ = try f.store.openInbox(workID: stale.id, expectedAddress: .init(harness: stale.harness, sessionID: stale.sessionID), delivery: .pull)
    _ = try f.store.handoff(id: stale.id, toSessionID: "mcp-fallback", harness: "codex")
    XCTAssertEqual(Set(try f.store.mailboxContacts().map(\.workID)), [f.sender.id, f.recipient.id])
    let message = try f.send()
    XCTAssertEqual(try f.store.readInbox(address: f.recipientAddress).map(\.id), [message.id])
    XCTAssertNotNil(try f.store.acknowledgeMessage(id: message.id, recipient: f.recipientAddress).acknowledgedAt)
    try f.store.withDatabase { try f.store.executeRaw($0, sql: "ALTER TABLE work_items RENAME COLUMN summary TO missing_summary") }
    XCTAssertThrowsError(try f.store.mailboxContacts()) { error in
      guard case LogbookError.database = error else { return XCTFail("Database errors must survive: \(error)") }
    }
  }

  func testDisabledAndRevokedOperationsPreserveRetainedMessages() throws {
    let f = try MailboxFixture()
    let message = try f.send()
    let disabled = "Enable session messaging in the app's Messages window first"
    try f.store.setMessagingEnabled(false)
    assertMailboxError(try f.store.mailboxContacts(), disabled)
    assertMailboxError(try f.send(requestID: "disabled"), disabled)
    assertMailboxError(try f.store.readInbox(address: f.senderAddress), disabled)
    assertMailboxError(try f.store.resolveConversation(messageID: message.id, participant: f.senderAddress), disabled)
    assertMailboxError(try f.store.acknowledgeMessage(id: message.id, recipient: f.recipientAddress), disabled)
    assertMailboxError(
      try f.store.claimMessageDelivery(id: message.id, recipient: f.recipientAddress, expectedDelivery: .codexQueue), disabled)
    try f.store.setMessagingEnabled(true)
    assertMailboxError(try f.store.resolveConversation(messageID: message.id, participant: f.senderAddress), "Inbox is not connected")
    _ = try f.store.openInbox(workID: f.sender.id, expectedAddress: f.senderAddress, delivery: .pull)
    assertMailboxError(
      try f.store.acknowledgeMessage(id: message.id, recipient: f.recipientAddress), "Message not found for this session", notFound: true)
    assertMailboxError(
      try f.store.claimMessageDelivery(id: message.id, recipient: f.recipientAddress, expectedDelivery: .codexQueue),
      "Message not found for this session", notFound: true)
    try f.store.setMessagingEnabled(false)
    try f.store.setMessagingEnabled(true)
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .pull)
    assertMailboxError(try f.send(requestID: "unregistered-sender"), "Open your inbox before sending")
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), try mailboxFixtureBytes([message]))
  }

  func testParticipantFilteringRequestConflictsAndIndependentResolution() throws {
    let f = try MailboxFixture()
    let third = try registerWork(in: f.store, sessionID: "third", branch: "third")
    let address = SessionAddress(harness: third.harness, sessionID: third.sessionID)
    _ = try f.store.openInbox(workID: third.id, expectedAddress: address, delivery: .pull)
    let original = try f.send()
    let independent = try f.store.sendMessage(from: address, toWorkID: f.recipient.id, text: "other", requestID: "request", replyTo: nil)
    XCTAssertEqual(try f.store.readInbox(address: f.senderAddress).map(\.id), [original.id])
    XCTAssertEqual(try f.store.readInbox(address: address).map(\.id), [independent.id])
    XCTAssertEqual(try f.store.readInbox(address: f.recipientAddress).map(\.id), [original.id, independent.id])
    let beforeResolution = try mailboxFixtureBytes(f.store.mailboxSnapshot().messages)
    assertMailboxError(
      try f.store.resolveConversation(messageID: original.id, participant: address), "Conversation not found for this session",
      notFound: true)
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), beforeResolution)
    let conflict = "requestId already belongs to a different message"
    assertMailboxError(
      try f.store.sendMessage(from: f.senderAddress, toWorkID: third.id, text: original.text, requestID: "request", replyTo: nil), conflict)
    assertMailboxError(
      try f.store.sendMessage(
        from: f.senderAddress, toWorkID: f.recipient.id, text: original.text, requestID: "request", replyTo: original.id), conflict)
    assertMailboxError(
      try f.store.sendMessage(
        from: f.recipientAddress, toWorkID: third.id, text: "wrong peer", requestID: "wrong-peer", replyTo: original.id),
      "Reply must reference an unresolved message from this recipient to you")
    assertMailboxError(
      try f.store.sendMessage(
        from: address, toWorkID: f.sender.id, text: "Not addressed to me", requestID: "wrong-direction", replyTo: original.id),
      "Reply must reference an unresolved message from this recipient to you")
    _ = try f.store.handoff(id: f.recipient.id, toSessionID: "new-recipient", harness: "codex")
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: .init(harness: "codex", sessionID: "new-recipient"), delivery: .pull)
    assertMailboxError(
      try f.store.sendMessage(from: f.senderAddress, toWorkID: f.recipient.id, text: original.text, requestID: "request", replyTo: nil),
      conflict)
    _ = try f.store.handoff(id: f.recipient.id, toSessionID: f.recipient.sessionID, harness: f.recipient.harness)
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .pull)
    let newerClaim = try registerWork(in: f.store, sessionID: f.recipient.sessionID, harness: f.recipient.harness, branch: "new")
    _ = try f.store.openInbox(workID: newerClaim.id, expectedAddress: f.recipientAddress, delivery: .pull)
    assertMailboxError(
      try f.store.sendMessage(from: f.senderAddress, toWorkID: newerClaim.id, text: original.text, requestID: "request", replyTo: nil),
      conflict)
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.count, 2)
    let resolved = try f.store.resolveConversation(messageID: original.id, participant: f.senderAddress)
    f.clock.set(f.clock().addingTimeInterval(60))
    XCTAssertEqual(try f.store.resolveConversation(messageID: original.id, participant: f.senderAddress).resolvedAt, resolved.resolvedAt)
    let retained = try XCTUnwrap(f.store.mailboxSnapshot().messages.first { $0.id == independent.id })
    XCTAssertEqual(try mailboxFixtureBytes(retained), try mailboxFixtureBytes(independent))
  }

  func testLiteralRetentionSizeAndRenewalBoundaries() throws {
    let f = try MailboxFixture()
    let start = f.clock()
    let message = try f.send(text: String(repeating: "x", count: 16_384))
    XCTAssertEqual(message.expiresAt, start.addingTimeInterval(604_800))
    assertMailboxError(
      try f.send(requestID: "too-large", text: String(repeating: "x", count: 16_385)),
      "Message must contain text, have no NUL, and fit within 16 KiB")
    let resolved = try f.store.resolveConversation(messageID: message.id, participant: f.senderAddress)
    XCTAssertEqual(resolved.removalDeadline, start.addingTimeInterval(86_400))
    f.clock.set(start.addingTimeInterval(86_399))
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.map(\.id), [message.id])
    f.clock.set(start.addingTimeInterval(86_400))
    XCTAssertTrue(try f.store.mailboxSnapshot().messages.isEmpty)
    _ = try f.store.readInbox(address: f.senderAddress)
    _ = try f.store.readInbox(address: f.recipientAddress)
    let later = try f.send(requestID: "later")
    f.clock.set(later.expiresAt.addingTimeInterval(-1))
    _ = try f.store.readInbox(address: f.senderAddress)
    _ = try f.store.readInbox(address: f.recipientAddress)
    let lateResolution = try f.store.resolveConversation(messageID: later.id, participant: f.senderAddress)
    XCTAssertEqual(lateResolution.removalDeadline, later.expiresAt)
    f.clock.set(later.expiresAt)
    XCTAssertTrue(try f.store.mailboxSnapshot().messages.isEmpty)
    XCTAssertEqual(try f.store.mailboxContacts().count, 2, "Inbox reads renew registrations")
    _ = try f.send(requestID: "renewed")
  }

  func testExpectedDeliveryModeIsCheckedInClaimTransaction() throws {
    let f = try MailboxFixture()
    let message = try f.send()
    for mode in [MailboxDelivery.codexQueue, .claudeChannel] {
      XCTAssertNil(try f.store.claimMessageDelivery(id: message.id, recipient: f.recipientAddress, expectedDelivery: mode))
      XCTAssertEqual(try f.store.mailboxSnapshot().messages.first?.deliveryState, .queued)
    }
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    XCTAssertNil(try f.store.claimMessageDelivery(id: message.id, recipient: f.recipientAddress, expectedDelivery: .pull))
    XCTAssertEqual(
      try f.store.claimMessageDelivery(id: message.id, recipient: f.recipientAddress, expectedDelivery: .codexQueue)?.deliveryState,
      .attempted)
  }

  func testCompetingRecipientGlobalContactAdmissionsAndDeliveryClaims() throws {
    for kind in ["recipient", "global", "contact", "delivery"] {
      let f = try MailboxFixture()
      if kind == "recipient" { for index in 0..<99 { _ = try f.send(requestID: "seed-\(index)") } }
      if kind == "global" {
        for index in 0..<10 {
          let item = try registerWork(in: f.store, sessionID: "global-\(index)", branch: "global-\(index)")
          _ = try f.store.openInbox(
            workID: item.id, expectedAddress: .init(harness: item.harness, sessionID: item.sessionID), delivery: .pull)
          for row in 0..<(index == 9 ? 99 : 100) {
            _ = try f.store.sendMessage(from: f.senderAddress, toWorkID: item.id, text: "seed", requestID: "\(index)-\(row)", replyTo: nil)
          }
        }
      }
      if kind == "contact" {
        for index in 0..<197 {
          let item = try registerWork(in: f.store, sessionID: "contact-\(index)", branch: "contact-\(index)")
          _ = try f.store.openInbox(
            workID: item.id, expectedAddress: .init(harness: item.harness, sessionID: item.sessionID), delivery: .pull)
        }
      }
      let target = try registerWork(in: f.store, sessionID: "target", branch: "target")
      let another = try registerWork(in: f.store, sessionID: "another", branch: "another")
      var messageID = ""
      if kind == "delivery" {
        _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
        messageID = try f.send().id
      }
      let contactsBefore = try f.store.mailboxContacts().map(\.workID)
      let before = try f.store.mailboxSnapshot().messages
      let retainedBefore = before.map(\.id)
      let gate = MailboxRaceGate()
      var firstHooks = LogbookStoreTestHooks()
      firstHooks.mailboxWillWrite = { gate.pause() }
      var secondHooks = LogbookStoreTestHooks()
      secondHooks.rawRetry = { _, _ in gate.contender.signal() }
      let first = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: firstHooks)
      // A short SQLite wait makes the contender report the held lock at once rather than after the store's five-second default.
      // Its retries outlast the gate's release, so it takes the lock once the first writer commits and then fails admission,
      // which is what the assertions below require; the short timeout only bounds how long a regression can hang, to
      // `executeRaw`'s retry budget: fifty attempts with short sleeps between them plus this busy wait each time, about seven seconds
      // in all.
      let second = LogbookStore(
        runtime: fixtureRuntime, databaseURL: f.store.databaseURL, busyTimeoutMilliseconds: 50, testHooks: secondHooks)
      let sender = f.senderAddress, recipient = f.recipientAddress, workID = f.recipient.id, deliveryID = messageID
      let workers = DispatchGroup()
      for (index, store) in [first, second].enumerated() {
        workers.enter()
        DispatchQueue.global().async {
          defer {
            workers.leave();
            if index == 1 { gate.contender.signal() }
          }
          gate.append(
            Result {
              if kind == "contact" {
                let item = index == 0 ? target : another
                _ = try store.openInbox(
                  workID: item.id, expectedAddress: .init(harness: item.harness, sessionID: item.sessionID), delivery: .pull)
                return true
              }
              if kind == "delivery" {
                return try store.claimMessageDelivery(id: deliveryID, recipient: recipient, expectedDelivery: .codexQueue) != nil
              }
              _ = try store.sendMessage(from: sender, toWorkID: workID, text: "race", requestID: "race-\(index)", replyTo: nil)
              return true
            })
        }
        if index == 0 { XCTAssertEqual(gate.entered.wait(timeout: .now() + 30), .success, kind) }
      }
      XCTAssertEqual(gate.contender.wait(timeout: .now() + 30), .success, "Contender must reach the SQLite lock or finish")
      gate.release.signal()
      XCTAssertEqual(workers.wait(timeout: .now() + 30), .success, kind)
      XCTAssertEqual(gate.results.count, 2, kind)
      if kind == "delivery" {
        let results = try gate.results.map { try $0.get() }
        XCTAssertEqual(results.filter { $0 }.count, 1)
        XCTAssertEqual(results.filter { !$0 }.count, 1)
      } else {
        XCTAssertEqual(gate.results.compactMap { try? $0.get() }.filter { $0 }.count, 1, kind)
        XCTAssertEqual(gate.results.filter { if case .failure = $0 { true } else { false } }.count, 1, kind)
        for result in gate.results {
          if case .failure(let error) = result {
            guard case LogbookError.invalid(let reason) = error else {
              XCTFail("Wrong loser error: \(error)");
              continue
            }
            XCTAssertEqual(
              reason,
              kind == "contact"
                ? "Contact capacity reached; inactive contacts expire after seven days"
                : "Inbox capacity reached; resolve or clear conversations before sending more")
          }
        }
      }
      let after = try f.store.mailboxSnapshot().messages
      let retainedAfter = after.map(\.id)
      if kind == "delivery" {
        let retained = try XCTUnwrap(after.first { $0.id == deliveryID })
        XCTAssertEqual(retained.deliveryState, .attempted)
        XCTAssertNil(retained.acknowledgedAt)
      }
      if kind != "delivery" {
        for original in before {
          let retained = try XCTUnwrap(after.first { $0.id == original.id })
          XCTAssertEqual(try mailboxFixtureBytes(retained), try mailboxFixtureBytes(original), kind)
        }
      }
      XCTAssertTrue(Set(retainedBefore).isSubset(of: Set(retainedAfter)), kind)
      XCTAssertEqual(retainedAfter.count, retainedBefore.count + (["recipient", "global"].contains(kind) ? 1 : 0), kind)
      if kind == "contact" {
        let contacts = try f.store.mailboxContacts().map(\.workID)
        XCTAssertEqual(contacts.count, 200)
        XCTAssertTrue(Set(contactsBefore).isSubset(of: Set(contacts)))
      }
    }
  }
}

extension MailboxGuardTests {
  @MainActor func testMessagesModelCancellationAndErrorsPreservePublishedState() async throws {
    let f = try MailboxFixture()
    _ = try f.send()
    let gate = MailboxRaceGate()
    var hooks = LogbookStoreTestHooks()
    hooks.connectionPrepared = { _ in gate.pause() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    let model = MessagesModel(runtime: fixtureRuntime, store: store)
    let action = Task { await model.perform(.refresh) }
    try await waitUntil { gate.entered.wait(timeout: .now()) == .success }
    action.cancel()
    gate.release.signal()
    _ = await action.value
    XCTAssertFalse(model.isLoading)
    XCTAssertFalse(model.enabled)
    XCTAssertTrue(model.messages.isEmpty)
    XCTAssertNil(model.error)
    await model.perform(.refresh)
    XCTAssertEqual(model.messages.count, 1)
    var errorHooks = LogbookStoreTestHooks()
    errorHooks.connectionPrepared = { database in XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
    }
    let failing = MessagesModel(
      runtime: fixtureRuntime, store: LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: errorHooks))
    await failing.perform(.clear)
    XCTAssertEqual(failing.error, "attempt to write a readonly database")
    XCTAssertFalse(failing.isLoading)
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.count, 1)
  }

  @MainActor func testRetentionRunsThroughAppRefreshContactsInboxAndSendCallers() async throws {
    for caller in ["refresh", "contacts", "inbox", "send"] {
      let f = try MailboxFixture()
      let message = try f.send()
      f.clock.set(message.expiresAt.addingTimeInterval(-1))
      _ = try f.store.readInbox(address: f.senderAddress)
      _ = try f.store.readInbox(address: f.recipientAddress)
      f.clock.set(message.expiresAt)
      switch caller {
      case "refresh":
        let clock = f.clock
        let model = LogbookModel(
          runtime: fixtureRuntime.replacingNow { clock() }, store: f.store, discovery: FixtureEmptyDiscovery(),
          harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
        await model.refresh()
        XCTAssertNil(model.errorMessage)
      case "contacts": XCTAssertEqual(try f.store.mailboxContacts().count, 2)
      case "inbox": XCTAssertTrue(try f.store.readInbox(address: f.recipientAddress).isEmpty)
      default: _ = try f.send(requestID: "new")
      }
      let retained = try f.store.withDatabase {
        try f.store.scalarString($0, sql: "SELECT COUNT(*) FROM mailbox_messages WHERE id = ?", values: [message.id])
      }
      XCTAssertEqual(retained, "0", caller)
    }
  }
}

func mailboxFixtureBytes<Value: Encodable>(_ value: Value) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  return try encoder.encode(value)
}
