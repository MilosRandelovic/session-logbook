import CSQLite
import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook
@testable import SessionLogbookMCP

// The lock owns response and delivery observations across the Sendable callbacks.
final class MailboxResponses: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Data] = []
  private var notifications: [String] = []
  func append(_ data: Data) { lock.withLock { values.append(data) } }
  func queued(_ sessionID: String, notice: String) { lock.withLock { notifications.append(sessionID + ":" + notice) } }
  var data: [Data] { lock.withLock { values } }
  var queued: [String] { lock.withLock { notifications } }
}

struct MailboxMCPFixture {
  let store: LogbookStore
  let claude: WorkItem
  let codex: WorkItem
  let responses = MailboxResponses()
  var server: MCPServer

  init(
    store: LogbookStore, claude: WorkItem, codex: WorkItem, harness: String, channel: Bool = false, queueResult: Bool? = true,
    environmentOverride: [String: String]? = nil, grokMonitorExecutable: URL? = nil
  ) {
    self.store = store
    self.claude = claude
    self.codex = codex
    let responses = responses
    let environment = harness == "codex" ? ["CODEX_THREAD_ID": codex.sessionID] : ["CLAUDE_SESSION_ID": claude.sessionID]
    server = MCPServer(
      store: store, environment: environmentOverride ?? environment, now: fixtureRuntime.now, discovery: FixtureEmptyDiscovery(),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      writeResponse: { data in
        if let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          value["method"] as? String == "notifications/claude/channel"
        {
          Self.assertAttempted(store: store, notice: String(decoding: data, as: UTF8.self))
        }
        responses.append(data)
      }, serverVersion: "test", channelEnabled: channel, grokMonitorExecutable: grokMonitorExecutable,
      queueCodexMessage: { sessionID, notice in
        responses.queued(sessionID, notice: notice)
        Self.assertAttempted(store: store, notice: notice)
        return try CodexQueuePolicy.enqueue(
          sessionID: sessionID, notice: notice, isExecutable: { $0 == "/usr/local/bin/codex" },
          run: { _, _, _, _ in
            guard let queueResult else { throw SubprocessError.timedOut("fixture") }
            return queueResult ? 0 : 1
          })
      })
  }

  private static func assertAttempted(store: LogbookStore, notice: String) {
    let fresh = LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL)
    do {
      let message = try XCTUnwrap(fresh.mailboxSnapshot().messages.first { notice.contains($0.id) })
      XCTAssertEqual(message.deliveryState, .attempted)
      XCTAssertNil(message.acknowledgedAt)
    } catch { XCTFail("Cannot inspect committed delivery attempt: \(error)") }
  }

  mutating func call(_ name: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
    server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.data.last)) as? [String: Any])
    return try XCTUnwrap(response["result"] as? [String: Any])
  }

  mutating func open(harness: String, delivery: String = "pull") throws -> [String: Any] {
    let item = harness == "codex" ? codex : claude
    return try call("open_inbox", ["workId": item.id, "sessionId": item.sessionID, "harness": harness, "delivery": delivery])
  }
}

