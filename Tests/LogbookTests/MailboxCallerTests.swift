import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

// The lock protects the count shared with store callbacks.
private final class MailboxBeginCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func next() -> Int {
    lock.withLock {
      value += 1;
      return value
    }
  }
}

final class MailboxCallerTests: XCTestCase {
  private func reason(_ result: [String: Any]) -> String? { (result["structuredContent"] as? [String: Any])?["error"] as? String }

  func testClaimIdentityEnvironmentAndConnectionRebindingAreIndependent() throws {
    let f = try MailboxFixture()
    try f.store.setMessagingEnabled(false)
    try f.store.setMessagingEnabled(true)
    var client = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code")
    XCTAssertEqual(
      reason(try client.call("open_inbox", ["workId": f.recipient.id, "sessionId": f.sender.sessionID, "harness": f.sender.harness])),
      "Inbox identity must match your work claim and harness environment")
    XCTAssertTrue(try f.store.mailboxContacts().isEmpty)
    XCTAssertEqual(reason(try client.open(harness: "codex")), "Inbox identity must match your work claim and harness environment")
    var unbound = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", environmentOverride: [:])
    XCTAssertNil(try unbound.open(harness: "claude-code")["isError"])
    XCTAssertEqual(reason(try unbound.open(harness: "codex")), "This connection is already bound to another session")
    XCTAssertEqual(try f.store.mailboxContacts().map(\.workID), [f.sender.id])
    XCTAssertNil(try unbound.call("read_messages")["isError"])
  }