final class MailboxMCPTests: XCTestCase {
  func testGrokRegistrationOffersNativeMonitorOnlyWithConsentAdapterAndStableIdentity() throws {
    let f = try MailboxFixture()
    let session = UUID().uuidString
    let executable = URL(fileURLWithPath: "/Test App's Bundle/session-logbook-mcp")
    var client = MailboxMCPFixture(
      store: f.store, claude: f.sender, codex: f.recipient, harness: "grok",
      environmentOverride: ["SESSIONLOGBOOK_HARNESS": "grok", "GROK_SESSION_ID": session], grokMonitorExecutable: executable)
    let registration = ["repositoryPath": f.recipient.repositoryPath, "branch": "grok", "summary": "Working"]
    let withoutConsent = try client.call("register_work", registration)
    let work = try XCTUnwrap(withoutConsent["structuredContent"] as? [String: Any])
    let workID = try XCTUnwrap(work["id"] as? String)
    let open = ["workId": workID, "sessionId": session, "harness": "grok", "delivery": "grok-monitor"]
    XCTAssertEqual(try client.call("open_inbox", open)["isError"] as? Bool, true)
    XCTAssertFalse(try f.store.mailboxContacts().contains { $0.workID == workID })
    try f.store.setAutomaticWake(true, for: .grok)
    for result in [try client.call("register_work", registration), try client.call("open_inbox", open)] {
      let text = try XCTUnwrap((result["content"] as? [[String: String]])?.first?["text"])
      XCTAssertTrue(text.contains("persistent=true"))
      XCTAssertTrue(text.contains("'/Test App'\\''s Bundle/session-logbook-mcp' --watch-grok-inbox '\(session)'"))
    }
    XCTAssertEqual(try f.store.mailboxContacts().first { $0.workID == workID }?.delivery, .grokMonitor)
    for environment in [["SESSIONLOGBOOK_HARNESS": "grok"], ["CODEX_THREAD_ID": session]] {
      let native = environment["SESSIONLOGBOOK_HARNESS"] != nil
      var other = MailboxMCPFixture(
        store: f.store, claude: f.sender, codex: f.recipient, harness: "grok", environmentOverride: environment,
        grokMonitorExecutable: native ? nil : executable)
      XCTAssertEqual(try other.call("open_inbox", open)["isError"] as? Bool, true)
    }
  }

  func testGrokMonitorCommandUsesQuotedEffectiveDatabaseOnlyForNonemptyOverride() throws {
    let f = try MailboxFixture()
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.directory.appendingPathComponent("effective store's.sqlite3"))
    try store.setMessagingEnabled(true)
    let session = UUID().uuidString
    let work = try registerWork(in: store, sessionID: session, harness: "grok", branch: "grok")
    try store.setAutomaticWake(true, for: .grok)
    for override in [nil, "", "/ignored override's path.sqlite3"] as [String?] {
      var environment = ["SESSIONLOGBOOK_HARNESS": "grok", "GROK_SESSION_ID": session]
      environment["SESSIONLOGBOOK_DATABASE_PATH"] = override
      var client = MailboxMCPFixture(
        store: store, claude: f.sender, codex: f.recipient, harness: "grok", environmentOverride: environment,
        grokMonitorExecutable: URL(fileURLWithPath: "/Test App/session-logbook-mcp"))
      let result = try client.call("open_inbox", ["workId": work.id, "sessionId": session, "harness": "grok", "delivery": "grok-monitor"])
      let text = try XCTUnwrap((result["content"] as? [[String: String]])?.first?["text"])
      let command = "'/Test App/session-logbook-mcp' --watch-grok-inbox '\(session)'"
      if let override, !override.isEmpty {
        let quotedPath = "'" + store.databaseURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        XCTAssertTrue(text.contains("command: SESSIONLOGBOOK_DATABASE_PATH=\(quotedPath) " + command))
        XCTAssertFalse(text.contains(override))
      } else {
        XCTAssertTrue(text.contains("command: " + command))
        XCTAssertFalse(text.contains("SESSIONLOGBOOK_DATABASE_PATH="))
      }
    }
  }

  @MainActor func testAutomaticRegistrationUsesPersistedHarnessPolicyAndTestNeedsRecipientReceipt() async throws {
    let fixture = try MailboxFixture()
    let store = fixture.store
    try store.setMessagingEnabled(false)
    try store.setMessagingEnabled(true)
    let model = MessagesModel(runtime: fixtureRuntime, store: store, queueCodex: { _, _ in true })
    var client = MailboxMCPFixture(store: store, claude: fixture.sender, codex: fixture.recipient, harness: "codex")
    let registration: [String: Any] = [
      "repositoryPath": fixture.recipient.repositoryPath, "branch": fixture.recipient.branch, "summary": "Idle test", "harness": "codex",
    ]
    XCTAssertNil(try client.call("register_work", registration)["isError"])
    XCTAssertTrue(try store.mailboxContacts().isEmpty)
    await model.perform(.wake(.codex, true))
    let reopened = LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL)
    client = MailboxMCPFixture(store: reopened, claude: fixture.sender, codex: fixture.recipient, harness: "codex")
    XCTAssertNil(try client.call("register_work", registration)["isError"])
    XCTAssertEqual(try store.mailboxContacts().map(\.delivery), [.codexQueue])
    XCTAssertEqual(try store.mailboxSnapshot().wakeHarnesses, [.codex])
    await model.perform(.test(fixture.recipient.id))
    let message = try XCTUnwrap(model.messages.first)
    XCTAssertEqual(message.deliveryState, .queueAccepted)
    XCTAssertNil(message.acknowledgedAt)
    XCTAssertNil(try client.call("read_messages")["isError"])
    XCTAssertNil(try client.call("acknowledge_message", ["messageId": message.id])["isError"])
    await model.perform(.refresh)
    XCTAssertNotNil(model.messages.first?.acknowledgedAt)
    XCTAssertNotNil(model.messages.first?.resolvedAt)
    await model.perform(.wake(.codex, false))
    XCTAssertEqual(try store.mailboxContacts().map(\.delivery), [.pull])
    let retained = try mailboxFixtureBytes(store.mailboxSnapshot().messages)
    assertMailboxError(try store.sendWakeTest(toWorkID: fixture.recipient.id), "This session is using manual delivery")
    XCTAssertEqual(try mailboxFixtureBytes(store.mailboxSnapshot().messages), retained)
    XCTAssertEqual(try client.open(harness: "codex", delivery: "codex-queue")["isError"] as? Bool, true)
  }

  @MainActor func testCodexStarterRunsOnlyOnEnableBeforePersistenceAndFailureKeepsPreferenceOff() async throws {
    let f = try MailboxFixture()
    let starts = MailboxResponses()
    let model = MessagesModel(
      runtime: fixtureRuntime, store: f.store,
      startCodexDaemon: {
        XCTAssertFalse(try f.store.mailboxSnapshot().wakeHarnesses.contains(.codex))
        starts.queued("daemon", notice: "start")
      })
    await model.perform(.wake(.codex, true))
    XCTAssertNil(model.error)
    XCTAssertEqual(starts.queued.count, 1)
    XCTAssertTrue(try f.store.mailboxSnapshot().wakeHarnesses.contains(.codex))
    await model.perform(.wake(.codex, false))
    await model.perform(.wake(.claudeCode, true))
    await model.perform(.wake(.claudeCode, false))
    XCTAssertEqual(starts.queued.count, 1)
    let failing = MessagesModel(
      runtime: fixtureRuntime, store: f.store, startCodexDaemon: { throw LogbookError.invalid("injected daemon failure") })
    await failing.perform(.wake(.codex, true))
    XCTAssertEqual(failing.error, "injected daemon failure")
    XCTAssertFalse(try f.store.mailboxSnapshot().wakeHarnesses.contains(.codex))
  }

  func testOmittedDeliveryUsesReopenedPreferenceWithExplicitPullAndUnavailableFallback() throws {
    let f = try MailboxFixture()
    try f.store.setAutomaticWake(true, for: .claudeCode)
    for (channel, explicit, expected) in [(true, false, "claude-channel"), (true, true, "pull"), (false, false, "pull")] {
      let reopened = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL)
      var client = MailboxMCPFixture(store: reopened, claude: f.sender, codex: f.recipient, harness: "claude-code", channel: channel)
      var arguments: [String: Any] = ["workId": f.sender.id, "sessionId": f.sender.sessionID, "harness": "claude-code"]
      if explicit { arguments["delivery"] = "pull" }
      let result = try client.call("open_inbox", arguments)
      XCTAssertNil(result["isError"])
      XCTAssertEqual((result["structuredContent"] as? [String: Any])?["delivery"] as? String, expected)
      XCTAssertEqual(try f.store.mailboxContacts().first { $0.workID == f.sender.id }?.delivery.rawValue, expected)
    }
  }

  func testRegistrationKeepsCommittedClaimAndReportsInboxFailure() throws {
    let f = try MailboxFixture()
    try f.store.setAutomaticWake(true, for: .codex)
    let connections = MailboxResponses()
    var hooks = LogbookStoreTestHooks()
    hooks.connectionPrepared = { database in
      connections.queued("connection", notice: "prepared")
      if connections.queued.count == 2 { XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK) }
    }
    let reopened = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    var client = MailboxMCPFixture(store: reopened, claude: f.sender, codex: f.recipient, harness: "codex")
    let result = try client.call(
      "register_work",
      [
        "repositoryPath": f.recipient.repositoryPath, "branch": f.recipient.branch, "summary": "Committed despite inbox failure",
        "harness": "codex",
      ])
    XCTAssertNil(result["isError"])
    XCTAssertEqual((result["structuredContent"] as? [String: Any])?["id"] as? String, f.recipient.id)
    let content = try XCTUnwrap(result["content"] as? [[String: Any]])
    XCTAssertTrue(content.first?["text"] as? String != nil)
    XCTAssertTrue((content.first?["text"] as? String)?.contains("Inbox unavailable: attempt to write a readonly database") == true)
    XCTAssertEqual(try f.store.item(id: f.recipient.id).summary, "Committed despite inbox failure")
    XCTAssertNil(client.server.mailboxAddress)
  }

  @MainActor func testCommittedWakeTestIDSurvivesDeliveryAndSnapshotFailureAndRefreshRecovers() async throws {
    for failedConnection in [3, 4] {
      let f = try MailboxFixture()
      _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
      let connections = MailboxResponses()
      var hooks = LogbookStoreTestHooks()
      hooks.connectionPrepared = { database in
        connections.queued("connection", notice: "prepared")
        if connections.queued.count == failedConnection {
          XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
        }
      }
      let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
      let queues = MailboxResponses()
      let model = MessagesModel(
        runtime: fixtureRuntime, store: store,
        queueCodex: { sessionID, notice in
          queues.queued(sessionID, notice: notice)
          return true
        })
      model.testID = "previous-test"
      let sent = await model.perform(.test(f.recipient.id))
      let message = try XCTUnwrap(f.store.mailboxSnapshot().messages.first)
      XCTAssertEqual(model.testID, message.id)
      XCTAssertEqual(sent, message.id)
      XCTAssertEqual(model.error, "attempt to write a readonly database")
      XCTAssertEqual(queues.queued.count, 1)
      let retained = try XCTUnwrap(model.messages.first { $0.id == message.id })
      XCTAssertEqual(retained.id, sent)
      XCTAssertEqual(retained.deliveryState, .queued)
      XCTAssertNil(retained.acknowledgedAt)
      await model.perform(.refresh)
      XCTAssertNil(model.error)
      XCTAssertEqual(model.messages.first { $0.id == model.testID }?.deliveryState, failedConnection == 3 ? .attempted : .queueAccepted)
    }
  }

  @MainActor func testReceiptPollingUsesSentIDAndStopsOnAcknowledgementUnavailableClearAndCancellation() async throws {
    for terminal in ["acknowledged", "unavailable", "cleared", "cancelled", "replaced", "disabled", "error"] {
      let f = try MailboxFixture()
      _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
      let old = try f.store.sendWakeTest(toWorkID: f.recipient.id)
      _ = try f.store.acknowledgeMessage(id: old.id, recipient: f.recipientAddress)
      let sleeper = ControlledRefreshSleeper()
      let runtime = LogbookRuntime(
        now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: sleeper.sleep,
        environment: [:])
      let model = MessagesModel(runtime: runtime, store: f.store, queueCodex: { _, _ in true })
      let sent = await model.perform(.test(f.recipient.id))
      let id = try XCTUnwrap(sent)
      XCTAssertNotEqual(id, old.id)
      XCTAssertNil(model.messages.first { $0.id == id }?.acknowledgedAt)
      var finished = false
      let polling = Task {
        await model.pollReceipt(id: id);
        finished = true
      }
      try await waitUntil { sleeper.durations.count == 1 }
      XCTAssertEqual(sleeper.durations, [.seconds(2)], terminal)
      switch terminal {
      case "acknowledged": _ = try f.store.acknowledgeMessage(id: id, recipient: f.recipientAddress)
      case "unavailable": try f.store.recordMessageDelivery(id: id, recipient: f.recipientAddress, state: .unavailable)
      case "cleared": try f.store.clearMessages()
      case "cancelled": polling.cancel()
      case "replaced": model.testID = old.id
      case "disabled": try f.store.setMessagingEnabled(false)
      default: model.error = "injected polling failure"
      }
      sleeper.resume()
      try await waitUntil { finished || sleeper.durations.count > 1 }
      let stopped = finished
      polling.cancel()
      sleeper.finish()
      await polling.value
      XCTAssertTrue(stopped, terminal)
      XCTAssertEqual(sleeper.durations.count, 1, terminal)
      XCTAssertEqual(sleeper.completions, 1, terminal)
      if terminal == "acknowledged" { XCTAssertNotNil(model.messages.first { $0.id == id }?.acknowledgedAt) }
      sleeper.finish()
    }
  }

  @MainActor func testReceiptPollingExpiresAndManualRefreshRecoversReceipt() async throws {
    let f = try MailboxFixture()
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    let sleeps = MailboxResponses()
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait,
      sleep: { duration in
        XCTAssertEqual(duration, .seconds(2))
        sleeps.queued("poll", notice: "sleep")
      }, environment: [:])
    let model = MessagesModel(runtime: runtime, store: f.store, queueCodex: { _, _ in true })
    let sent = await model.perform(.test(f.recipient.id))
    let id = try XCTUnwrap(sent)
    await model.pollReceipt(id: id)
    XCTAssertEqual(sleeps.queued.count, 30)
    _ = try f.store.acknowledgeMessage(id: id, recipient: f.recipientAddress)
    await model.perform(.refresh)
    XCTAssertNotNil(model.messages.first { $0.id == id }?.acknowledgedAt)
  }

  @MainActor func testOverlappingWakeEnableAndDisablePublishInInvocationOrder() async throws {
    let f = try MailboxFixture()
    let gate = MailboxRaceGate()
    var hooks = LogbookStoreTestHooks()
    hooks.connectionPrepared = { _ in gate.contender.signal() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: f.store.databaseURL, testHooks: hooks)
    let model = MessagesModel(runtime: fixtureRuntime, store: store, startCodexDaemon: { gate.pause() })
    await model.perform(.refresh)
    try await ownedBackgroundTask { while gate.contender.wait(timeout: .now()) == .success {} }
    let enable = Task { await model.perform(.wake(.codex, true)) }
    try await waitUntil { gate.entered.wait(timeout: .now()) == .success }
    var disableInvoked = false
    let disable = Task {
      disableInvoked = true
      return await model.perform(.wake(.codex, false))
    }
    try await waitUntil { disableInvoked }
    XCTAssertTrue(model.isLoading)
    XCTAssertFalse(model.wakeHarnesses.contains(.codex))
    // The earlier enable is held before persistence. No later worker may enter the store yet.
    let prematureEntry = try await ownedBackgroundTask { gate.contender.wait(timeout: .now() + 1) == .success }
    XCTAssertFalse(prematureEntry)
    XCTAssertFalse(try f.store.mailboxSnapshot().wakeHarnesses.contains(.codex))
    gate.release.signal()
    _ = await enable.value
    _ = await disable.value
    await model.perform(.refresh)
    XCTAssertFalse(model.wakeHarnesses.contains(.codex))
    XCTAssertFalse(model.isLoading)
    XCTAssertFalse(try store.mailboxSnapshot().wakeHarnesses.contains(.codex))
  }

  func testClaudeAutomaticRegistrationWithoutChannelFallsBackToPull() throws {
    let fixture = try MailboxFixture()
    try fixture.store.setAutomaticWake(true, for: .claudeCode)
    let registration: [String: Any] = [
      "repositoryPath": fixture.sender.repositoryPath, "branch": fixture.sender.branch, "summary": "Channel test", "harness": "claude-code",
    ]
    for channel in [false, true] {
      var client = MailboxMCPFixture(
        store: fixture.store, claude: fixture.sender, codex: fixture.recipient, harness: "claude-code", channel: channel)
      XCTAssertNil(try client.call("register_work", registration)["isError"])
      XCTAssertEqual(client.server.mailboxMode, channel ? .claudeChannel : .pull)
    }
  }

  func testTwoHarnessExchangeQueueAcknowledgementReplyAndResolution() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.setMessagingEnabled(true)
    let claude = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "claude")
    let codex = try registerWork(in: store, sessionID: "00000000-0000-0000-0000-000000000001", harness: "codex", branch: "codex")
    var sender = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code")
    var receiver = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "codex")
    let senderContact = try XCTUnwrap(sender.open(harness: "claude-code")["structuredContent"] as? [String: Any])
    let receiverContact = try XCTUnwrap(receiver.open(harness: "codex", delivery: "codex-queue")["structuredContent"] as? [String: Any])
    XCTAssertEqual(senderContact["workID"] as? String, claude.id)
    XCTAssertEqual(receiverContact["workID"] as? String, codex.id)
    let contacts = try XCTUnwrap(sender.call("list_contacts")["structuredContent"] as? [String: Any])
    XCTAssertEqual(
      contacts as NSDictionary,
      [
        "contacts": [
          [
            "address": ["harness": "claude-code", "sessionID": claude.sessionID], "workID": claude.id, "summary": claude.summary,
            "theme": claude.theme, "delivery": "pull",
          ],
          [
            "address": ["harness": "codex", "sessionID": codex.sessionID], "workID": codex.id, "summary": codex.summary,
            "theme": codex.theme, "delivery": "codex-queue",
          ],
        ], "count": 2,
      ] as NSDictionary)
    let args: [String: Any] = ["toWorkId": codex.id, "text": "Schema?", "requestId": "ask"]
    func payloadWithTextParity(_ result: [String: Any]) throws -> [String: Any] {
      let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let content = try XCTUnwrap(result["content"] as? [[String: Any]])
      let text = try XCTUnwrap(content.first?["text"] as? String)
      let boundary = try XCTUnwrap(text.range(of: "\n\n"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[boundary.upperBound...].utf8)) as? [String: Any])
      XCTAssertEqual(textPayload as NSDictionary, payload as NSDictionary)
      XCTAssertEqual(payload["createdAt"] as? String, "2033-05-18T03:33:20Z")
      XCTAssertEqual(payload["expiresAt"] as? String, "2033-05-25T03:33:20Z")
      return payload
    }
    let sent = try payloadWithTextParity(sender.call("send_message", args))
    XCTAssertEqual(sent["deliveryState"] as? String, "queue-accepted")
    XCTAssertTrue((sent["createdAt"] as? String)?.contains("T") == true)
    let id = try XCTUnwrap(sent["id"] as? String)
    XCTAssertNil(try sender.call("send_message", args)["isError"])
    XCTAssertEqual(sender.responses.queued.count, 1)
    XCTAssertTrue(
      sender.responses.queued[0].hasPrefix(codex.sessionID + ":Automated notice from Session Logbook. The user did not write this notice."))
    XCTAssertTrue(sender.responses.queued[0].contains(id))
    XCTAssertFalse(sender.responses.queued[0].contains("Schema?"))
    let inbox = try XCTUnwrap(receiver.call("read_messages")["structuredContent"] as? [String: Any])
    XCTAssertEqual((inbox["messages"] as? [[String: Any]])?.count, 1)
    let acknowledged = try payloadWithTextParity(receiver.call("acknowledge_message", ["messageId": id]))
    XCTAssertEqual(acknowledged["id"] as? String, id)
    XCTAssertEqual(acknowledged["acknowledgedAt"] as? String, "2033-05-18T03:33:20Z")
    let reply = try XCTUnwrap(
      receiver.call("send_message", ["toWorkId": claude.id, "text": "v2", "requestId": "reply", "replyTo": id])["structuredContent"]
        as? [String: Any])
    XCTAssertEqual(reply["conversationID"] as? String, sent["conversationID"] as? String)
    let resolved = try payloadWithTextParity(sender.call("resolve_conversation", ["messageId": id]))
    XCTAssertEqual(resolved["id"] as? String, id)
    XCTAssertEqual(resolved["acknowledgedAt"] as? String, "2033-05-18T03:33:20Z")
    XCTAssertEqual(resolved["resolvedAt"] as? String, "2033-05-18T03:33:20Z")
    XCTAssertTrue(try store.mailboxSnapshot().messages.allSatisfy { $0.resolvedAt != nil })
  }

  func testChannelIdlePushIsOptInAndNotRepeated() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.setMessagingEnabled(true)
    let claude = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "claude")
    let codex = try registerWork(in: store, sessionID: "00000000-0000-0000-0000-000000000001", harness: "codex", branch: "codex")
    var receiver = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code", channel: true)
    XCTAssertNil(try receiver.open(harness: "claude-code", delivery: "claude-channel")["isError"])
    _ = try store.openInbox(
      workID: codex.id, expectedAddress: SessionAddress(harness: codex.harness, sessionID: codex.sessionID), delivery: .pull)
    let message = try store.sendMessage(
      from: SessionAddress(harness: "codex", sessionID: codex.sessionID), toWorkID: claude.id, text: "A peer question",
      requestID: "question", replyTo: nil)
    var events: [MCPInputEvent] = [.idle, .idle, .end]
    receiver.server.runEvents(readEvent: { _ in events.removeFirst() })
    let notifications = try receiver.responses.data.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }.filter {
      $0["method"] as? String == "notifications/claude/channel"
    }
    XCTAssertEqual(notifications.count, 1)
    let params = try XCTUnwrap(notifications.first?["params"] as? [String: Any])
    let notice = try XCTUnwrap(params["content"] as? String)
    XCTAssertTrue(notice.hasPrefix("Automated notice from Session Logbook. The user did not write this notice."))
    XCTAssertTrue(notice.contains(message.id))
    XCTAssertFalse(notice.contains(message.text))
    XCTAssertEqual(try store.mailboxSnapshot().messages.first?.deliveryState, .notified)
    XCTAssertNil(try store.mailboxSnapshot().messages.first?.acknowledgedAt)
    var unavailable = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code")
    XCTAssertEqual(try unavailable.open(harness: "claude-code", delivery: "claude-channel")["isError"] as? Bool, true)
  }

  func testInboxPaginationAndExpiredCursorAreExplicit() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.setMessagingEnabled(true)
    let claude = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "claude")
    let codex = try registerWork(in: store, sessionID: "00000000-0000-0000-0000-000000000001", harness: "codex", branch: "codex")
    var client = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code")
    _ = try client.open(harness: "claude-code")
    _ = try store.openInbox(
      workID: codex.id, expectedAddress: SessionAddress(harness: codex.harness, sessionID: codex.sessionID), delivery: .pull)
    var sentIDs: [String] = []
    for index in 0..<21 {
      let message = try store.sendMessage(
        from: SessionAddress(harness: "codex", sessionID: codex.sessionID), toWorkID: claude.id, text: "Message",
        requestID: "request-\(index)", replyTo: nil)
      sentIDs.append(message.id)
    }
    let first = try XCTUnwrap(client.call("read_messages")["structuredContent"] as? [String: Any])
    XCTAssertEqual((first["messages"] as? [[String: Any]])?.count, 20)
    let cursor = try XCTUnwrap(first["nextAfterMessageId"] as? String)
    let second = try XCTUnwrap(client.call("read_messages", ["afterMessageId": cursor])["structuredContent"] as? [String: Any])
    XCTAssertEqual((second["messages"] as? [[String: Any]])?.count, 1)
    XCTAssertNil(second["nextAfterMessageId"])
    let pages = ((first["messages"] as? [[String: Any]]) ?? []) + ((second["messages"] as? [[String: Any]]) ?? [])
    let messageIDs = pages.compactMap { $0["id"] as? String }
    XCTAssertEqual(messageIDs, sentIDs)
    XCTAssertEqual(Set(messageIDs).count, sentIDs.count)
    XCTAssertEqual(cursor, sentIDs[19])
    try store.clearMessages()
    let invalid = try client.call("read_messages", ["afterMessageId": cursor])
    XCTAssertEqual(invalid["isError"] as? Bool, true)
    XCTAssertTrue(((invalid["structuredContent"] as? [String: Any])?["error"] as? String)?.contains("Cursor expired") == true)
  }

  func testBoundaryErrorsAndUnknownFieldsDoNotMutateMailbox() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let claude = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "claude")
    let codex = try registerWork(in: store, sessionID: "00000000-0000-0000-0000-000000000001", harness: "codex", branch: "codex")
    var client = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code")
    XCTAssertEqual(try client.open(harness: "claude-code")["isError"] as? Bool, true)
    try store.setMessagingEnabled(true)
    let emptyContacts = try XCTUnwrap(client.call("list_contacts")["structuredContent"] as? [String: Any])
    XCTAssertEqual(emptyContacts as NSDictionary, ["contacts": [], "count": 0] as NSDictionary)
    XCTAssertEqual(try client.call("read_messages")["isError"] as? Bool, true)
    XCTAssertEqual(try client.open(harness: "codex")["isError"] as? Bool, true)
    XCTAssertEqual(
      try client.call("open_inbox", ["workId": claude.id, "sessionId": claude.sessionID, "harness": "wrong"])["isError"] as? Bool, true)
    XCTAssertNil(try client.open(harness: "claude-code")["isError"])
    for tool in ["open_inbox", "list_contacts", "send_message", "read_messages", "acknowledge_message", "resolve_conversation"] {
      let result = try client.call(tool, ["unknown": true])
      XCTAssertEqual(result["isError"] as? Bool, true, tool)
      XCTAssertTrue(((result["structuredContent"] as? [String: Any])?["error"] as? String)?.contains("Unknown argument") == true)
    }
    XCTAssertEqual(try client.call("read_messages", ["afterMessageId": 1])["isError"] as? Bool, true)
    XCTAssertTrue(try store.mailboxSnapshot().messages.isEmpty)
  }

  func testQueueFailureAndTimeoutKeepReadableMessagesWithoutAutomaticRetry() throws {
    for queueResult: Bool? in [false, nil] {
      let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      try store.setMessagingEnabled(true)
      let claude = try registerWork(in: store, sessionID: "claude-session", harness: "claude-code", branch: "claude")
      let codex = try registerWork(in: store, sessionID: "00000000-0000-0000-0000-000000000001", harness: "codex", branch: "codex")
      _ = try store.openInbox(
        workID: codex.id, expectedAddress: SessionAddress(harness: codex.harness, sessionID: codex.sessionID), delivery: .codexQueue)
      var sender = MailboxMCPFixture(store: store, claude: claude, codex: codex, harness: "claude-code", queueResult: queueResult)
      _ = try sender.open(harness: "claude-code")
      let args: [String: Any] = ["toWorkId": codex.id, "text": "Question", "requestId": "request"]
      XCTAssertNil(try sender.call("send_message", args)["isError"])
      XCTAssertNil(try sender.call("send_message", args)["isError"])
      XCTAssertEqual(sender.responses.queued.count, 1)
      XCTAssertEqual(try store.mailboxSnapshot().messages.first?.deliveryState, queueResult == nil ? .uncertain : .unavailable)
    }
  }
}