  func testMissingQueueAdapterDoesNotRegisterOrBindAndStillAllowsPull() throws {
    let f = try MailboxFixture()
    try f.store.setMessagingEnabled(false)
    try f.store.setMessagingEnabled(true)
    var client = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "codex")
    client.server = MCPServer(
      store: f.store, environment: ["CODEX_THREAD_ID": f.recipient.sessionID], now: fixtureRuntime.now, discovery: FixtureEmptyDiscovery(),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(), writeResponse: { [responses = client.responses] in responses.append($0) },
      serverVersion: "test", queueCodexMessage: nil)
    XCTAssertEqual(reason(try client.open(harness: "codex", delivery: "codex-queue")), "Codex queue delivery is unavailable; use pull")
    XCTAssertTrue(try f.store.mailboxContacts().isEmpty)
    XCTAssertNil(client.server.mailboxAddress)
    XCTAssertEqual(reason(try client.call("read_messages")), "Call open_inbox with your work claim first")
    XCTAssertNil(try client.open(harness: "codex")["isError"])
    XCTAssertEqual(try f.store.mailboxContacts().map(\.workID), [f.recipient.id])
    XCTAssertNil(try client.call("read_messages")["isError"])
  }

  func testChannelReadDiagnosticsSuppressRepeatedFailuresAndResetAfterSuccess() throws {
    let f = try MailboxFixture()
    let message = try f.send()
    let counter = MailboxBeginCounter()
    var hooks = LogbookStoreTestHooks()
    hooks.connectionPrepared = { database in
      let connection = counter.next()
      // Connection 1 loads the configuration and 2 opens the inbox; idle reads fail/fail/succeed/fail/fail, so connection 5 is recovery.
      if connection > 2 && connection != 5 {
        do { try f.store.executeRaw(database, sql: "PRAGMA query_only = ON") } catch { XCTFail("Cannot prepare read failure: \(error)") }
      }
    }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    var receiver = MailboxMCPFixture(store: store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: true)
    XCTAssertNil(try receiver.open(harness: "claude-code", delivery: "claude-channel")["isError"])
    let diagnosticURL = f.directory.appendingPathComponent("stderr")
    XCTAssertTrue(FileManager.default.createFile(atPath: diagnosticURL.path, contents: nil))
    let diagnostic = try FileHandle(forWritingTo: diagnosticURL)
    defer { try? diagnostic.close() }
    let saved = dup(STDERR_FILENO)
    XCTAssertGreaterThanOrEqual(saved, 0)
    defer {
      dup2(saved, STDERR_FILENO);
      close(saved)
    }
    XCTAssertEqual(dup2(diagnostic.fileDescriptor, STDERR_FILENO), STDERR_FILENO)
    for expectedCount in [1, 1, 1, 2, 2] {
      var events: [MCPInputEvent] = [.idle, .end]
      receiver.server.runEvents(readEvent: { _ in events.removeFirst() })
      let lines = String(decoding: try Data(contentsOf: diagnosticURL), as: UTF8.self).split(separator: "\n")
      XCTAssertEqual(lines.count, expectedCount)
      XCTAssertTrue(lines.allSatisfy { $0 == "Logbook channel delivery unavailable: attempt to write a readonly database" })
      XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), try mailboxFixtureBytes([message]))
    }
    XCTAssertEqual(receiver.responses.data.count, 1)
  }

  func testHandoffBetweenServerValidationAndInboxTransactionDoesNotBindOrRegister() throws {
    let f = try MailboxFixture()
    try f.store.setMessagingEnabled(false)
    try f.store.setMessagingEnabled(true)
    let counter = MailboxBeginCounter()
    var hooks = LogbookStoreTestHooks()
    hooks.beforeRawExecution = { _, sql in
      // openInbox first commits maintenance; its second transaction validates and registers the current owner.
      if sql == "BEGIN IMMEDIATE", counter.next() == 2 {
        do { _ = try f.store.handoff(id: f.sender.id, toSessionID: "new-owner", harness: "claude-code") } catch {
          XCTFail("Cannot hand off fixture: \(error)")
        }
      }
    }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    var client = MailboxMCPFixture(store: store, claude: f.sender, codex: f.recipient, harness: "claude-code")
    XCTAssertEqual(reason(try client.open(harness: "claude-code")), "Inbox identity must match your work claim and harness environment")
    XCTAssertTrue(try f.store.mailboxContacts().isEmpty)
    XCTAssertEqual(reason(try client.call("read_messages")), "Call open_inbox with your work claim first")
  }

  func testStaleChannelAndPullConnectionsNeverNotifyAndInterruptedAttemptsNeverReplay() throws {
    let f = try MailboxFixture()
    var receiver = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: true)
    _ = try receiver.open(harness: "claude-code", delivery: "claude-channel")
    var replacement = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: true)
    _ = try replacement.open(harness: "claude-code")
    let message = try f.store.sendMessage(
      from: f.recipientAddress, toWorkID: f.sender.id, text: "pending", requestID: "pending", replyTo: nil)
    receiver.server.deliverChannelMessages()
    replacement.server.deliverChannelMessages()
    XCTAssertEqual(receiver.responses.data.count, 1)
    XCTAssertEqual(replacement.responses.data.count, 1)
    XCTAssertEqual(try f.store.readInbox(address: f.senderAddress).map(\.id), [message.id])
    _ = try replacement.open(harness: "claude-code", delivery: "claude-channel")
    XCTAssertEqual(
      try f.store.claimMessageDelivery(id: message.id, recipient: f.senderAddress, expectedDelivery: .claudeChannel)?.deliveryState,
      .attempted)
    var fresh = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: true)
    _ = try fresh.open(harness: "claude-code", delivery: "claude-channel")
    fresh.server.deliverChannelMessages()
    XCTAssertEqual(fresh.responses.data.count, 1)
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.first?.deliveryState, .attempted)
    let queued = try MailboxFixture()
    _ = try queued.store.openInbox(workID: queued.recipient.id, expectedAddress: queued.recipientAddress, delivery: .codexQueue)
    let interrupted = try queued.send()
    _ = try queued.store.claimMessageDelivery(id: interrupted.id, recipient: queued.recipientAddress, expectedDelivery: .codexQueue)
    var freshSender = MailboxMCPFixture(store: queued.store, claude: queued.sender, codex: queued.recipient, harness: "claude-code")
    _ = try freshSender.open(harness: "claude-code")
    XCTAssertNil(
      try freshSender.call(
        "send_message", ["toWorkId": queued.recipient.id, "text": interrupted.text, "requestId": interrupted.requestID])["isError"])
    XCTAssertTrue(freshSender.responses.queued.isEmpty)
    XCTAssertEqual(try queued.store.mailboxSnapshot().messages.first?.deliveryState, .attempted)
    XCTAssertNil(try queued.store.mailboxSnapshot().messages.first?.acknowledgedAt)
  }

  func testAdaptersSuppressPullAcknowledgedAndResolvedQueuedMessages() throws {
    for channel in [false, true] {
      let f = try MailboxFixture()
      var client = MailboxMCPFixture(
        store: f.store, claude: f.sender, codex: f.recipient, harness: channel ? "codex" : "claude-code", channel: channel)
      _ = try client.open(harness: channel ? "codex" : "claude-code")
      let sender = channel ? f.recipientAddress : f.senderAddress
      let recipient = channel ? f.senderAddress : f.recipientAddress
      let target = channel ? f.sender : f.recipient
      let args: [String: Any] = ["toWorkId": target.id, "text": "pending", "requestId": "pending"]
      _ = try client.call("send_message", args)
      XCTAssertTrue(client.responses.queued.isEmpty)
      let pending = try XCTUnwrap(f.store.mailboxSnapshot().messages.first)
      XCTAssertEqual(pending.deliveryState, .queued)
      let ack = try f.store.sendMessage(from: sender, toWorkID: target.id, text: "ack", requestID: "ack", replyTo: nil)
      _ = try f.store.acknowledgeMessage(id: ack.id, recipient: recipient)
      let resolved = try f.store.sendMessage(from: sender, toWorkID: target.id, text: "resolved", requestID: "resolved", replyTo: nil)
      _ = try f.store.resolveConversation(messageID: resolved.id, participant: sender)
      _ = try f.store.openInbox(workID: target.id, expectedAddress: recipient, delivery: channel ? .claudeChannel : .codexQueue)
      if channel {
        var receiver = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: true)
        _ = try receiver.open(harness: "claude-code", delivery: "claude-channel")
        receiver.server.deliverChannelMessages()
        XCTAssertEqual(receiver.responses.data.count, 2, "Only the unacknowledged unresolved message may notify")
      } else {
        for (request, text) in [("ack", "ack"), ("resolved", "resolved")] {
          _ = try client.call("send_message", ["toWorkId": target.id, "text": text, "requestId": request])
        }
        XCTAssertTrue(client.responses.queued.isEmpty)
        _ = try client.call("send_message", args)
        XCTAssertEqual(client.responses.queued.count, 1)
      }
      let retained = try f.store.mailboxSnapshot().messages
      XCTAssertEqual(retained.first { $0.id == ack.id }?.deliveryState, .queued)
      XCTAssertEqual(retained.first { $0.id == resolved.id }?.deliveryState, .queued)
    }
  }

  func testCodexModeReplacementImmediatelyBeforeClaimDoesNotQueue() throws {
    let f = try MailboxFixture()
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    let counter = MailboxBeginCounter()
    var hooks = LogbookStoreTestHooks()
    hooks.beforeRawExecution = { _, sql in
      // Opening and sending use maintenance + operation transactions (four total).
      // Claim maintenance is fifth; replace the mode immediately before the claim write (sixth).
      if sql == "BEGIN IMMEDIATE", counter.next() == 6 {
        do {
          XCTAssertEqual(try f.store.mailboxSnapshot().messages.first?.deliveryState, .queued)
          _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .pull)
        } catch { XCTFail("Cannot replace mode: \(error)") }
      }
    }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    var client = MailboxMCPFixture(store: store, claude: f.sender, codex: f.recipient, harness: "claude-code")
    _ = try client.open(harness: "claude-code")
    XCTAssertNil(try client.call("send_message", ["toWorkId": f.recipient.id, "text": "pending", "requestId": "pending"])["isError"])
    XCTAssertEqual(counter.next(), 9, "Opening, sending, refused claim and final inbox read must each use two transactions")
    XCTAssertTrue(client.responses.queued.isEmpty)
    XCTAssertEqual(try f.store.mailboxSnapshot().messages.first?.deliveryState, .queued)
    XCTAssertEqual(try f.store.mailboxContacts().first { $0.workID == f.recipient.id }?.delivery, .pull)
  }

  func testInitializationChannelCapabilityEnabledAndDisabled() throws {
    let f = try MailboxFixture()
    for enabled in [false, true] {
      var client = MailboxMCPFixture(store: f.store, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: enabled)
      client.server.process(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#)
      let result = try XCTUnwrap(
        (JSONSerialization.jsonObject(with: XCTUnwrap(client.responses.data.last)) as? [String: Any])?["result"] as? [String: Any])
      let capabilities = try XCTUnwrap(result["capabilities"] as? [String: Any])
      let experimental = capabilities["experimental"] as? [String: Any]
      XCTAssertEqual(experimental?["claude/channel"] != nil, enabled)
    }
  }

  func testNativeInputIdleDataEOFInterruptionAndErrors() throws {
    var descriptors: [Int32] = [0, 0]
    XCTAssertEqual(pipe(&descriptors), 0)
    defer {
      close(descriptors[0]);
      close(descriptors[1])
    }
    if case .idle = try MCPInput.readEvent(
      descriptor: descriptors[0], maximumCount: 16,
      poll: { pointer, count, timeout in
        XCTAssertEqual(count, 1);
        XCTAssertEqual(timeout, 1_000)
        return Darwin.poll(pointer, count, 0)
      })
    {
    } else {
      XCTFail("Empty native pipe must be idle")
    }
    XCTAssertEqual(write(descriptors[1], "x", 1), 1)
    if case .data(let bytes) = try MCPInput.readEvent(descriptor: descriptors[0], maximumCount: 16) {
      XCTAssertEqual(bytes, Data("x".utf8))
    } else {
      XCTFail("Expected pipe bytes")
    }
    if case .idle = try MCPInput.readEvent(
      descriptor: descriptors[0], maximumCount: 16,
      poll: { _, _, _ in
        errno = EINTR;
        return -1
      })
    {
    } else {
      XCTFail("Interrupted poll must be idle")
    }
    XCTAssertThrowsError(
      try MCPInput.readEvent(
        descriptor: descriptors[0], maximumCount: 16,
        poll: { _, _, _ in
          errno = EIO;
          return -1
        })
    ) { assertNativePOSIXRefusal($0, code: EIO, operation: "Poll MCP stdin") }
    let closed = dup(descriptors[0]);
    close(closed)
    assertMailboxError(try MCPInput.readEvent(descriptor: closed, maximumCount: 16), "MCP input descriptor is closed")
    close(descriptors[1]);
    descriptors[1] = -1
    if case .end = try MCPInput.readEvent(descriptor: descriptors[0], maximumCount: 16) {
    } else {
      XCTFail("Closed writer must produce EOF")
    }
  }
}
