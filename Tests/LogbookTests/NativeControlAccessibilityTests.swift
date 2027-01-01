import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

private struct NativeControlDiscovery: WorkDiscovering {
  var items: [DiscoveredWork] = []
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: items) }
}

private struct NativeControlHarnessDiscovery: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

@MainActor enum NativeAccessibilityMode {
  private static let attribute = "AXEnhancedUserInterface"

  // AppKit exposes this process-local mode through its legacy accessibility attribute API.
  static func value(in application: NSApplication) -> NSNumber? {
    application.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: attribute)?.takeUnretainedValue() as? NSNumber
  }

  static func set(_ value: NSNumber, in application: NSApplication) {
    application.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: value, with: attribute)
  }
}

@MainActor private final class NativeControlHost {
  /// Apart from the window, to reach what the Activity tab keeps in the preferences.
  let content: ActivityView
  let panel: OffscreenPanel
  private(set) var view: NSView?
  private let priorAccessibilityMode: NSNumber
  private var isClosed = false

  init(model: LogbookModel, defaults: UserDefaults, ambient: UserDefaults? = nil, hostedContent: AnyView? = nil, width: CGFloat = 1200)
    throws
  {
    let application = NSApplication.shared
    priorAccessibilityMode = try XCTUnwrap(NativeAccessibilityMode.value(in: application))
    application.finishLaunching()
    // The hosted SwiftUI scroll tree needs AppKit's enhanced AX mode, not only the SwiftUI environment value.
    NativeAccessibilityMode.set(true, in: application)
    content = activityView(model: model, preferences: defaults)
    let root = (hostedContent ?? AnyView(activityWindow(model: model, preferences: defaults))).frame(width: width, height: 900).environment(
      \.accessibilityEnabled, true)
    let content: NSView
    if let ambient { content = NSHostingView(rootView: root.defaultAppStorage(ambient)) } else { content = NSHostingView(rootView: root) }
    view = content
    panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: width, height: 900)), styleMask: [.titled, .resizable],
      backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.contentView = content
    panel.orderFrontRegardless()
    XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    panel.alphaValue = 1
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    panel.contentView = nil
    panel.close()
    view = nil
    NativeAccessibilityMode.set(priorAccessibilityMode, in: NSApplication.shared)
  }
}

@MainActor private final class NeverOrderedCleanupHost {
  let panel: OffscreenPanel
  private let app: NSApplication
  private let previousMode: NSNumber
  private let originallyVisible: Set<ObjectIdentifier>

  init(model: LogbookModel, defaults: UserDefaults) throws {
    let app = NSApplication.shared
    self.app = app
    previousMode = try XCTUnwrap(NativeAccessibilityMode.value(in: app))
    XCTAssertEqual(app.activationPolicy(), .prohibited)
    originallyVisible = Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init))
    NativeAccessibilityMode.set(true, in: app)
    let view = NSHostingView(
      rootView: activityWindow(model: model, preferences: defaults).frame(width: 1200, height: 900).environment(
        \.accessibilityEnabled, true))
    panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 1200, height: 900)), styleMask: [.titled, .resizable],
      backing: .buffered, defer: true)
    panel.contentView = view
  }

  func assertStayedUnshown() {
    XCTAssertFalse(panel.isVisible)
    XCTAssertEqual(Set(app.windows.filter(\.isVisible).map(ObjectIdentifier.init)), originallyVisible)
    XCTAssertEqual(app.activationPolicy(), .prohibited)
    XCTAssertFalse(app.isActive)
  }

  func close() {
    panel.contentView = nil
    panel.close()
    NativeAccessibilityMode.set(previousMode, in: app)
  }
}

@MainActor @Observable private final class HostedMenuCommands {
  var commands: [ThemeMaintenanceCommand] = []
  var revision = 0
}

private struct HostedMenuUpdates: View {
  let state: HostedMenuCommands
  var body: some View { ThemeMaintenanceMenu(identifier: "menu-update-\(state.revision)", commands: state.commands) }
}

@MainActor final class NativeControlAccessibilityTests: XCTestCase {
  func testRenderedWakeSettingsRefreshShowsSelectedReceipt() async throws {
    let f = try MailboxFixture()
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    let sleeper = ControlledRefreshSleeper()
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: sleeper.sleep, environment: [:])
    let messages = MessagesModel(runtime: runtime, store: f.store, queueCodex: { _, _ in true })
    let old = try f.store.sendWakeTest(toWorkID: f.recipient.id)
    _ = try f.store.acknowledgeMessage(id: old.id, recipient: f.recipientAddress)
    let sent = await messages.perform(.test(f.recipient.id))
    let id = try XCTUnwrap(sent)
    let logbook = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: logbook, defaults: defaults, hostedContent: AnyView(WakeSettingsView(model: messages)))
    defer {
      host.close();
      sleeper.finish()
    }
    let view = try XCTUnwrap(host.view)
    func hasText(_ text: String) -> Bool {
      elements(host.panel).contains { element in
        [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)].contains {
          stringValue(element, $0)?.contains(text) == true
        }
      }
    }
    try await waitUntil { hasText("Awaiting recipient acknowledgement") && !messages.isLoading }
    XCTAssertFalse(hasText("Acknowledged at"))
    _ = try f.store.acknowledgeMessage(id: id, recipient: f.recipientAddress)
    press(try await button("wake.refresh", in: host.panel, host: view))
    try await waitUntil { hasText("Acknowledged at") && !messages.isLoading }
    XCTAssertEqual(messages.testID, id)
  }

  func testHostedMessagesNavigateRetainSelectionAndFollowDesktopSend() async throws {
    let f = try MailboxFixture()
    let first = try f.send(requestID: "first", text: "First question")
    let second = try f.send(requestID: "second", text: "Independent question")
    let reply = try f.store.sendMessage(
      from: f.recipientAddress, toWorkID: f.sender.id, text: "First answer", requestID: "answer", replyTo: first.id)
    let model = MessagesModel(runtime: fixtureRuntime, store: f.store)
    model.error = "Initial refresh"
    let logbook = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("navigation").path))
    let host = try NativeControlHost(model: logbook, defaults: defaults, hostedContent: AnyView(MessagesView(model: model)))
    defer { host.close() }
    try await waitUntil { model.error == nil && !model.isLoading }
    func bodies() -> [String] {
      self.elements(host.panel).compactMap { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) }.filter {
        $0.hasPrefix("messaging.body.")
      }
    }
    try await waitUntil { bodies() == ["messaging.body.\(first.id)", "messaging.body.\(reply.id)"] }
    let table = try XCTUnwrap(elements(host.panel).compactMap { $0 as? NSTableView }.first)
    table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    try await waitUntil { bodies() == ["messaging.body.\(second.id)"] }
    _ = try f.store.sendMessage(
      from: f.recipientAddress, toWorkID: f.sender.id, text: "New first answer", requestID: "answer-2", replyTo: first.id)
    _ = try f.send(requestID: "new-arrival", text: "A newly arrived conversation")
    await model.perform(.refresh)
    try await waitUntil { bodies() == ["messaging.body.\(second.id)"] }
    _ = try f.store.openInbox(workID: f.recipient.id, expectedAddress: f.recipientAddress, delivery: .codexQueue)
    let sentConversationIDBeforeWakeTest = model.sentConversationID
    let wakeTest = await model.perform(.test(f.recipient.id))
    let wakeTestID = try XCTUnwrap(wakeTest)
    XCTAssertEqual(model.sentConversationID, sentConversationIDBeforeWakeTest)
    XCTAssertEqual(model.testID, wakeTestID)
    XCTAssertTrue(model.messages.contains { $0.id == wakeTestID })
    try await waitUntil { bodies() == ["messaging.body.\(second.id)"] }
    let contact = try XCTUnwrap(model.contacts.first { $0.workID == f.recipient.id })
    let sentID = await model.perform(.send(contact, "Desktop question", "desktop-navigation"))
    let sent = try XCTUnwrap(sentID)
    try await waitUntil { bodies() == ["messaging.body.\(sent)"] }
    model.messages.removeAll { $0.id == sent }
    try await waitUntil {
      !bodies().isEmpty && !bodies().contains("messaging.body.\(sent)") && !bodies().contains("messaging.body.\(second.id)")
    }
  }

  func testHostedMessageIdentitiesAndReceiptPrecedence() async throws {
    let f = try MailboxFixture()
    _ = try f.store.update(id: f.recipient.id, sessionTitle: "Contact title")
    let original = try f.send()
    let model = MessagesModel(runtime: fixtureRuntime, store: f.store)
    model.error = "Initial refresh"
    let logbook = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("presentation").path))
    let discovered = SessionAddress(harness: "claude-code", sessionID: "discovered-session")
    let fallback = SessionAddress(harness: "grok", sessionID: "fallback-session")
    let host = try NativeControlHost(
      model: logbook, defaults: defaults,
      hostedContent: AnyView(
        MessagesView(model: model).environment(\.logbookSessionTitle, { $0.key == discovered.key ? "Discovered title" : nil })))
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    try await waitUntil { model.error == nil && !model.isLoading }
    func rendered(_ identifier: String) async throws -> String? {
      let text = try await self.element(identifier, role: "AXStaticText", in: host.panel, host: view)
      return self.stringValue(text, #selector(NSAccessibilityProtocol.accessibilityValue))
        ?? self.stringValue(text, #selector(NSAccessibilityProtocol.accessibilityLabel))
    }
    for (sender, recipient, title) in [
      (SessionAddress.desktopUser, f.recipientAddress, "Contact title"), (discovered, SessionAddress.desktopUser, "Discovered title"),
      (SessionAddress(harness: "logbook", sessionID: "mcp-wake-test"), fallback, "Wake-up test ↔ Grok Build · -session"),
      (f.recipientAddress, discovered, "Contact title ↔ Discovered title"),
    ] {
      let message = SessionMessage(
        id: original.id, conversationID: original.conversationID, requestID: original.requestID, sender: sender, recipient: recipient,
        workID: original.workID, text: original.text, replyTo: nil, createdAt: original.createdAt, expiresAt: original.expiresAt,
        deliveryState: .queued)
      model.messages = [message]
      try await waitUntil {
        self.elements(host.panel).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "messaging.title"
            && (self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == title
              || self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == title)
        }
      }
      let actualTitle = try await rendered("messaging.title")
      XCTAssertEqual(actualTitle, title)
      if sender.key == SessionAddress.desktopUser.key {
        XCTAssertTrue(
          elements(host.panel).contains {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "You"
              || self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "You"
          })
      }
    }
    let states: [(MessageDeliveryState, String)] = [
      (.queued, "Queued"), (.attempted, "Delivery attempted"), (.notified, "Session notified"), (.queueAccepted, "Wake request accepted"),
      (.unavailable, "Wake-up unavailable"), (.uncertain, "Delivery unconfirmed"),
    ]
    for (state, expected) in states {
      var message = original
      message.deliveryState = state
      model.messages = [message]
      try await waitUntil {
        self.elements(host.panel).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "messaging.receipt.\(original.id)"
            && self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == expected
        }
      }
      let actualReceipt = try await rendered("messaging.receipt.\(original.id)")
      XCTAssertEqual(actualReceipt, expected)
    }
    var acknowledged = original
    acknowledged.deliveryState = .uncertain
    acknowledged.acknowledgedAt = original.createdAt
    model.messages = [acknowledged]
    try await waitUntil {
      self.elements(host.panel).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "Acknowledged" }
    }
    acknowledged.resolvedAt = original.createdAt
    model.messages = [acknowledged]
    try await waitUntil {
      self.elements(host.panel).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "Resolved" }
    }
  }

  func testRenderedMessagesEnableClearCancelConfirmAndEffectiveRemovalDisplay() async throws {
    let fixture = try MailboxFixture()
    try fixture.store.setMessagingEnabled(false)
    let claims = try mailboxFixtureBytes([fixture.store.item(id: fixture.sender.id), fixture.store.item(id: fixture.recipient.id)])
    let model = MessagesModel(runtime: fixtureRuntime, store: fixture.store)
    model.error = "Waiting for initial refresh"
    let logbook = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    var appearances = 0
    var disappearances = 0
    let hosted = MessagesView(model: model).onAppear { appearances += 1 }.onDisappear { disappearances += 1 }
    let host = try NativeControlHost(model: logbook, defaults: defaults, hostedContent: AnyView(hosted))
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    try await waitUntil { model.error == nil && !model.isLoading }
    let toggle = try await element("messaging.enabled", role: "AXCheckBox", in: host.panel, host: view)
    press(toggle)
    try await waitUntil { model.enabled && !model.isLoading }
    XCTAssertTrue(try fixture.store.mailboxSnapshot().enabled)
    _ = try fixture.store.openInbox(workID: fixture.sender.id, expectedAddress: fixture.senderAddress, delivery: .pull)
    _ = try fixture.store.openInbox(workID: fixture.recipient.id, expectedAddress: fixture.recipientAddress, delivery: .pull)
    let message = try fixture.send()
    let resolved = try fixture.store.resolveConversation(messageID: message.id, participant: fixture.senderAddress)
    await model.perform(.refresh)
    let expected = "Expires \(resolved.removalDeadline.formatted(date: .abbreviated, time: .shortened))"
    let incorrect = "Expires \(resolved.expiresAt.formatted(date: .abbreviated, time: .shortened))"
    func renderedTextContains(_ text: String) -> Bool {
      elements(host.panel).contains { element in
        [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)].contains {
          stringValue(element, $0)?.contains(text) == true
        }
      }
    }
    try await waitUntil { renderedTextContains(expected) }
    XCTAssertFalse(renderedTextContains(incorrect))
    press(try await button("messaging.clear", in: host.panel, host: view))
    let cancel = try await dialogButton("Cancel")
    XCTAssertEqual(try fixture.store.mailboxSnapshot().messages.map(\.id), [message.id])
    press(cancel)
    try await waitUntil {
      !model.isLoading
        && !NSApplication.shared.windows.filter(\.isVisible).flatMap(self.elements).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Cancel"
            && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
        }
    }
    XCTAssertEqual(try fixture.store.mailboxSnapshot().messages.map(\.id), [message.id])
    press(try await button("messaging.clear", in: host.panel, host: view))
    press(try await dialogButton("Clear Messages"))
    try await waitUntil { model.messages.isEmpty && !model.isLoading }
    XCTAssertTrue(try fixture.store.mailboxSnapshot().messages.isEmpty)
    XCTAssertEqual(appearances, 1)
    host.panel.contentView = nil
    try await waitUntil { disappearances == 1 }
    let later = try fixture.send(requestID: "after-clear")
    host.panel.contentView = view
    try await waitUntil { appearances == 2 && model.messages.map(\.id) == [later.id] && !model.isLoading }
    XCTAssertEqual(try fixture.store.mailboxSnapshot().messages.map(\.id), [later.id])
    XCTAssertEqual(
      try mailboxFixtureBytes([fixture.store.item(id: fixture.sender.id), fixture.store.item(id: fixture.recipient.id)]), claims)
    await logbook.cancelActions()
  }

  func testHostedGrokIntegrationRowDisclosesTrustAndRunsInstallAndRepairWithCodexControl() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "GrokTrustRow")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    for (harness, status, title) in [
      (HarnessKind.grok, HarnessIntegrationStatus.notInstalled, "Install & Trust"),
      (.grok, .repairNeeded(version: "0.1.0"), "Repair & Trust"), (.codex, .notInstalled, "Install"),
    ] {
      var presses = 0
      let row = AnyView(IntegrationRow(harness: harness, status: status) { presses += 1 })
      let host = try NativeControlHost(model: model, defaults: defaults, hostedContent: row)
      do {
        let view = try XCTUnwrap(host.view)
        view.layoutSubtreeIfNeeded()
        host.panel.displayIfNeeded()
        try await waitUntil {
          self.elements(host.panel).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == title }
        }
        let labels = elements(host.panel).flatMap { element in
          [
            stringValue(element, #selector(NSAccessibilityProtocol.accessibilityLabel)),
            stringValue(element, #selector(NSAccessibilityProtocol.accessibilityValue)),
          ].compactMap { $0 }
        }
        XCTAssertEqual(labels.contains("Installation trusts the bundled MCP connection and activity hook in Grok."), harness == .grok)
        let action = try XCTUnwrap(
          elements(host.panel).first {
            stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == title
              && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
          })
        press(action)
        try await waitUntil { presses == 1 }
      } catch {
        host.close()
        await model.cancelActions()
        throw error
      }
      host.close()
    }
    await model.cancelActions()
  }

  func testHostedOnboardingAndSettingsDiscloseLocalGrokProcessingAndRetainedActivity() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "IntegrationPrivacy")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let runner = StubCommandRunner { _ in
      XCTFail("Privacy fixture must not invoke a harness")
      return CommandResult(status: 1, standardOutput: Data(), standardError: Data())
    }
    let integrations = HarnessIntegrationModel(
      service: HarnessIntegrationService(
        resourcesURL: fixture.directory, stagingURL: fixture.directory.appendingPathComponent("stage"),
        mcpExecutableURL: fixture.directory.appendingPathComponent("mcp"), bundledVersion: "0.1.0", environment: [:], runner: runner,
        fileManager: NoExecutableFileManager()))
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    for content in [
      AnyView(HarnessOnboardingView(model: integrations, finish: {})), AnyView(IntegrationsSettingsView(model: integrations)),
    ] {
      let host = try NativeControlHost(model: model, defaults: defaults, hostedContent: content)
      do {
        try XCTUnwrap(host.view).layoutSubtreeIfNeeded()
        host.panel.displayIfNeeded()
        try await waitUntil { HarnessKind.allCases.allSatisfy { integrations.status(for: $0) == .harnessNotFound } }
        let labels = elements(host.panel).flatMap { element in
          [
            stringValue(element, #selector(NSAccessibilityProtocol.accessibilityLabel)),
            stringValue(element, #selector(NSAccessibilityProtocol.accessibilityValue)),
          ].compactMap { $0 }
        }
        XCTAssertTrue(
          labels.contains(
            "Activity hooks retain only session identity and local activity. Grok’s full event is processed locally; other fields are ignored."
          ))
        XCTAssertFalse(labels.contains("Local activity only — no prompts or code"))
      } catch {
        host.close()
        await model.cancelActions()
        throw error
      }
      host.close()
    }
    XCTAssertTrue(runner.calls.isEmpty)
    await model.cancelActions()
  }

  func testHostedAccessibilityModeEnablesRestoresAndIgnoresRepeatedClose() async throws {
    let application = NSApplication.shared
    let original = try XCTUnwrap(NativeAccessibilityMode.value(in: application))
    defer { NativeAccessibilityMode.set(original, in: application) }
    let fixture = try NativeOwnershipFixture(prefix: "HostedAccessibilityMode")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try registerWork(in: store, repositoryPath: fixture.directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    for initial in [false, true] {
      NativeAccessibilityMode.set(NSNumber(value: initial), in: application)
      let first = try NativeControlHost(model: model, defaults: defaults)
      XCTAssertEqual(NativeAccessibilityMode.value(in: application), true)
      first.close()
      XCTAssertEqual(NativeAccessibilityMode.value(in: application), NSNumber(value: initial))
      let second = try NativeControlHost(model: model, defaults: defaults)
      first.close()
      XCTAssertEqual(NativeAccessibilityMode.value(in: application), true)
      second.close()
      XCTAssertEqual(NativeAccessibilityMode.value(in: application), NSNumber(value: initial))
    }
    await model.cancelActions()
  }

  func testHostedRefreshUsesInjectedSleeperResumesAndCancels() async throws { try await hostedRefresh(afterClose: {}) }

  func testHostedRefreshSettlesBeforeReadinessErrorOrCancellationEscapes() async {
    for cancel in [false, true] {
      let owner = Task {
        try await hostedRefresh {
          if cancel {
            withUnsafeCurrentTask { $0?.cancel() }
            try await waitUntil { false }
          }
          throw LogbookError.invalid("Injected hosted readiness failure")
        }
      }
      let result = await owner.result
      owner.cancel()
      if case .failure(let error) = result {
        if cancel {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error.localizedDescription, "Injected hosted readiness failure")
        }
      } else {
        XCTFail("Readiness failure must escape after cleanup")
      }
    }
  }

  private func hostedRefresh(afterClose: @MainActor () async throws -> Void) async throws {
    let fixture = try NativeOwnershipFixture(prefix: "HostedRefresh")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let sleeper = ControlledRefreshSleeper()
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: sleeper.sleep,
      environment: fixtureRuntime.environment)
    let model = LogbookModel(
      runtime: runtime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults)
    var pendingError: Error?
    do {
      try await waitUntil { sleeper.durations.count == 1 }
      XCTAssertEqual(sleeper.durations, [.seconds(2)])
      XCTAssertEqual(sleeper.completions, 0)
      let claim = try registerWork(in: store, repositoryPath: fixture.directory.path)
      XCTAssertFalse(model.items.contains { $0.id == claim.id })
      sleeper.resume()
      try await waitUntil { sleeper.durations.count == 2 }
      XCTAssertEqual(sleeper.durations, [.seconds(2), .seconds(2)])
      XCTAssertEqual(sleeper.completions, 1)
      XCTAssertTrue(model.items.contains { $0.id == claim.id })
    } catch { pendingError = error }
    host.close()
    do {
      try await afterClose()
      try await waitUntil { sleeper.completions == sleeper.durations.count }
    } catch { if pendingError == nil { pendingError = error } }
    sleeper.finish()
    await model.cancelActions()
    let settlement = Task { try await waitUntil { sleeper.completions == sleeper.durations.count } }
    let settlementResult = await settlement.result
    settlement.cancel()
    if case .failure(let error) = settlementResult, pendingError == nil { pendingError = error }
    XCTAssertEqual(sleeper.completions, 2)
    if let pendingError { throw pendingError }
  }

  func testHostedSortPreferencesReadWriteAndReconstructFromExplicitStore() async throws {
    try await hostedSortPreferences(useAmbientTrap: false)
  }

  func testHostedSortPreferencesIgnoreDifferentOwnedAmbientStore() async throws { try await hostedSortPreferences(useAmbientTrap: true) }

  private func hostedSortPreferences(useAmbientTrap: Bool) async throws {
    let fixture = try NativeOwnershipFixture(prefix: "HostedPreferences")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try registerWork(in: store, repositoryPath: fixture.directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    // This different owned suite catches omitted explicit stores without reading the user's preferences.
    let trap = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("ambient-trap").path))
    for (prefix, criterion) in [("theme", "name"), ("repository", "name"), ("session", "harness")] {
      defaults.set(criterion, forKey: "\(prefix)SortCriterion")
      defaults.set("ascending", forKey: "\(prefix)SortDirection")
      trap.set("activity", forKey: "\(prefix)SortCriterion")
      trap.set("descending", forKey: "\(prefix)SortDirection")
    }
    for reconstructed in [false, true] {
      let ambient = useAmbientTrap ? trap : nil
      let host = try NativeControlHost(model: model, defaults: defaults, ambient: ambient)
      var pendingError: Error?
      do {
        for (lens, prefix, initial) in [
          (WorkspaceLens.themes, "theme", "Name, A to Z"), (.repositories, "repository", "Name, A to Z"),
          (.sessions, "session", "Harness, A to Z"),
        ] {
          model.selectedLens = lens
          func hasHelp(_ suffix: String) -> Bool {
            self.elements(host.panel).contains {
              self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityHelp)) == "Sort \(lens.rawValue) by \(suffix)"
            }
          }
          try await waitUntil { hasHelp(reconstructed ? "Work Items, Fewest First" : initial) }
          if !reconstructed {
            guard hasHelp(initial) else { throw LogbookError.invalid("Explicit sort store was not rendered") }
            // A view notices changes from its first turn of the run loop on, and what it shows can be read before that.
            try await Task.sleep(for: .milliseconds(20))
            func storage<Value>(_ name: String, as _: Value.Type) throws -> AppStorage<Value> {
              try XCTUnwrap(Mirror(reflecting: host.content).children.first { $0.label == name }?.value as? AppStorage<Value>)
            }
            switch lens {
            case .themes: try storage("_themeSortCriterion", as: ThemeSortCriterion.self).wrappedValue = .workItems
            case .repositories: try storage("_repositorySortCriterion", as: RepositorySortCriterion.self).wrappedValue = .workItems
            case .sessions: try storage("_sessionSortCriterion", as: SessionSortCriterion.self).wrappedValue = .workItems
            }
            try await waitUntil { defaults.string(forKey: "\(prefix)SortCriterion") == "workItems" && hasHelp("Work Items, Most First") }
            try storage("_\(prefix)SortDirection", as: SortDirection.self).wrappedValue = .ascending
            try await waitUntil { defaults.string(forKey: "\(prefix)SortDirection") == "ascending" && hasHelp("Work Items, Fewest First") }
          }
          XCTAssertEqual(defaults.string(forKey: "\(prefix)SortCriterion"), "workItems")
          XCTAssertEqual(defaults.string(forKey: "\(prefix)SortDirection"), "ascending")
          XCTAssertEqual(trap.string(forKey: "\(prefix)SortCriterion"), "activity")
          XCTAssertEqual(trap.string(forKey: "\(prefix)SortDirection"), "descending")
        }
      } catch { pendingError = error }
      host.close()
      await model.cancelActions()
      if let pendingError { throw pendingError }
    }
  }

  func testRelativeTimeBoundariesAndAlternatingCachedUnits() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    func expected(_ elapsed: TimeInterval, units: NSCalendar.Unit) throws -> String {
      let formatter = DateComponentsFormatter()
      formatter.calendar = .autoupdatingCurrent
      formatter.unitsStyle = .abbreviated
      formatter.maximumUnitCount = 2
      formatter.zeroFormattingBehavior = .dropAll
      formatter.allowedUnits = units
      return try XCTUnwrap(formatter.string(from: elapsed))
    }
    // Interleave unit families, then revisit each boundary to expose shared formatter configuration.
    let cases: [(TimeInterval, NSCalendar.Unit?)] = [
      (59, nil), (60, [.minute]), (3_599, [.minute]), (3_600, [.hour, .minute]), (86_399, [.hour, .minute]), (86_400, [.day, .hour]),
      (120, [.minute]), (90_000, [.day, .hour]), (3_660, [.hour, .minute]), (60, [.minute]), (86_400, [.day, .hour]),
      (3_600, [.hour, .minute]), (-60, nil),
    ]
    for (elapsed, units) in cases {
      let actual = now.addingTimeInterval(-elapsed).calmRelativeDescription(relativeTo: now)
      XCTAssertEqual(actual, try units.map { try expected(elapsed, units: $0) } ?? "Just now", "Elapsed \(elapsed)")
    }
  }

  func testHostedThemeMenuRetainsNativeItemsAndRefreshesCallbacksBeforeTitleReuse() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "MenuUpdates")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let state = HostedMenuCommands()
    var calls: [String] = []
    state.commands = [
      ThemeMaintenanceCommand(title: "Clean Up…", action: { calls.append("old cleanup") }),
      ThemeMaintenanceCommand(title: "Archive Theme…", action: { calls.append("old archive") }),
    ]
    let host = try NativeControlHost(model: model, defaults: defaults, hostedContent: AnyView(HostedMenuUpdates(state: state)))
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    func popup(_ revision: Int) async throws -> NSPopUpButton {
      _ = try await element("menu-update-\(revision)", role: "AXPopUpButton", in: host.panel, host: view)
      return try XCTUnwrap(
        elements(host.panel).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityIdentifier() == "menu-update-\(revision)" })
    }
    let originalControl = try await popup(0)
    let originalMenu = try XCTUnwrap(originalControl.menu)
    let originalItems = originalMenu.items
    state.commands = [
      ThemeMaintenanceCommand(title: "Clean Up…", action: { calls.append("current cleanup") }),
      ThemeMaintenanceCommand(title: "Archive Theme…", action: { calls.append("current archive") }),
    ]
    state.revision = 1
    let updatedControl = try await popup(1)
    XCTAssertTrue(updatedControl === originalControl)
    XCTAssertTrue(updatedControl.menu === originalMenu, "Identical titles must retain the native menu")
    XCTAssertEqual(originalItems.count, updatedControl.menu?.items.count)
    for (original, updated) in zip(originalItems, try XCTUnwrap(updatedControl.menu).items) {
      XCTAssertTrue(original === updated, "Identical titles must retain native item identity")
    }
    for index in originalItems.indices where !originalItems[index].title.isEmpty && !originalItems[index].isSeparatorItem {
      originalMenu.performActionForItem(at: index)
    }
    XCTAssertEqual(calls, ["current cleanup", "current archive"], "Retained native items must invoke only replacement callbacks")
    state.commands = [
      ThemeMaintenanceCommand(title: "Clean Up…", action: { calls.append("latest cleanup") }),
      ThemeMaintenanceCommand(title: "Restore Theme", action: { calls.append("restore") }),
    ]
    state.revision = 2
    let changedControl = try await popup(2)
    XCTAssertTrue(changedControl === originalControl)
    let changedMenu = try XCTUnwrap(changedControl.menu)
    XCTAssertFalse(changedMenu === originalMenu)
    XCTAssertEqual(changedMenu.items.filter { !$0.isSeparatorItem && !$0.title.isEmpty }.map(\.title), ["Clean Up…", "Restore Theme"])
    for index in changedMenu.items.indices where !changedMenu.items[index].title.isEmpty && !changedMenu.items[index].isSeparatorItem {
      changedMenu.performActionForItem(at: index)
    }
    XCTAssertEqual(calls, ["current cleanup", "current archive", "latest cleanup", "restore"])
  }

  func testScrollingPastUnevenThemeCardsKeepsTheDocumentHeightStable() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ThemeScroll")
    defer { fixture.clean() }
    let clock = TestDateProvider(fixtureRuntime.now())
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ clock() }), databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    for index in 0..<24 {
      clock.set(fixtureRuntime.now().addingTimeInterval(-Double(index)))
      let theme = index < 12 ? "Small group \(index)" : "Tall group"
      _ = try registerWork(
        in: store, sessionID: "session-\(index)", theme: theme, repositoryPath: index < 12 ? "/work/Repo" : "/work/TallRepo",
        branch: "branch-\(index)", summary: "Claimed work \(index)",
        pullRequestURL: index == 23 ? "https://github.com/example/repo/pull/23" : nil)
    }
    let workspace = try store.addWorkspace(path: fixture.directory.path)
    let discoveries = (0..<36).map { index in
      let repository = index < 12 ? "small-\(index)" : "tall"
      return DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: fixture.directory.appendingPathComponent(repository).path, repositoryName: repository,
        branch: "discovery-\(index)", lastCommitSubject: "Unclaimed branch \(index)")
    }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(items: discoveries),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    XCTAssertEqual(model.visibleDiscoveries, discoveries)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    defaults.set("name", forKey: "themeSortCriterion")
    defaults.set("ascending", forKey: "themeSortDirection")
    let host = try NativeControlHost(model: model, defaults: defaults)
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    _ = try await button("theme-Small group 0", in: host.panel, host: view)
    let scrollView = try XCTUnwrap(
      elements(host.panel).compactMap { $0 as? NSScrollView }.first { ($0.documentView?.bounds.height ?? 0) > 2 * view.bounds.height })
    let document = try XCTUnwrap(scrollView.documentView)
    let initialHeight = document.bounds.height
    let page = scrollView.documentVisibleRect.height
    func hasVisibleRow(_ value: String) -> Bool {
      let viewport = host.panel.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
      return elements(host.panel).contains {
        stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == value && accessibilityFrame(of: $0).intersects(viewport)
      }
    }
    func hasDiscoveryRows() -> Bool {
      elements(host.panel).contains {
        stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue))?.hasPrefix("Unclaimed branch ") == true
      }
    }
    XCTAssertFalse(hasDiscoveryRows())
    func hasTallHeader() -> Bool {
      elements(host.panel).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "theme-Tall group" }
    }
    func hasContent(_ value: String) -> Bool {
      elements(host.panel).contains {
        stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == value
          || stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == value
      }
    }
    let themeTargets = ["theme-Tall group", "Claimed work 20", "TallRepo", "PULL REQUESTS", "tall"]
    for target in themeTargets { XCTAssertFalse(hasContent(target), "Initially offscreen: \(target)") }
    var reachedThemeTargets: Set<String> = []
    for destination in stride(from: CGFloat(0), through: initialHeight - page, by: page / 2) {
      scrollView.contentView.scroll(to: NSPoint(x: 0, y: destination))
      scrollView.reflectScrolledClipView(scrollView.contentView)
      try await Task.sleep(for: .milliseconds(20))
      reachedThemeTargets.formUnion(themeTargets.filter(hasContent))
    }
    XCTAssertEqual(reachedThemeTargets, Set(themeTargets), "Every representative header, subsection and claimed row materializes")
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
    try await waitUntil { themeTargets.allSatisfy { !hasContent($0) } }
    for fraction in [0.5, 1.0, 0.5, 0.0] {
      let destination = (initialHeight - page) * fraction
      scrollView.contentView.scroll(to: NSPoint(x: 0, y: destination))
      scrollView.reflectScrolledClipView(scrollView.contentView)
      await Task.yield()
      view.layoutSubtreeIfNeeded()
      if fraction == 1 { try await waitUntil { hasVisibleRow("Unclaimed branch 35") } }
      if fraction == 0.5 { try await waitUntil { hasVisibleRow("Claimed work 20") } }
      if fraction == 0 { try await waitUntil { !hasDiscoveryRows() && !hasTallHeader() && hasVisibleRow("Claimed work 0") } }
      XCTAssertEqual(document.bounds.height, initialHeight, accuracy: 1)
      XCTAssertEqual(scrollView.documentVisibleRect.minY, destination, accuracy: 1)
    }
    for lens in [WorkspaceLens.repositories, .sessions] {
      model.selectedLens = lens
      try await waitUntil { document.bounds.height != initialHeight }
      try await Task.sleep(for: .milliseconds(200))
      let height = document.bounds.height
      let visibleHeight = scrollView.documentVisibleRect.height
      func scroll(_ destination: CGFloat) async {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: destination))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        await Task.yield()
        view.layoutSubtreeIfNeeded()
      }
      await scroll(0)
      try await waitUntil { hasVisibleRow("Claimed work 0") }
      let session = try XCTUnwrap(model.sessionGroups.first { $0.items.contains { $0.sessionID == "session-23" } })
      let targets =
        lens == .repositories
        ? ["repository-/work/TallRepo", "PULL REQUESTS", "Claimed work 20"] : ["session-\(session.id)", "tall", "Claimed work 20"]
      for target in targets { XCTAssertFalse(hasContent(target), "Initially offscreen in \(lens): \(target)") }
      var reached: Set<String> = []
      var sawInterior = false
      for destination in stride(from: CGFloat(0), through: height - visibleHeight, by: visibleHeight / 2) {
        await scroll(destination)
        try await Task.sleep(for: .milliseconds(20))
        if hasVisibleRow("Claimed work 12") { sawInterior = true }
        reached.formUnion(targets.filter(hasContent))
        XCTAssertEqual(document.bounds.height, height, accuracy: 1)
      }
      XCTAssertTrue(sawInterior, "Specific interior claim remains reachable in \(lens)")
      XCTAssertEqual(reached, Set(targets), "Offscreen controls materialize in \(lens)")
      await scroll(height - visibleHeight)
      try await waitUntil { hasVisibleRow("Unclaimed branch 35") }
      XCTAssertEqual(document.bounds.height, height, accuracy: 1)
      await scroll(0)
      try await waitUntil { hasVisibleRow("Claimed work 0") && targets.allSatisfy { !hasContent($0) } }
      XCTAssertEqual(document.bounds.height, height, accuracy: 1)
      XCTAssertEqual(scrollView.documentVisibleRect.minY, 0, accuracy: 1)
    }
  }

  func testViewportPolicyRetainsDistantControlsForAssistiveNavigation() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ViewportPolicy")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    for (voiceOver, switchControl) in [(false, false), (true, false), (false, true)] {
      let content = AnyView(
        ScrollView {
          WorkViewportContent(count: 100, rowHeight: 96, voiceOver: voiceOver, switchControl: switchControl) { range in
            VStack(spacing: 0) {
              ForEach(range, id: \.self) { index in
                Button("Header and row \(index)") {}.accessibilityIdentifier("policy-\(index)").frame(height: 96)
              }
            }
          }
        })
      let host = try NativeControlHost(model: model, defaults: defaults, hostedContent: content)
      defer { host.close() }
      _ = try await button("policy-0", in: host.panel, host: XCTUnwrap(host.view))
      let hasDistantControl = {
        self.elements(host.panel).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "policy-99"
        }
      }
      if voiceOver || switchControl { try await waitUntil { hasDistantControl() } } else { XCTAssertFalse(hasDistantControl()) }
    }
  }

  func testLongThemeHeaderControlsFitAtMinimumWindowWidth() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "LongHeader")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let title = String(repeating: "A long descriptive theme title ", count: 12).trimmingCharacters(in: .whitespaces)
    let summary = String(repeating: "Two line summary content ", count: 18)
    let first = try registerWork(in: store, theme: title, branch: "long-summary-branch", summary: summary)
    _ = try registerWork(in: store, sessionID: "second-session", theme: title, branch: "second-branch", summary: "Second adjacent row")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults, width: 820)
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    let header = try await button("theme-\(title)", in: host.panel, host: view)
    let actions = try await element("theme-actions-\(title)", role: "AXPopUpButton", in: host.panel, host: view)
    let headerFrame = accessibilityFrame(of: header)
    let actionsFrame = accessibilityFrame(of: actions)
    let windowFrame = host.panel.frame
    XCTAssertGreaterThan(headerFrame.width, 0)
    XCTAssertTrue(windowFrame.contains(headerFrame))
    XCTAssertTrue(windowFrame.contains(actionsFrame))
    XCTAssertLessThanOrEqual(headerFrame.height, 84)
    XCTAssertGreaterThanOrEqual(actionsFrame.midY, headerFrame.minY)
    XCTAssertLessThanOrEqual(actionsFrame.midY, headerFrame.maxY)
    XCTAssertGreaterThanOrEqual(actionsFrame.minX, headerFrame.maxX - 1)
    let session = try await button("message-session-\(first.id)", in: host.panel, host: view)
    func textFrame(_ value: String) throws -> CGRect {
      let text = try XCTUnwrap(
        elements(host.panel).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == value }, value)
      return accessibilityFrame(of: text)
    }
    let summaryFrame = try textFrame(first.summary)
    let branchFrame = try textFrame("long-summary-branch")
    let secondFrame = try textFrame("Second adjacent row")
    let sessionFrame = accessibilityFrame(of: session)
    for frame in [summaryFrame, branchFrame, sessionFrame, secondFrame] { XCTAssertTrue(windowFrame.contains(frame)) }
    XCTAssertGreaterThan(summaryFrame.height, 20, "The long summary occupies two lines")
    XCTAssertGreaterThanOrEqual(summaryFrame.minY, branchFrame.maxY - 1)
    XCTAssertLessThanOrEqual(summaryFrame.maxY - min(branchFrame.minY, sessionFrame.minY), 96)
    XCTAssertFalse(summaryFrame.intersects(secondFrame))
    XCTAssertFalse(branchFrame.intersects(secondFrame))
    XCTAssertFalse(sessionFrame.intersects(secondFrame))
  }

  func testSavedPinOrdersVisibleThemesInANewWindowAndRespectsFilters() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "PinnedTheme")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let workspaceDirectory = fixture.directory.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: workspaceDirectory.path)
    let olderStore = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixtureRuntime.now().addingTimeInterval(-WorkItem.staleInterval - 1) }),
      databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    for theme in ["Alpha", "Beta", "Zulu"] {
      _ = try registerWork(
        in: theme == "Alpha" ? olderStore : store, sessionID: theme, theme: theme,
        repositoryPath: theme == "Zulu" ? fixture.directory.path : workspaceDirectory.path)
    }
    try store.setThemeArchived("Beta", archived: true)
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: workspaceDirectory.appendingPathComponent("unclaimed").path, repositoryName: "unclaimed",
      branch: "unclaimed", lastCommitSubject: "Pinned fixture discovery")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(items: [discovery]),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    defaults.set("name", forKey: "themeSortCriterion")
    defaults.set("ascending", forKey: "themeSortDirection")
    defaults.set(try JSONEncoder().encode(["Zulu"]), forKey: "pinnedThemes")
    var host = try NativeControlHost(model: model, defaults: defaults)
    defer { host.close() }
    var view = try XCTUnwrap(host.view)
    func displayedThemes() -> [String] {
      elements(host.panel).compactMap { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) }.filter {
        $0 == "theme-Alpha" || $0 == "theme-Beta" || $0 == "theme-Zulu"
      }
    }
    _ = try await button("theme-Alpha", in: host.panel, host: view)
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] }
    for (theme, pinned) in [("Zulu", true), ("Alpha", false)] {
      let header = try await button("theme-\(theme)", in: host.panel, host: view)
      let label = try XCTUnwrap(stringValue(header, #selector(NSAccessibilityProtocol.accessibilityLabel)))
      XCTAssertEqual(label.components(separatedBy: ", ").contains("Pinned"), pinned)
    }
    model.searchText = "Alpha"
    try await waitUntil { displayedThemes() == ["theme-Alpha"] }
    model.searchText = ""
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] }
    model.selectedWorkspaceID = workspace.id
    try await waitUntil { displayedThemes() == ["theme-Alpha"] }
    model.selectedWorkspaceID = nil
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] }
    model.selectedScope = .archived
    try await waitUntil { displayedThemes() == ["theme-Beta"] }
    model.selectedScope = .current
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] }
    model.selectedAttention = .stale
    try await waitUntil { displayedThemes() == ["theme-Alpha"] }
    model.selectedAttention = nil
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] }
    func hasDiscovery() -> Bool {
      elements(host.panel).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "Pinned fixture discovery" }
    }
    try await waitUntil { hasDiscovery() }
    let pinToggle = try await element("themes-pinned-only", role: "AXCheckBox", in: host.panel, host: view)
    press(pinToggle)
    try await waitUntil { displayedThemes() == ["theme-Zulu"] && defaults.bool(forKey: "pinnedThemesOnly") }
    try await waitUntil { !hasDiscovery() }
    model.searchText = "Alpha"
    try await waitUntil { displayedThemes().isEmpty }
    model.searchText = "Zulu"
    try await waitUntil { displayedThemes() == ["theme-Zulu"] }
    model.searchText = ""
    model.selectedScope = .archived
    try await waitUntil { displayedThemes().isEmpty }
    model.selectedScope = .current
    model.selectedAttention = .stale
    try await waitUntil { displayedThemes().isEmpty }
    model.selectedAttention = nil
    _ = try await button("theme-Zulu", in: host.panel, host: view)
    press(try await button("groups-collapse-all", in: host.panel, host: view))
    press(pinToggle)
    try await waitUntil { displayedThemes() == ["theme-Zulu", "theme-Alpha"] && !defaults.bool(forKey: "pinnedThemesOnly") }
    try await waitUntil { hasDiscovery() }
    let alpha = try await button("theme-Alpha", in: host.panel, host: view)
    XCTAssertEqual(stringValue(alpha, #selector(NSAccessibilityProtocol.accessibilityHelp)), "Collapse Alpha")
    press(try await button("groups-expand-all", in: host.panel, host: view))
    press(pinToggle)
    try await waitUntil { displayedThemes() == ["theme-Zulu"] && defaults.bool(forKey: "pinnedThemesOnly") }
    host.close()
    host = try NativeControlHost(model: model, defaults: defaults)
    view = try XCTUnwrap(host.view)
    _ = try await button("theme-Zulu", in: host.panel, host: view)
    try await waitUntil { displayedThemes() == ["theme-Zulu"] }
    XCTAssertTrue(defaults.bool(forKey: "pinnedThemesOnly"))
    model.selectedLens = .sessions
    _ = try await button("session-\(try XCTUnwrap(model.sessionGroups.first).id)", in: host.panel, host: view)
    XCTAssertFalse(
      elements(host.panel).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "themes-pinned-only" })
    model.selectedLens = .repositories
    _ = try await button("repository-\(fixture.directory.path)", in: host.panel, host: view)
    XCTAssertFalse(
      elements(host.panel).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "themes-pinned-only" })
    model.selectedLens = .themes
    _ = try await element("themes-pinned-only", role: "AXCheckBox", in: host.panel, host: view)
    model.selectedWorkspaceID = workspace.id
    let showAll = try await button("themes-show-all", in: host.panel, host: view)
    XCTAssertTrue(displayedThemes().isEmpty)
    press(showAll)
    try await waitUntil { displayedThemes() == ["theme-Alpha"] }
    XCTAssertFalse(defaults.bool(forKey: "pinnedThemesOnly"))
    XCTAssertEqual(try JSONDecoder().decode([String].self, from: XCTUnwrap(defaults.data(forKey: "pinnedThemes"))), ["Zulu"])
  }

  func testHostedThemeMenuArchiveCancelRestoreAndCleanUpFirst() async throws {
    for route in ThemeMenuRoute.allCases { try await hostedThemeMenu(cancelOnly: false, route: route) }
  }

  func testHostedThemeArchiveCancelSettlesDispatchedActions() async throws {
    for route in ThemeMenuRoute.allCases { try await hostedThemeMenu(cancelOnly: true, route: route) }
  }

  func testMalformedPinPreferenceRecoversThroughHostedMenu() async throws {
    try await hostedThemeMenu(cancelOnly: true, route: .ellipsis, malformedPins: true)
  }

  private enum ThemeMenuRoute: CaseIterable { case context, ellipsis }

  private func hostedThemeMenu(cancelOnly: Bool, route: ThemeMenuRoute, malformedPins: Bool = false) async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ThemeActions")
    defer { fixture.clean() }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000_000_000) }),
      databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    _ = try registerWork(in: store, theme: "Shared", repositoryPath: fixture.directory.path)
    try store.setThemeArchived("Control", archived: true)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    defaults.set(malformedPins ? Data("legacy pins".utf8) : try JSONEncoder().encode(["Control"]), forKey: "pinnedThemes")
    let preservedPins = malformedPins ? [] : ["Control"]
    let host = try NativeControlHost(model: model, defaults: defaults)
    defer { host.close() }
    var pendingError: Error?
    do {
      func hasPinnedMarker() async throws -> Bool {
        let header = try await button("theme-Shared", in: host.panel, host: XCTUnwrap(host.view))
        return elements(header).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel))?.components(separatedBy: ", ").contains("Pinned")
            == true
        }
      }
      func themeAction(_ title: String, pinned: Bool = false) async throws {
        let menu: NSMenu
        switch route {
        case .context: menu = try await renderedContextMenu("theme-Shared", in: host)
        case .ellipsis:
          let view = try XCTUnwrap(host.view)
          _ = try await element("theme-actions-Shared", role: "AXPopUpButton", in: host.panel, host: view)
          let control = try XCTUnwrap(
            elements(host.panel).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityIdentifier() == "theme-actions-Shared" })
          menu = try XCTUnwrap(control.menu)
        }
        let archiveTitle = model.archivedThemes.contains("Shared") ? "Restore Theme" : "Archive Theme…"
        XCTAssertEqual(
          menu.items.filter { !$0.isSeparatorItem && !$0.title.isEmpty }.map(\.title),
          [pinned ? "Unpin Theme" : "Pin Theme", "Clean Up…", archiveTitle])
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
        XCTAssertEqual(menu.items[index].title, title)
        XCTAssertTrue(menu.items[index].isEnabled)
        if route == .ellipsis {
          let command = menu.items[index]
          let validTag = command.tag
          let archives = model.archivedThemes
          for invalidTag in [-1, 3] {
            command.tag = invalidTag
            menu.performActionForItem(at: index)
            XCTAssertNil(model.cleanupPresentation)
            XCTAssertEqual(model.archivedThemes, archives)
            XCTAssertFalse(
              NSApplication.shared.windows.filter(\.isVisible).flatMap(self.elements).contains {
                self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Archive Theme"
              })
          }
          command.tag = validTag
        }
        menu.performActionForItem(at: index)
      }
      func dialog(_ title: String) async throws -> NSObject {
        var action: NSObject?
        try await waitUntil {
          action = NSApplication.shared.windows.filter(\.isVisible).flatMap(self.elements).first {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == title
              && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
          }
          return action != nil
        }
        return try XCTUnwrap(action, title)
      }
      let initiallyMarked = try await hasPinnedMarker()
      XCTAssertFalse(initiallyMarked)
      try await themeAction("Pin Theme")
      try await waitUntil {
        (try? JSONDecoder().decode([String].self, from: defaults.data(forKey: "pinnedThemes") ?? Data()))
          == (preservedPins + ["Shared"]).sorted()
      }
      let pinnedMarked = try await hasPinnedMarker()
      XCTAssertTrue(pinnedMarked)
      try await themeAction("Unpin Theme", pinned: true)
      try await waitUntil {
        (try? JSONDecoder().decode([String].self, from: defaults.data(forKey: "pinnedThemes") ?? Data())) == preservedPins
      }
      let unpinnedMarked = try await hasPinnedMarker()
      XCTAssertFalse(unpinnedMarked)
      try await themeAction("Clean Up…")
      try await waitUntil { model.cleanupPresentation != nil && !model.isPreparingCleanup && host.panel.attachedSheet != nil }
      XCTAssertEqual(model.cleanupPresentation?.scope, .theme("Shared"))
      model.dismissCleanup()
      try await waitUntil { host.panel.attachedSheet == nil }
      try await themeAction("Archive Theme…")
      press(try await dialog("Cancel"))
      let tasks = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
      for task in tasks.values { await task.value }
      XCTAssertEqual(model.archivedThemes, ["Control"])
      XCTAssertEqual(try store.snapshot().archivedThemes, ["Control"])
      if !cancelOnly {
        try await themeAction("Archive Theme…")
        press(try await dialog("Archive Theme"))
        try await waitUntil { model.archivedThemes == ["Control", "Shared"] }
        XCTAssertEqual(try store.snapshot().archivedThemes, ["Control", "Shared"])
        model.selectedScope = .archived
        try await themeAction("Restore Theme")
        try await waitUntil { model.archivedThemes == ["Control"] }
        XCTAssertEqual(try store.snapshot().archivedThemes, ["Control"])
        model.selectedScope = .current
        try await themeAction("Archive Theme…")
        press(try await dialog("Clean Up First…"))
        try await waitUntil { model.cleanupPresentation != nil }
        XCTAssertEqual(model.cleanupPresentation?.scope, .theme("Shared"))
        XCTAssertEqual(model.archivedThemes, ["Control"])
        XCTAssertEqual(try store.snapshot().archivedThemes, ["Control"])
        model.dismissCleanup()
      }
    } catch { pendingError = error }
    host.close()
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }

  func testRefusedChangeIsShownUntilDismissed() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "RefusedChange")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults)
    defer { host.close() }
    let reason = "The file changed."
    model.refusedChange = reason
    let dismiss = try await dialogButton("OK")
    try await waitUntil {
      NSApplication.shared.windows.filter(\.isVisible).flatMap(self.elements).contains {
        self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == reason
      }
    }
    press(dismiss)
    try await waitUntil { model.refusedChange == nil }
  }

  func testDetachedNativeRowCleanupRetainsRecordedCheckoutPath() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
    let discovery = DiscoveredWork(
      workspaceID: fixture.workspace.id, repositoryPath: canonicalPath(fixture.repository), repositoryName: "repo", branch: "Detached",
      worktreePath: canonicalPath(fixture.checkout), lastCommitSubject: "Initial", isDetachedCheckout: true)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(items: [discovery]),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    model.selectedLens = .repositories
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults)
    var pendingError: Error?
    do {
      let menu = try statusMenu(in: XCTUnwrap(host.view), cleanup: true, requiredTitle: "Copy Branch Name")
      menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Clean Up…" }))
      try await waitUntil { !model.isPreparingCleanup && model.cleanupPresentation != nil }
      XCTAssertEqual(
        model.cleanupPresentation?.scope, .entry(repository: discovery.repositoryPath, branch: nil, worktreePath: discovery.worktreePath))
      XCTAssertEqual(model.cleanupCandidates.map(\.path), [discovery.worktreePath])
      XCTAssertEqual(model.cleanupCandidates.map(\.kind), [.worktree])
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
      model.dismissCleanup()
    } catch { pendingError = error }
    host.close()
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }

  func testNativeContextMenusRouteRepositoryAndEntryCleanup() async throws { try await hostedContextMenus() }

  func testNativeContextMenuOwnerRestoresModeAndSettlesActionsBeforeLookupErrorEscapes() async throws {
    let application = NSApplication.shared
    let original = try XCTUnwrap(NativeAccessibilityMode.value(in: application))
    defer { NativeAccessibilityMode.set(original, in: application) }
    NativeAccessibilityMode.set(false, in: application)
    var ownedHost: NativeControlHost?
    var ownedModel: LogbookModel?
    do {
      try await hostedContextMenus { host, model in
        ownedHost = host
        ownedModel = model
        model.reloadScan()
        let tasks = try XCTUnwrap(
          Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
        XCTAssertFalse(tasks.isEmpty, "The error path must own work requiring settlement")
        throw LogbookError.invalid("Injected context-menu lookup failure")
      }
      XCTFail("Lookup failure must escape after cleanup")
    } catch {
      XCTAssertEqual(error.localizedDescription, "Injected context-menu lookup failure")
      XCTAssertEqual(NativeAccessibilityMode.value(in: application), false, "Restore the prior mode before rethrow")
      XCTAssertNil(ownedHost?.view, "Close the context-menu host before rethrow")
      let model = try XCTUnwrap(ownedModel)
      let tasks = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
      XCTAssertTrue(tasks.isEmpty, "Settle model-owned work before rethrow")
    }
    ownedHost?.close()
    await ownedModel?.cancelActions()
  }

  private func hostedContextMenus(afterLookup: @MainActor (_ host: NativeControlHost, _ model: LogbookModel) throws -> Void = { _, _ in })
    async throws
  {
    let fixture = try NativeOwnershipFixture(prefix: "MaintenanceMenus")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/one"], at: repository)
    try runGit(["branch", "feature/two"], at: repository)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    _ = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/one")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults)
    defer { host.close() }
    var pendingError: Error?
    do {
      for lens in [WorkspaceLens.repositories, .sessions] {
        press(try await button("sidebar-\(lens.rawValue.lowercased())", in: host.panel, host: XCTUnwrap(host.view)))
        let menu: NSMenu
        if lens == .repositories {
          menu = try await renderedContextMenu("repository-\(canonicalPath(repository))", in: host)
          XCTAssertEqual(menu.items.map(\.title), ["Clean Up…"])
        } else {
          _ = try await button("session-Y29kZXg=:c2Vzc2lvbi0x", in: host.panel, host: XCTUnwrap(host.view))
          menu = try statusMenu(in: XCTUnwrap(host.view), cleanup: true, requiredTitle: "Set Status")
        }
        try afterLookup(host, model)
        XCTAssertFalse(menu.items.contains { ["Archive Theme…", "Restore Theme"].contains($0.title) })
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Clean Up…" }))
        try await waitUntil { !model.isPreparingCleanup && model.cleanupPresentation != nil }
        switch lens {
        case .repositories:
          XCTAssertEqual(model.cleanupPresentation?.scope, .repository(canonicalPath(repository)))
          XCTAssertEqual(Set(model.cleanupCandidates.compactMap(\.branch)), ["main", "feature/one", "feature/two"])
        default:
          XCTAssertEqual(model.cleanupPresentation?.scope, .entry(repository: canonicalPath(repository), branch: "feature/one"))
          XCTAssertEqual(model.cleanupCandidates.compactMap(\.branch), ["feature/one"])
        }
        model.dismissCleanup()
        try await waitUntil { host.panel.attachedSheet == nil }
      }
    } catch { pendingError = error }
    host.close()
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }

  func testToolbarItemViewerFilterDropsOnlyAViewerHostingAnotherMatch() throws {
    let viewerClass = try XCTUnwrap(NSClassFromString("NSToolbarItemViewer") as? NSView.Type)
    let viewer = viewerClass.init(frame: .zero)
    let hosted = NSAccessibilityElement()
    hosted.setAccessibilityParent(viewer)
    let container = NSAccessibilityElement()
    let nested = NSAccessibilityElement()
    nested.setAccessibilityParent(container)
    let unrelated = NSAccessibilityElement()
    func kept(_ matches: [NSObject]) -> [ObjectIdentifier] { withoutToolbarItemViewers(matches).map { ObjectIdentifier($0) } }
    XCTAssertEqual(kept([viewer, hosted]), [ObjectIdentifier(hosted)], "A viewer hosting another match is dropped")
    XCTAssertEqual(kept([viewer, unrelated]), [viewer, unrelated].map { ObjectIdentifier($0) }, "A viewer hosting no match counts")
    XCTAssertEqual(kept([container, nested]), [container, nested].map { ObjectIdentifier($0) }, "Any other nested duplicate counts")
    XCTAssertEqual(kept([hosted, unrelated]), [hosted, unrelated].map { ObjectIdentifier($0) }, "Unrelated duplicates count")
  }

  func testPresentedCleanupLocksNativeControlsAndEscapeDuringExecution() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    model.maintenance.beforeMutation = { _ in gate.pauseIfArmed() }
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let host = try NativeControlHost(model: model, defaults: defaults)
    var pendingError: Error?
    do {
      model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished"))
      try await waitUntil { !model.isPreparingCleanup && host.panel.attachedSheet != nil }
      let sheet = try XCTUnwrap(host.panel.attachedSheet)
      XCTAssertTrue(sheet.isVisible)
      XCTAssertFalse(sheet.isKeyWindow)
      XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(sheet.frame) }, "Sheet touches a screen at \(sheet.frame)")
      BackgroundHosting.assertBackground()
      let presentation = try XCTUnwrap(model.cleanupPresentation)
      let candidate = try XCTUnwrap(model.cleanupCandidates.first)
      // SwiftUI can replace a control's accessibility node when its state changes, as it does for this sheet's controls,
      // so read the rendered controls afresh.
      func latest(_ identifier: String) -> NSObject? {
        self.elements(sheet).first {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier
            && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
        }
      }
      func control(_ identifier: String) async throws -> NSObject {
        try await waitUntil {
          sheet.contentView?.layoutSubtreeIfNeeded()
          sheet.contentView?.displayIfNeeded()
          return latest(identifier) != nil
        }
        return try XCTUnwrap(latest(identifier))
      }
      var selection = try await control("cleanup-select-\(candidate.id)")
      let enabledSelector = #selector(NSAccessibilityProtocol.isAccessibilityEnabled)
      typealias Enabled = @convention(c) (_ object: AnyObject, _ selector: Selector) -> Bool
      func enabled(_ object: NSObject) -> Bool {
        unsafeBitCast(object.method(for: enabledSelector), to: Enabled.self)(object, enabledSelector)
      }
      XCTAssertTrue(enabled(selection))
      press(selection)
      let selectionValue = #selector(NSAccessibilityProtocol.accessibilityValue)
      try await waitUntil {
        if let current = latest("cleanup-select-\(candidate.id)") { selection = current }
        return selection.perform(selectionValue)?.takeUnretainedValue() as? NSNumber == 1
      }
      var confirm = try await control("cleanup-confirm")
      try await waitUntil {
        if let current = latest("cleanup-confirm") { confirm = current }
        return enabled(confirm)
      }
      press(confirm)
      press(try await dialogButton("Remove Selected Resources"))
      try await waitUntil { gate.didEnter && model.isExecutingCleanup }
      var dismiss = try await control("cleanup-dismiss")
      func refreshControls() -> Bool {
        guard let currentSelection = latest("cleanup-select-\(candidate.id)"), let currentDismiss = latest("cleanup-dismiss"),
          let currentConfirm = latest("cleanup-confirm")
        else { return false }
        selection = currentSelection
        dismiss = currentDismiss
        confirm = currentConfirm
        return true
      }
      try await waitUntil { refreshControls() && !enabled(confirm) && !enabled(dismiss) && !enabled(selection) }
      XCTAssertFalse(enabled(selection))
      XCTAssertFalse(enabled(dismiss))
      XCTAssertFalse(enabled(confirm))
      XCTAssertEqual(selection.perform(selectionValue)?.takeUnretainedValue() as? NSNumber, 1)
      press(selection)
      press(dismiss)
      press(confirm)
      try sendEscape(to: sheet)
      await Task.yield()
      XCTAssertTrue(host.panel.attachedSheet === sheet)
      XCTAssertEqual(model.cleanupPresentation?.id, presentation.id)
      XCTAssertTrue(model.isExecutingCleanup)
      XCTAssertTrue(model.cleanupResults.isEmpty)
      XCTAssertTrue(refreshControls())
      XCTAssertEqual(selection.perform(selectionValue)?.takeUnretainedValue() as? NSNumber, 1)
      gate.resume.signal()
      let tasks = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
      for task in tasks.values { await task.value }
      // refreshControls() is not used here: the selection toggle is no longer rendered once results are shown.
      try await waitUntil {
        guard let currentDismiss = latest("cleanup-dismiss") else { return false }
        dismiss = currentDismiss
        return !model.isExecutingCleanup && enabled(dismiss)
      }
      XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true])
      try sendEscape(to: sheet)
      try await waitUntil { host.panel.attachedSheet == nil && model.cleanupPresentation == nil }
    } catch { pendingError = error }
    gate.resume.signal()
    await model.cancelActions()
    host.close()
    if let pendingError { throw pendingError }
  }

  private func sendEscape(to window: NSWindow) throws {
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
        keyCode: 53))
    window.sendEvent(event)
  }

  private func dialogButton(_ title: String) async throws -> NSObject {
    var action: NSObject?
    try await waitUntil {
      action = NSApplication.shared.windows.filter(\.isVisible).flatMap(self.elements).first {
        self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == title
          && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
      }
      return action != nil
    }
    return try XCTUnwrap(action, title)
  }

  func testHostedComposerRecipientPickerAndDisconnectedDisabledStates() async throws {
    for mode in ["picker", "connected", "missing", "disabled"] {
      let f = try MailboxFixture()
      if mode == "disabled" { try f.store.setMessagingEnabled(false) }
      let messages = MessagesModel(runtime: fixtureRuntime, store: f.store)
      let model = LogbookModel(
        runtime: fixtureRuntime, store: f.store, discovery: NativeControlDiscovery(),
        harnessActivityDiscovery: NativeControlHarnessDiscovery())
      let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("composer-states").path))
      let key = mode == "picker" ? "" : mode == "missing" ? "missing" : f.recipientAddress.key
      let host = try NativeControlHost(
        model: model, defaults: defaults, hostedContent: AnyView(SessionMessageComposer(model: messages, addressKey: key)))
      defer { host.close() }
      let view = try XCTUnwrap(host.view)
      let send = try await button("compose.send", in: host.panel, host: view)
      let expectedContacts: Set<String> = mode == "disabled" ? [] : [f.sender.id, f.recipient.id]
      try await waitUntil {
        !messages.isLoading && messages.enabled == (mode != "disabled") && Set(messages.contacts.map(\.workID)) == expectedContacts
      }
      let field = try await element("compose.text", role: "AXTextField", in: host.panel, host: view)
      let frame = accessibilityFrame(of: field)
      let location = host.panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
      var candidate = view.hitTest(view.convert(location, from: nil))
      while candidate != nil && !(candidate is NSTextField) { candidate = candidate?.superview }
      let textField = try XCTUnwrap(candidate as? NSTextField)
      textField.selectText(nil)
      let editor = try XCTUnwrap(textField.currentEditor() as? NSTextView)
      editor.insertText("A populated draft", replacementRange: editor.selectedRange())
      if mode == "connected" {
        try await waitUntil { (send.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue == true }
      } else {
        XCTAssertEqual(send.value(forKey: "accessibilityEnabled") as? NSNumber, false)
      }
      let before = try mailboxFixtureBytes(f.store.mailboxSnapshot().messages)
      if mode == "picker" {
        _ = try await element("compose.recipient", role: "AXPopUpButton", in: host.panel, host: view)
      } else if mode == "connected" {
        let selected = try XCTUnwrap(messages.contacts.first { $0.address.key == f.recipientAddress.key })
        _ = try f.store.update(id: selected.workID, status: .completed)
        press(try await button("compose.refresh", in: host.panel, host: view))
        try await waitUntil { !messages.isLoading && !messages.contacts.contains { $0.workID == selected.workID } }
        XCTAssertEqual(send.value(forKey: "accessibilityEnabled") as? NSNumber, false)
      } else {
        let expected =
          mode == "missing"
          ? "This session has no connected inbox. Have it open its inbox in Logbook."
          : "Enable messaging in Session Messages to send a message."
        try await waitUntil {
          self.elements(host.panel).contains {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == expected
              || self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == expected
          }
        }
      }
      XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), before)
      host.close()
    }
  }

  func testHostedComposerRefreshTeardownCancelsAndJoinsItsTask() async throws {
    let f = try MailboxFixture()
    let gate = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
    defer { gate.resume.signal() }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: f.store.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in gate.pauseIfArmed() }))
    let messages = MessagesModel(runtime: fixtureRuntime, store: store)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: f.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("composer-preferences").path))
    let host = try NativeControlHost(
      model: model, defaults: defaults, hostedContent: AnyView(SessionMessageComposer(model: messages, addressKey: f.recipientAddress.key)))
    defer { host.close() }
    try await waitUntil { messages.enabled && !messages.isLoading }
    let before = try mailboxFixtureBytes(f.store.mailboxSnapshot().messages)
    let view = try XCTUnwrap(host.view)
    gate.arm()
    press(try await button("compose.refresh", in: host.panel, host: view))
    try await waitUntil { gate.didEnter }
    host.close()
    try await waitUntil { gate.wasCancelled }
    XCTAssertTrue(messages.isLoading, "The lifecycle task still joins its held worker")
    gate.resume.signal()
    try await waitUntil { !messages.isLoading }
    XCTAssertNil(messages.error)
    XCTAssertEqual(try mailboxFixtureBytes(f.store.mailboxSnapshot().messages), before)
  }

  func testHostedContentViewTeardownCancelsAndJoinsHeldActionWithoutLatePublication() async throws {
    NSApplication.shared.finishLaunching()
    let fixture = try NativeOwnershipFixture(prefix: "HostedActionTeardown")
    defer { fixture.clean() }
    let seed = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try seed.addWorkspace(path: fixture.directory.path)
    let claim = try registerWork(in: seed, repositoryPath: fixture.directory.path)
    let gate = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
    let hostRefresh = expectation(description: "Hosted ContentView starts its actual refresh task")
    let observeRefresh = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in
        if observeRefresh.wait(timeout: .now()) == .success { hostRefresh.fulfill() }
        gate.pauseIfArmed()
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let published = model.items
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    var host: NSView? = NSHostingView(rootView: activityWindow(model: model, preferences: defaults).frame(width: 1200, height: 900))
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 1200, height: 900)), styleMask: [.titled], backing: .buffered,
      defer: false)
    panel.alphaValue = 0
    observeRefresh.signal()
    panel.contentView = host
    panel.orderFrontRegardless()
    defer {
      gate.resume.signal()
      panel.contentView = nil
      panel.close()
      host = nil
    }
    XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    await fulfillment(of: [hostRefresh], timeout: 2)
    try await waitUntil { model.sidebarScanStatus == .ready && !model.isRefreshing && !model.isDiscovering }
    gate.arm()
    let missing = WorkItem(
      id: "missing-hosted-action", sessionID: claim.sessionID, harness: claim.harness, theme: claim.theme,
      repositoryPath: claim.repositoryPath, repositoryName: claim.repositoryName, branch: claim.branch, summary: claim.summary,
      worktreePath: nil, pullRequestURL: nil, pullRequestState: nil, checkStatus: claim.checkStatus, status: claim.status,
      createdAt: claim.createdAt, updatedAt: claim.updatedAt, heartbeatAt: claim.heartbeatAt, closedAt: nil)
    model.setStatus(.completed, for: missing)
    func actionCount() -> Int {
      let actions = Mirror(reflecting: model).children.first { $0.label == "_actionTasks" || $0.label == "actionTasks" }
      XCTAssertNotNil(actions, "Observe the actual model-owned action records")
      return actions.map { Mirror(reflecting: $0.value).children.count } ?? -1
    }
    do {
      try await waitUntil { gate.didEnter }
      XCTAssertEqual(actionCount(), 1)
      panel.contentView = nil
      panel.close()
      host = nil
      try await waitUntil { gate.wasCancelled }
      XCTAssertEqual(actionCount(), 1, "Teardown must still await the held worker")
      XCTAssertEqual(model.items, published)
      XCTAssertNil(model.errorMessage)
      gate.resume.signal()
      try await waitUntil { actionCount() == 0 }
      XCTAssertTrue(gate.wasCancelled, "The actual detached worker must observe lifecycle cancellation")
      XCTAssertEqual(model.items, published)
      XCTAssertNil(model.errorMessage, "Joined failing worker must not publish a late generic error")
    } catch {
      gate.resume.signal()
      try await waitUntil { actionCount() == 0 }
      throw error
    }
  }

  func testRenderedControlIdentifiersBelongToTheirButtonsAndPRLinkHelp() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let fixture = try NativeOwnershipFixture(prefix: "NativeControlAccessibilityTests")
    let directory = fixture.directory
    defer { fixture.clean() }
    let clock = TestDateProvider(evaluatedAt.addingTimeInterval(-3 * 86_400))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ clock() }), databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let workspace = try store.addWorkspace(path: directory.path)
    let repository = directory.appendingPathComponent("Repository")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    _ = try registerWork(
      in: store, sessionID: "stale-session", harness: "terminal-tool", repositoryPath: repository.path, branch: "feature/stale",
      summary: "Stale rendered row")
    clock.set(evaluatedAt.addingTimeInterval(-7_200))
    let drifted = try registerWork(
      in: store, sessionID: "drifted-session", repositoryPath: repository.path, branch: "feature/drifted", summary: "Drifted rendered row",
      pullRequestURL: "https://example.invalid/review", pullRequestState: .draft, checkStatus: .pending)
    clock.set(evaluatedAt)
    let claim = try registerWork(
      in: store, repositoryPath: repository.path, summary: "Current rendered row",
      pullRequestURL: "https://example.invalid/owner/repository/pull/42", pullRequestState: .open, checkStatus: .failing)
    let competing = ["valid", "future"].enumerated().map { index, name in
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent(name).path, repositoryName: name,
        branch: "feature/\(name)", lastCommitSubject: name, lastCommitAt: evaluatedAt.addingTimeInterval(index == 0 ? -10 : 30))
    }
    for discovery in competing {
      try FileManager.default.createDirectory(atPath: discovery.repositoryPath, withIntermediateDirectories: true)
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store,
      discovery: NativeControlDiscovery(
        items: competing + [
          DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "Repository", branch: drifted.branch,
            lastCommitSubject: "Recent activity", lastCommitAt: evaluatedAt.addingTimeInterval(-10))
        ]), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    model.selectedLens = .repositories
    let defaultsName = directory.appendingPathComponent("preferences").path
    let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
    let nativeHost = try NativeControlHost(model: model, defaults: defaults)
    defer { nativeHost.close() }
    let host = try XCTUnwrap(nativeHost.view)
    let panel = nativeHost.panel
    let help = #selector(NSAccessibilityProtocol.accessibilityHelp)
    XCTAssertEqual(model.selectedLens, .repositories, "Themes must be pressed from a different selected lens")
    for lens in WorkspaceLens.allCases {
      let control = try await button("sidebar-\(lens.rawValue.lowercased())", in: panel, host: host)
      XCTAssertNil(stringValue(control, help))
      press(control)
      try await waitUntil { model.selectedLens == lens }
      XCTAssertEqual(model.selectedLens, lens, "Sidebar \(lens.rawValue) action must select its lens")
    }
    for filter in [AttentionFilter.unclaimed, .stale, .drifted] {
      let control = try await button("sidebar-\(filter.rawValue.lowercased())", in: panel, host: host)
      XCTAssertNil(stringValue(control, help))
      press(control)
      try await waitUntil { model.selectedAttention == filter }
      press(control)
      try await waitUntil { model.selectedAttention == nil }
    }
    let workspaceToggle = try await button("workspaces-toggle", in: panel, host: host)
    XCTAssertEqual(stringValue(workspaceToggle, #selector(NSAccessibilityProtocol.accessibilityLabel)), "Workspaces")
    XCTAssertEqual(stringValue(workspaceToggle, help), "Collapse Workspaces")
    let workspaceAdd = try await button("workspace-add", in: panel, host: host)
    XCTAssertEqual(stringValue(workspaceAdd, #selector(NSAccessibilityProtocol.accessibilityLabel)), "Add Workspace")
    XCTAssertEqual(stringValue(workspaceAdd, help), "Add Workspace")
    _ = try await button("workspace-\(workspace.id)", in: panel, host: host)
    let allWorkspaces = try await button("workspace-all", in: panel, host: host)
    let countFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
    let countWidth = ("\(model.allWorkspaceWorkCount)" as NSString).size(withAttributes: [.font: countFont]).width
    XCTAssertEqual(accessibilityFrame(of: workspaceAdd).midX, accessibilityFrame(of: allWorkspaces).maxX - countWidth / 2, accuracy: 1)
    press(workspaceToggle)
    try await waitUntil {
      let identifiers = self.elements(panel).compactMap { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) }
      return !identifiers.contains("workspace-\(workspace.id)") && !identifiers.contains("workspace-all")
    }
    let collapsedToggle = try await button("workspaces-toggle", in: panel, host: host)
    XCTAssertEqual(stringValue(collapsedToggle, help), "Expand Workspaces")
    press(collapsedToggle)
    let expandedToggle = try await button("workspaces-toggle", in: panel, host: host)
    try await waitUntil { self.stringValue(expandedToggle, help) == "Collapse Workspaces" }
    let workspaceControl = try await button("workspace-\(workspace.id)", in: panel, host: host)
    XCTAssertEqual(stringValue(workspaceControl, help), "Drag to reorder")
    press(workspaceControl)
    try await waitUntil { model.selectedWorkspaceID == workspace.id }
    let all = try await button("workspace-all", in: panel, host: host)
    XCTAssertNil(stringValue(all, help))
    press(all)
    try await waitUntil { model.selectedWorkspaceID == nil }
    let scope = try await element("scope-control", role: "AXRadioGroup", in: panel, host: host)
    XCTAssertNil(stringValue(scope, help))
    for selection in [EntryScope.archived, .all, .current] {
      let segment = try XCTUnwrap(
        elements(scope).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == selection.rawValue })
      XCTAssertEqual(stringValue(segment, #selector(NSAccessibilityProtocol.accessibilityRole)), "AXRadioButton")
      press(segment)
      try await waitUntil { model.selectedScope == selection }
    }
    let status = try await element("sidebar-scan-status", role: "AXStaticText", in: panel, host: host)
    XCTAssertEqual(stringValue(status, help), "Logbook is ready")
    for (lens, identifier, expandedHelp, collapsedHelp) in [
      (WorkspaceLens.themes, "theme-Theme", "Collapse Theme", "Expand Theme"),
      (.repositories, "repository-\(claim.repositoryPath)", "Collapse Repository", "Expand Repository"),
      (.sessions, "session-Y29kZXg=:c2Vzc2lvbi0x", "Collapse Codex session", "Expand Codex session"),
    ] {
      model.selectedLens = lens
      let group = try await button(identifier, in: panel, host: host)
      XCTAssertEqual(stringValue(group, #selector(NSAccessibilityProtocol.accessibilityHelp)), expandedHelp)
      try await assertPRChild(visible: true, after: "\(lens.rawValue) initial expansion", in: panel)
      let collapse = try await button("groups-collapse-all", in: panel, host: host)
      XCTAssertEqual(stringValue(collapse, #selector(NSAccessibilityProtocol.accessibilityHelp)), "Collapse All \(lens.rawValue)")
      press(collapse)
      try await waitUntil { self.stringValue(group, #selector(NSAccessibilityProtocol.accessibilityHelp)) == collapsedHelp }
      try await assertPRChild(visible: false, after: "\(lens.rawValue) collapse all", in: panel)
      let expand = try await button("groups-expand-all", in: panel, host: host)
      XCTAssertEqual(stringValue(expand, #selector(NSAccessibilityProtocol.accessibilityHelp)), "Expand All \(lens.rawValue)")
      press(expand)
      try await waitUntil { self.stringValue(group, #selector(NSAccessibilityProtocol.accessibilityHelp)) == expandedHelp }
      try await assertPRChild(visible: true, after: "\(lens.rawValue) expand all", in: panel)
      press(group)
      try await waitUntil { self.stringValue(group, #selector(NSAccessibilityProtocol.accessibilityHelp)) == collapsedHelp }
      try await assertPRChild(visible: false, after: "\(lens.rawValue) individual collapse", in: panel)
      press(group)
      try await waitUntil { self.stringValue(group, #selector(NSAccessibilityProtocol.accessibilityHelp)) == expandedHelp }
      try await assertPRChild(visible: true, after: "\(lens.rawValue) individual expand", in: panel)
      try await waitUntil {
        self.elements(panel).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "PR #42" }
      }
      let link = try XCTUnwrap(elements(panel).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "PR #42" })
      XCTAssertEqual(stringValue(link, #selector(NSAccessibilityProtocol.accessibilityRole)), "AXLink")
      XCTAssertEqual(stringValue(link, #selector(NSAccessibilityProtocol.accessibilityHelp)), "Open PR #42 in your browser")
    }
    model.searchText = "no-matching-work"
    let clear = try await button("search-clear", in: panel, host: host)
    XCTAssertEqual(stringValue(clear, #selector(NSAccessibilityProtocol.accessibilityLabel)), "Clear Search")
    press(clear)
    try await waitUntil { model.searchText.isEmpty }
  }

  func testIsolatedRenderedPRChecksActivityAndAttentionFiltersAcrossLenses() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let fixture = try NativeOwnershipFixture(prefix: "NativeControlAccessibilityTests")
    let directory = fixture.directory
    defer { fixture.clean() }
    let clock = TestDateProvider(evaluatedAt.addingTimeInterval(-3 * 86_400))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ clock() }), databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let workspace = try store.addWorkspace(path: directory.path)
    let repository = directory.appendingPathComponent("Repository")
    try initializeRepository(at: repository)
    for branch in ["feature/work", "feature/stale", "feature/drifted"] { try runGit(["branch", branch], at: repository) }
    let stale = try registerWork(
      in: store, sessionID: "stale-session", harness: "terminal-tool", repositoryPath: repository.path, branch: "feature/stale",
      summary: "Stale rendered row")
    clock.set(evaluatedAt.addingTimeInterval(-7_200))
    let drifted = try registerWork(
      in: store, sessionID: "drifted-session", repositoryPath: repository.path, branch: "feature/drifted", summary: "Drifted rendered row",
      pullRequestURL: "https://example.invalid/review", pullRequestState: .draft, checkStatus: .pending)
    clock.set(evaluatedAt)
    let claim = try registerWork(
      in: store, repositoryPath: repository.path, summary: "Current rendered row",
      pullRequestURL: "https://example.invalid/owner/repository/pull/42", pullRequestState: .open, checkStatus: .failing)
    let competing = ["valid", "future"].enumerated().map { index, name in
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent(name).path, repositoryName: name,
        branch: "feature/\(name)", lastCommitSubject: name, lastCommitAt: evaluatedAt.addingTimeInterval(index == 0 ? -10 : 30))
    }
    for discovery in competing {
      try FileManager.default.createDirectory(atPath: discovery.repositoryPath, withIntermediateDirectories: true)
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store,
      discovery: NativeControlDiscovery(
        items: competing + [
          DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "Repository", branch: drifted.branch,
            lastCommitSubject: "Recent activity", lastCommitAt: evaluatedAt.addingTimeInterval(-10))
        ]), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    model.selectedLens = .repositories
    let defaultsName = directory.appendingPathComponent("preferences").path
    let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
    let nativeHost = try NativeControlHost(model: model, defaults: defaults)
    defer { nativeHost.close() }
    let host = try XCTUnwrap(nativeHost.view)
    let panel = nativeHost.panel
    let help = #selector(NSAccessibilityProtocol.accessibilityHelp)
    model.selectedLens = .repositories
    let expectedIDs = competing.map { "repository-\($0.repositoryPath)" }
    for identifier in expectedIDs { _ = try await button(identifier, in: panel, host: host) }
    let realClockIDs = model.repositoryInventories.sorted(by: .activity, direction: .descending, evaluatedAt: fixtureRuntime.now()).map {
      "repository-\($0.id)"
    }.filter { expectedIDs.contains($0) }
    XCTAssertEqual(realClockIDs, expectedIDs.reversed(), "Fixture must distinguish the injected date from the real clock")
    let renderedIDs = elements(panel).compactMap { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) }.filter {
      expectedIDs.contains($0)
    }
    XCTAssertEqual(renderedIDs, expectedIDs, "ContentView must forward the model evaluation date to rendered repository sorting")
    func renderedValues() -> [String] {
      elements(panel).filter { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityRole)) == "AXStaticText" }.compactMap {
        stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue))
      }
    }
    let summaries = [claim.summary, drifted.summary, stale.summary]
    for lens in WorkspaceLens.allCases {
      press(try await button("sidebar-\(lens.rawValue.lowercased())", in: panel, host: host))
      let groupID =
        lens == .themes ? "theme-Theme" : lens == .repositories ? "repository-\(claim.repositoryPath)" : "session-Y29kZXg=:c2Vzc2lvbi0x"
      _ = try await button(groupID, in: panel, host: host)
      if lens == .sessions {
        try await waitUntil { renderedValues().contains("Session stale") && renderedValues().contains("Session drifted") }
      }
      try await waitUntil { renderedValues().filter { summaries.contains($0) }.count == 3 }
      let values = renderedValues()
      XCTAssertEqual(values.filter { summaries.contains($0) }, summaries, "Rendered row order in \(lens.rawValue)")
      for (summary, badge, kind, branch) in [
        (claim.summary, "Active", "Open", claim.branch), (drifted.summary, "Drifted", "Draft", drifted.branch),
        (stale.summary, "Stale", "Branch", stale.branch),
      ] {
        let start = try XCTUnwrap(values.firstIndex(of: summary))
        XCTAssertEqual(
          Array(values[(start + 1)...].prefix(3)), [badge, kind, branch], "Actual row badge, PR/branch kind and branch in \(lens.rawValue)")
      }
      XCTAssertTrue(values.contains("Not checked out"), "Verified checkout indicators must be rendered in \(lens.rawValue): \(values)")
      for (summary, expected) in [
        (claim.summary, ["Open", "Checks failing"]), (drifted.summary, ["Draft", "Checks pending"]), (stale.summary, []),
      ] {
        let start = try XCTUnwrap(values.firstIndex(of: summary))
        let end = values.indices.first { $0 > start && summaries.contains(values[$0]) } ?? values.endIndex
        let badges = values[(start + 1)..<end].filter { ["Open", "Draft", "Checks failing", "Checks pending"].contains($0) }
        XCTAssertEqual(badges, expected, "PR and check badges belong to \(summary) in \(lens.rawValue)")
      }
      let link = try XCTUnwrap(
        elements(panel).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Pull request" })
      XCTAssertEqual(stringValue(link, help), "Open Pull request in your browser")
      let destination = #selector(NSAccessibilityProtocol.accessibilityURL)
      XCTAssertTrue(link.responds(to: destination))
      XCTAssertEqual((link.perform(destination)?.takeUnretainedValue() as? URL)?.absoluteString, drifted.pullRequestURL)
      let numbered = try XCTUnwrap(
        elements(panel).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "PR #42" })
      XCTAssertEqual((numbered.perform(destination)?.takeUnretainedValue() as? URL)?.absoluteString, claim.pullRequestURL)
      if lens == .sessions {
        XCTAssertTrue(values.contains("Session stale"))
        XCTAssertTrue(values.contains("Session drifted"))
        XCTAssertTrue(values.contains("Terminal-Tool"))
        let fallback = try await button("session-dGVybWluYWwtdG9vbA==:c3RhbGUtc2Vzc2lvbg==", in: panel, host: host)
        XCTAssertEqual(stringValue(fallback, help), "Collapse Terminal-Tool session")
        XCTAssertEqual(values.filter { $0 == "Theme" }.count, 3, "Each session row carries its theme chip")
      } else {
        let owner = try await button("message-session-\(stale.id)", in: panel, host: host)
        XCTAssertEqual(
          stringValue(owner, #selector(NSAccessibilityProtocol.accessibilityLabel)),
          "Message Terminal-Tool · \(stale.sessionID.suffix(8)) · Terminal-Tool · \(stale.sessionID)")
      }
      for (filter, expected) in [(AttentionFilter.stale, stale.summary), (.drifted, drifted.summary), (.unclaimed, "")] {
        let control = try await button("sidebar-\(filter.rawValue.lowercased())", in: panel, host: host)
        press(control)
        try await waitUntil { renderedValues().filter { summaries.contains($0) } == (expected.isEmpty ? [] : [expected]) }
        XCTAssertEqual(renderedValues().filter { summaries.contains($0) }, expected.isEmpty ? [] : [expected])
        press(control)
        try await waitUntil { renderedValues().filter { summaries.contains($0) }.count == 3 }
      }
    }
  }

  func testActualRenderedStatusMenuUpdatesOnlySelectedClaimAcrossLenses() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeStatusMenu")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    let target = try registerWork(
      in: store, sessionID: "status-target", repositoryPath: fixture.directory.path, summary: "Native status target")
    let neighbor = try registerWork(
      in: store, sessionID: "status-neighbor", repositoryPath: fixture.directory.path, summary: "Native status neighbor")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    model.searchText = target.summary
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let nativeHost = try NativeControlHost(model: model, defaults: defaults)
    defer { nativeHost.close() }
    let host = try XCTUnwrap(nativeHost.view)
    var pendingError: (any Error)?
    do {
      for (lens, status, title) in [
        (WorkspaceLens.themes, WorkStatus.waiting, "Waiting"), (.repositories, .blocked, "Blocked"), (.sessions, .completed, "Completed"),
      ] {
        press(try await button("sidebar-\(lens.rawValue.lowercased())", in: nativeHost.panel, host: host))
        try await waitUntil {
          self.elements(nativeHost.panel).contains {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == target.summary
          }
        }
        let choices = try statusMenu(in: host)
        choices.update()
        let index = try XCTUnwrap(choices.items.firstIndex { $0.title == title })
        XCTAssertTrue(choices.items[index].isEnabled)
        choices.performActionForItem(at: index)
        try await waitUntil { (try? store.list().first { $0.id == target.id }?.status) == status }
        let committed = try store.list()
        XCTAssertEqual(committed.first { $0.id == target.id }?.status, status, "Actual \(lens.rawValue) menu callback")
        XCTAssertEqual(committed.first { $0.id == neighbor.id }, neighbor, "A menu must not mutate a neighboring claim")
        XCTAssertNil(model.errorMessage)
      }
    } catch { pendingError = error }
    nativeHost.close()
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }

  private func statusMenu(in host: NSView, cleanup: Bool = false, themeAction: String? = nil, requiredTitle: String? = nil) throws -> NSMenu
  {
    let window = try XCTUnwrap(host.window)
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    let nativeNow: () -> Date = { Date() }
    RunLoop.current.run(until: nativeNow().addingTimeInterval(0.25))
    for y in stride(from: CGFloat(8), to: host.bounds.height, by: 8) {
      for x in stride(from: CGFloat(12), to: host.bounds.width, by: 24) {
        let point = NSPoint(x: x, y: y)
        let event = try XCTUnwrap(
          NSEvent.mouseEvent(
            with: .rightMouseDown, location: host.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
            pressure: 1))
        var candidate: NSView? = host.hitTest(point) ?? host
        while let view = candidate {
          if let title = themeAction, let menu = (view as? NSPopUpButton)?.menu ?? view.menu ?? view.menu(for: event),
            menu.items.contains(where: { $0.title == title })
          {
            return menu
          }
          if cleanup, let menu = view.menu(for: event), menu.items.contains(where: { $0.title == "Clean Up…" }),
            requiredTitle.map({ title in menu.items.contains { $0.title == title } }) ?? true
          {
            return menu
          }
          if !cleanup, themeAction == nil, let menu = view.menu(for: event),
            let choices = menu.items.first(where: { $0.title == "Set Status" })?.submenu
          {
            return choices
          }
          candidate = view.superview
        }
      }
    }
    return try XCTUnwrap(nil as NSMenu?, "Acquire the requested native menu: \(themeAction ?? (cleanup ? "Clean Up…" : "Set Status"))")
  }

  private func accessibilityFrame(of control: NSObject) -> NSRect {
    let selector = NSSelectorFromString("accessibilityFrame")
    typealias Frame = @convention(c) (_ object: AnyObject, _ selector: Selector) -> NSRect
    return unsafeBitCast(control.method(for: selector), to: Frame.self)(control, selector)
  }

  private func renderedContextMenu(_ identifier: String, in host: NativeControlHost) async throws -> NSMenu {
    let view = try XCTUnwrap(host.view)
    let control = try await button(identifier, in: host.panel, host: view)
    try await waitUntil { !self.accessibilityFrame(of: control).isEmpty }
    let frame = accessibilityFrame(of: control)
    let location = host.panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
    let point = view.convert(location, from: nil)
    let event = try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: host.panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    var candidate = view.hitTest(point)
    while let current = candidate {
      if let menu = current.menu(for: event) { return menu }
      candidate = current.superview
    }
    return try XCTUnwrap(nil as NSMenu?, "Missing rendered context route \(identifier)")
  }

  private func assertPRChild(visible: Bool, after action: String, in panel: NSPanel, file: StaticString = #filePath, line: UInt = #line)
    async throws
  {
    func isVisible() -> Bool {
      elements(panel).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "PR #42" }
    }
    try await waitUntil(file: file, line: line) { isVisible() == visible }
    XCTAssertEqual(isVisible(), visible, "PR #42 child after \(action)", file: file, line: line)
  }

  private func button(_ identifier: String, in panel: NSPanel, host: NSView) async throws -> NSObject {
    let button = try await element(identifier, role: "AXButton", in: panel, host: host)
    XCTAssertTrue(button.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)), identifier)
    return button
  }

  private func element(_ identifier: String, role: String, in panel: NSPanel, host: NSView) async throws -> NSObject {
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    panel.displayIfNeeded()
    try await waitUntil {
      self.elements(panel).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier }
    }
    let matches = withoutToolbarItemViewers(
      elements(panel).filter { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier })
    XCTAssertEqual(matches.count, 1, identifier)
    let button = try XCTUnwrap(matches.first, identifier)
    XCTAssertEqual(stringValue(button, #selector(NSAccessibilityProtocol.accessibilityRole)), role, identifier)
    return button
  }

  private func press(_ button: NSObject) { _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress)) }

  private func elements(_ object: Any) -> [NSObject] {
    var visited: Set<ObjectIdentifier> = []
    func visit(_ object: Any) -> [NSObject] {
      guard let element = object as? NSObject, visited.insert(ObjectIdentifier(element)).inserted else { return [] }
      // SwiftUI sidebar rows are hosted by native outline cells outside its virtual AX children.
      var children: [Any] = []
      for selector in [#selector(NSAccessibilityProtocol.accessibilityChildren), #selector(NSAccessibilityProtocol.accessibilityContents)] {
        if element.responds(to: selector) { children += element.perform(selector)?.takeUnretainedValue() as? [Any] ?? [] }
      }
      if let view = element as? NSView { children += view.subviews }
      if let outline = element as? NSOutlineView {
        children += (0..<outline.numberOfRows).compactMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) }
      }
      return [element] + children.flatMap(visit)
    }
    return visit(object)
  }

  /// AppKit's toolbar item viewer reports the identifier of the control it hosts, so a toolbar button such as
  /// `claims-check-again` or `claims-review` is found twice. Drops a toolbar item viewer that is the accessibility
  /// parent of another match; every other duplicate still counts.
  private func withoutToolbarItemViewers(_ matches: [NSObject]) -> [NSObject] {
    let parent = #selector(NSAccessibilityProtocol.accessibilityParent)
    let parents = matches.compactMap { $0.responds(to: parent) ? $0.perform(parent)?.takeUnretainedValue() as? NSObject : nil }
    return matches.filter { match in !(NSStringFromClass(type(of: match)) == "NSToolbarItemViewer" && parents.contains { $0 === match }) }
  }

  private func stringValue(_ object: NSObject, _ selector: Selector) -> String? {
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as? String
  }
}

extension NativeControlAccessibilityTests {
  func testSendingFromNamedComposerRoutesTypedTextToSelectedInbox() async throws {
    let fixture = try MailboxFixture()
    let messages = MessagesModel(runtime: fixtureRuntime, store: fixture.store)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("compose-send").path))
    let host = try NativeControlHost(
      model: model, defaults: defaults,
      hostedContent: AnyView(SessionMessageComposer(model: messages, addressKey: fixture.recipientAddress.key)))
    defer { host.close() }
    let view = try XCTUnwrap(host.view)
    let send = try await button("compose.send", in: host.panel, host: view)
    try await waitUntil { messages.enabled && !messages.isLoading }
    let field = try await element("compose.text", role: "AXTextField", in: host.panel, host: view)
    let frame = accessibilityFrame(of: field)
    let location = host.panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
    var candidate = view.hitTest(view.convert(location, from: nil))
    while candidate != nil && !(candidate is NSTextField) { candidate = candidate?.superview }
    let textField = try XCTUnwrap(candidate as? NSTextField, "Locate the native message editor")
    textField.selectText(nil)
    let editor = try XCTUnwrap(textField.currentEditor() as? NSTextView)
    editor.insertText("Please review the export", replacementRange: editor.selectedRange())
    try await waitUntil { (send.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue == true }
    press(send)
    try await waitUntil { !messages.messages.isEmpty }
    let retained = try fixture.store.readInbox(address: fixture.recipientAddress)
    XCTAssertEqual(retained.map(\.text), ["Please review the export"])
    XCTAssertEqual(retained.first?.sender.key, SessionAddress.desktopUser.key)
    XCTAssertTrue(try fixture.store.readInbox(address: fixture.senderAddress).isEmpty)
  }
}

extension NativeControlAccessibilityTests {
  func testReadyReviewRenderedRefreshSelectionSubmissionAndExecutionLocking() async throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let head = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "feature/finished"], at: f.repository), as: UTF8.self))
    let api = ControlledReviewMerge(VerifiedMerge(branch: "feature/finished", head: head, mergedAt: fixtureRuntime.now()))
    let claims = try ["chosen", "changed", "unselected"].map { name in
      try registerWork(
        in: f.store, sessionID: name, repositoryPath: f.repository.path, branch: "feature/finished", summary: name,
        worktreePath: name == "changed" ? f.checkout.path : nil, pullRequestURL: "https://github.com/org/repo/pull/12")
    }
    let hidden = try registerWork(
      in: f.store, sessionID: "hidden", theme: "Hidden", repositoryPath: f.repository.path, branch: "feature/finished",
      pullRequestURL: "https://github.com/org/repo/pull/12")
    let failRead = TestDateProvider(.distantPast)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: f.store.databaseURL,
      testHooks: LogbookStoreTestHooks(snapshotRootsRead: {
        if failRead() == .distantFuture { throw LogbookError.invalid("Fixture snapshot failure") }
      }))
    let date = TestDateProvider(fixtureRuntime.now())
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ date() }), store: store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery(), reviewService: ClaimReviewService(merge: api.merge))
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: f.directory.appendingPathComponent("review-preferences").path))
    defaults.set(true, forKey: "pinnedThemesOnly")
    defaults.set(try JSONEncoder().encode([claims[0].theme]), forKey: "pinnedThemes")
    let host = try NativeControlHost(model: model, defaults: defaults)
    var pendingError: Error?
    do {
      let view = try XCTUnwrap(host.view)
      await api.holdNext()
      press(try await button("sidebar-ready to close", in: host.panel, host: view))
      try await waitUntil {
        model.checkingClaims
          && self.elements(host.panel).contains {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Checking linked pull requests…"
              || self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "Checking linked pull requests…"
          }
      }
      // Releasing before the held call arrives is a no-op that leaves the check waiting forever.
      try await awaitHeld(api)
      await api.release()
      try await waitUntil { !model.checkingClaims && model.readyCount == 4 }
      let firstCalls = await api.calls
      _ = try f.store.update(id: claims[0].id, summary: "Changed while filter stays visible")
      await model.refresh()
      try await waitUntil {
        !model.checkingClaims && model.readyCount == 4 && model.visibleItems.contains { $0.summary == "Changed while filter stays visible" }
      }
      let editedCalls = await api.calls
      XCTAssertGreaterThan(editedCalls, firstCalls, "The root task must react to changes in existing claim evidence")
      await api.set(nil)
      press(try await button("claims-check-again", in: host.panel, host: view))
      try await waitUntil { !model.checkingClaims && model.readyCount == 0 }
      // The view renders after the model settles, so the rendered text is awaited too.
      try await waitUntil {
        elements(host.panel).contains {
          stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "No claims ready to close"
        }
      }
      let checkedAgainCalls = await api.calls
      XCTAssertGreaterThan(checkedAgainCalls, editedCalls, "The rendered Check Again button rechecks GitHub")
      await api.set(VerifiedMerge(branch: "feature/finished", head: head, mergedAt: fixtureRuntime.now()))
      await model.refresh(recheckClaims: true)
      try await waitUntil { !model.checkingClaims && model.readyCount == 4 }
      let manualCalls = await api.calls
      XCTAssertGreaterThan(manualCalls, checkedAgainCalls, "The explicit model refresh path must reach GitHub again")
      await api.set(nil)
      date.set(date().addingTimeInterval(300))
      await model.refresh()
      try await waitUntil { !model.checkingClaims && model.readyCount == 0 }
      let periodicCalls = await api.calls
      XCTAssertGreaterThan(periodicCalls, manualCalls)
      await api.set(VerifiedMerge(branch: "feature/finished", head: head, mergedAt: fixtureRuntime.now()))
      press(try await button("claims-check-again", in: host.panel, host: view))
      try await waitUntil { !model.checkingClaims && model.readyCount == 4 }
      model.searchText = "chosen"
      _ = try await button("ready-cleanup-\(claims[0].id)", in: host.panel, host: view)
      let themeMenu = try await renderedContextMenu("theme-\(claims[0].theme)", in: host)
      themeMenu.performActionForItem(at: try XCTUnwrap(themeMenu.items.firstIndex { $0.title == "Archive Theme…" }))
      press(try await dialogButton("Clean Up First…"))
      let chosenScope = CleanupScope.reviewedClaims([
        CleanupTarget(repositoryPath: claims[0].repositoryPath, branch: claims[0].branch, reviewedHead: head)
      ])
      try await waitUntil { model.cleanupPresentation != nil && host.panel.attachedSheet != nil && !model.isPreparingCleanup }
      XCTAssertEqual(model.cleanupPresentation?.scope, chosenScope, "The archive shortcut must respect the current search")
      model.dismissCleanup()
      try await waitUntil { host.panel.attachedSheet == nil }
      model.searchText = ""
      press(try await button("claims-review", in: host.panel, host: view))
      try await waitUntil { host.panel.attachedSheet != nil }
      let sheet = try XCTUnwrap(host.panel.attachedSheet)
      func control(_ identifier: String) async throws -> NSObject {
        try await waitUntil {
          sheet.contentView?.layoutSubtreeIfNeeded()
          sheet.contentView?.displayIfNeeded()
          return self.elements(sheet).contains {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier
              && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
          }
        }
        return try XCTUnwrap(
          self.elements(sheet).first {
            self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier
              && $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress))
          })
      }
      let enabledSelector = #selector(NSAccessibilityProtocol.isAccessibilityEnabled)
      typealias Enabled = @convention(c) (_ object: AnyObject, _ selector: Selector) -> Bool
      func enabled(_ object: NSObject) -> Bool {
        unsafeBitCast(object.method(for: enabledSelector), to: Enabled.self)(object, enabledSelector)
      }
      func selected(_ object: NSObject) -> Bool {
        object.perform(#selector(NSAccessibilityProtocol.accessibilityValue))?.takeUnretainedValue() as? NSNumber == 1
      }
      XCTAssertFalse(
        elements(sheet).contains {
          stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "claims-select-\(hidden.id)"
        }, "Unpinned eligible claims are absent from the actual sheet")
      func hasText(_ text: String) -> Bool {
        elements(sheet).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == text }
      }
      XCTAssertTrue(hasText("0 of 3 selected"))
      var toggles: [NSObject] = []
      for item in claims { toggles.append(try await control("claims-select-\(item.id)")) }
      XCTAssertTrue(toggles.allSatisfy { !selected($0) })
      let initialSubmit = try await control("claims-submit")
      XCTAssertFalse(enabled(initialSubmit))
      press(try await control("claims-select-all"))
      try await waitUntil { toggles.allSatisfy(selected) && hasText("3 of 3 selected") }
      press(try await control("claims-clear"))
      try await waitUntil { toggles.allSatisfy { !selected($0) } && hasText("0 of 3 selected") }
      press(toggles[0])
      press(toggles[1])
      try await waitUntil { selected(toggles[0]) && selected(toggles[1]) && !selected(toggles[2]) && hasText("2 of 3 selected") }
      _ = try f.store.update(id: claims[1].id, summary: "Changed after review")
      await api.holdNext()
      press(try await control("claims-submit"))
      try await awaitHeld(api)
      let dismiss = try await control("claims-dismiss")
      let submit = try await control("claims-submit")
      let cleanup = try await control("claims-local-cleanup")
      let all = try await control("claims-select-all")
      let clear = try await control("claims-clear")
      try await waitUntil { !enabled(dismiss) && !enabled(submit) && toggles.allSatisfy { !enabled($0) } }
      XCTAssertFalse(enabled(all));
      XCTAssertFalse(enabled(clear))
      XCTAssertFalse(enabled(cleanup))
      press(cleanup)
      press(dismiss)
      press(toggles[2])
      try sendEscape(to: sheet)
      XCTAssertTrue(host.panel.attachedSheet === sheet)
      XCTAssertNil(model.cleanupPresentation)
      XCTAssertFalse(selected(toggles[2]))
      failRead.set(.distantFuture)
      await api.release()
      try await waitUntil { (try? f.store.item(id: claims[0].id).status) == .completed && enabled(dismiss) }
      XCTAssertTrue(try f.store.item(id: claims[1].id).status.isOpen)
      XCTAssertTrue(try f.store.item(id: claims[2].id).status.isOpen, "An unselected eligible row cannot be submitted")
      XCTAssertEqual(try f.store.item(id: hidden.id), hidden, "An unpinned eligible claim is never offered or completed")
      XCTAssertTrue(
        elements(sheet).contains { self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "1 closed · 1 skipped" })
      XCTAssertTrue(
        elements(sheet).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue))?.contains("Skipped — The claim was edited") == true
        })
      XCTAssertTrue(
        elements(sheet).contains {
          self.stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue))
            == "Claims were processed, but refreshing the logbook failed: Fixture snapshot failure"
        }, "The sheet retains the committed result and presents the refresh warning together")
      failRead.set(.distantPast)
      press(try await control("claims-local-cleanup"))
      try await waitUntil { model.cleanupPresentation != nil && !model.isPreparingCleanup }
      XCTAssertEqual(model.cleanupPresentation?.scope, chosenScope, "The skipped claim's checkout must be excluded")
      model.dismissCleanup()
      try await waitUntil { host.panel.attachedSheet == nil }
    } catch { pendingError = error }
    await api.release()
    host.close()
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }
}

extension NativeControlAccessibilityTests {
  private var forceRemovalWarning: String {
    "Force removal permanently discards modified and untracked files in the selected worktrees, including any further edits to the listed files. This cannot be undone."
  }

  private func find(_ identifier: String, in window: NSWindow, actionable: Bool = true) -> NSObject? {
    window.contentView?.layoutSubtreeIfNeeded()
    return elements(window).first {
      stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier
        && (!actionable || $0.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)))
    }
  }

  private func control(_ identifier: String, in window: NSWindow) async throws -> NSObject {
    try await waitUntil { find(identifier, in: window) != nil }
    return try XCTUnwrap(find(identifier, in: window), identifier)
  }

  // AppKit builds native sheet content for a hidden parent before attaching or ordering the sheet.
  private func sheet(containing identifier: String, above panel: NSWindow) async throws -> NSWindow {
    func matchingWindow() -> NSWindow? {
      NSApplication.shared.windows.first { $0 !== panel && !$0.isVisible && find(identifier, in: $0, actionable: false) != nil }
    }
    try await waitUntil { matchingWindow() != nil }
    return try XCTUnwrap(matchingWindow(), identifier)
  }

  private func cleanupSheet(for model: LogbookModel, above panel: NSWindow) async throws -> NSWindow {
    let presentation = try XCTUnwrap(model.cleanupPresentation)
    return try await sheet(containing: "cleanup-sheet-\(presentation.id)", above: panel)
  }

  private func renderedText(_ text: String, in window: NSWindow) -> Bool {
    window.contentView?.layoutSubtreeIfNeeded()
    return renderedText(text, in: elements(window))
  }

  private func renderedText(_ text: String, in descendants: [NSObject]) -> Bool {
    descendants.contains { element in
      let label = stringValue(element, #selector(NSAccessibilityProtocol.accessibilityLabel))
      return stringValue(element, #selector(NSAccessibilityProtocol.accessibilityValue)) == text || label == text
        || label?.components(separatedBy: ", ").contains(text) == true
    }
  }

  func testReadyCleanupRoutesFromClaimRowAndHeldReviewToExactPreview() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: fixture.repository)
    try fixture.addCheckout()
    try Data("cache/\n".utf8).write(to: fixture.repository.appendingPathComponent(".git/info/exclude"))
    let cache = fixture.checkout.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
    try Data("generated".utf8).write(to: cache.appendingPathComponent("output"))
    try runGit(["branch", "other-feature"], at: fixture.repository)
    let head = GitOutput.line(
      from: String(decoding: try fixtureGit(["rev-parse", "feature/finished"], at: fixture.repository), as: UTF8.self))
    let chosen = try registerWork(
      in: fixture.store, sessionID: "chosen", repositoryPath: fixture.repository.path, branch: "feature/finished",
      worktreePath: fixture.checkout.path, pullRequestURL: "https://github.com/org/repo/pull/1", pullRequestState: .open)
    let other = try registerWork(
      in: fixture.store, sessionID: "other", repositoryPath: fixture.repository.path, branch: "other-feature",
      pullRequestURL: "https://github.com/org/repo/pull/2")
    let absent = try registerWork(
      in: fixture.store, sessionID: "absent", repositoryPath: fixture.repository.path, branch: "removed",
      pullRequestURL: "https://github.com/org/repo/pull/3")
    let api = ControlledReviewMerge(VerifiedMerge(branch: chosen.branch, head: head, mergedAt: fixtureRuntime.now()))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery(),
      reviewService: ClaimReviewService { link in
        if link.number == 1 { return try await api.merge(link) }
        return VerifiedMerge(branch: link.number == 2 ? other.branch : absent.branch, head: head, mergedAt: fixtureRuntime.now())
      })
    await model.refresh()
    model.selectedAttention = .readyToClose
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("reviewed-cleanup-routes").path))
    let host = try NeverOrderedCleanupHost(model: model, defaults: defaults)
    defer { host.close() }
    let panel = host.panel

    func assertPreview(for claim: WorkItem, kinds: Set<LocalCleanupCandidate.Kind>, removeWorktree: Bool = false) async throws {
      try await waitUntil { model.cleanupPresentation != nil && !model.isPreparingCleanup }
      XCTAssertEqual(
        model.cleanupPresentation?.scope,
        .reviewedClaims([
          CleanupTarget(repositoryPath: claim.repositoryPath, branch: claim.branch, worktreePath: claim.worktreePath, reviewedHead: head)
        ]))
      XCTAssertEqual(Set(model.cleanupCandidates.map(\.kind)), kinds)
      XCTAssertEqual(model.cleanupCandidates.count, kinds.count)
      var sheet = try await cleanupSheet(for: model, above: panel)
      for candidate in model.cleanupCandidates {
        XCTAssertEqual(candidate.branch, claim.branch)
        _ = try await control("cleanup-select-\(candidate.id)", in: sheet)
      }
      if let worktree = model.cleanupCandidates.first(where: { $0.kind == .worktree }) {
        XCTAssertFalse(worktree.canSelect)
        XCTAssertEqual(worktree.ignoredPaths, ["cache/output"])
        press(try await control("cleanup-ignored-\(worktree.id)", in: sheet))
        try await waitUntil { renderedText(#""cache/output""#, in: sheet) }
        let branch = try XCTUnwrap(model.cleanupCandidates.first { $0.kind == .branch })
        press(try await control("cleanup-select-\(branch.id)", in: sheet))
        try await waitUntil { (find("cleanup-confirm", in: sheet)?.value(forKey: "accessibilityEnabled") as? NSNumber) == true }
        let include = try await control("cleanup-include-ignored", in: sheet)
        press(include)
        try await waitUntil { model.cleanupPresentation?.includeIgnoredFiles == true && !model.isPreparingCleanup }
        XCTAssertTrue(model.cleanupCandidates.allSatisfy(\.canSelect))
        sheet = try await cleanupSheet(for: model, above: panel)
        let confirm = try await control("cleanup-confirm", in: sheet)
        XCTAssertEqual(confirm.value(forKey: "accessibilityEnabled") as? NSNumber, false, "A changed preview needs a fresh selection")
        let refreshed = try await control("cleanup-select-\(worktree.id)", in: sheet)
        XCTAssertEqual(refreshed.value(forKey: "accessibilityEnabled") as? NSNumber, true)
        press(refreshed)
        try await waitUntil { (confirm.value(forKey: "accessibilityEnabled") as? NSNumber) == true }
        press(try await control("cleanup-confirm", in: sheet))
        let back = try await control("cleanup-confirmation-back", in: sheet)
        XCTAssertTrue(renderedText("Confirm Local Cleanup", in: sheet))
        XCTAssertNotNil(find("cleanup-confirmation-resources", in: sheet, actionable: false))
        XCTAssertNil(find("cleanup-discard-warning", in: sheet, actionable: false))
        XCTAssertFalse(renderedText(forceRemovalWarning, in: sheet))
        let warning = try XCTUnwrap(find("cleanup-ignored-warning", in: sheet, actionable: false))
        XCTAssertTrue(renderedText("The listed ignored files will also be removed.", in: sheet), "\(warning)")
        XCTAssertTrue(renderedText(try XCTUnwrap(worktree.path), in: sheet))
        XCTAssertTrue(renderedText(#""cache/output""#, in: sheet))
        XCTAssertFalse(renderedText(claim.branch, in: sheet))
        XCTAssertFalse(renderedText(other.branch, in: sheet))
        host.assertStayedUnshown()
        press(back)
        _ = try await control("cleanup-confirm", in: sheet)
        XCTAssertNil(find("cleanup-confirmation-back", in: sheet))
        XCTAssertTrue(model.cleanupResults.isEmpty)
        XCTAssertTrue(try fixture.branchExists())
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("output").path))
        host.assertStayedUnshown()
        if removeWorktree {
          press(try await control("cleanup-confirm", in: sheet))
          press(try await control("cleanup-confirmation-remove", in: sheet))
          try await waitUntil { !model.isExecutingCleanup && !model.cleanupResults.isEmpty }
          XCTAssertEqual(model.cleanupResults.map(\.id), [worktree.id])
          XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true])
          XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
          XCTAssertTrue(try fixture.branchExists())
          host.assertStayedUnshown()
        }
      }
      XCTAssertTrue(try fixture.store.item(id: chosen.id).status.isOpen)
      XCTAssertTrue(try fixture.store.item(id: other.id).status.isOpen)
      press(try await control("cleanup-dismiss", in: sheet))
      try await waitUntil { model.cleanupPresentation == nil }
      host.assertStayedUnshown()
    }
    try await waitUntil { model.readyCount == 3 }
    try await waitUntil { renderedText("No local branch", in: panel) }
    XCTAssertNil(find("ready-cleanup-\(absent.id)", in: panel))
    model.searchText = "chosen"
    try await waitUntil { renderedText("1 merged", in: panel) && renderedText("Merged", in: panel) }
    let popup = try XCTUnwrap(
      elements(panel).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityIdentifier() == "theme-actions-\(chosen.theme)" })
    let menu = try XCTUnwrap(popup.menu)
    menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Clean Up…" }))
    try await assertPreview(for: chosen, kinds: [.branch, .worktree])
    model.searchText = ""
    press(try await control("ready-cleanup-\(other.id)", in: panel))
    try await assertPreview(for: other, kinds: [.branch])
    await api.holdNext()
    async let checking: Void = model.checkReadyClaims()
    try await awaitHeld(api)
    XCTAssertTrue(model.checkingClaims)
    _ = try await control("ready-cleanup-\(chosen.id)", in: panel)
    let reviewButton = try await control("claims-review", in: panel)
    XCTAssertEqual(reviewButton.value(forKey: "accessibilityEnabled") as? NSNumber, true)
    press(reviewButton)
    let review = try await sheet(containing: "claims-select-\(chosen.id)", above: panel)
    press(try await control("claims-select-\(chosen.id)", in: review))
    try await waitUntil {
      (find("claims-local-cleanup", in: review)?.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue == true
    }
    press(try await control("claims-local-cleanup", in: review))
    try await assertPreview(for: chosen, kinds: [.branch, .worktree], removeWorktree: true)
    let responseHeld = await api.isHeld
    XCTAssertTrue(responseHeld)
    await api.release()
    await checking
    model.searchText = "chosen"
    model.selectedAttention = nil
    try await waitUntil { renderedText("1 open", in: panel) && renderedText("Open", in: panel) }
    let second = try MaintenanceFixture()
    defer { second.clean() }
    _ = try fixture.store.addWorkspace(path: second.directory.path)
    let sharedTheme = "Same branch in two repositories"
    for repository in [fixture.repository, second.repository] {
      _ = try registerWork(
        in: fixture.store, sessionID: repository.path, theme: sharedTheme, repositoryPath: repository.path, branch: chosen.branch)
    }
    model.showCleanup(.theme(sharedTheme))
    try await waitUntil { !model.isPreparingCleanup && model.cleanupCandidates.count == 2 }
    let sheet = try await cleanupSheet(for: model, above: panel)
    let selected = try XCTUnwrap(model.cleanupCandidates.first { $0.repositoryPath == canonicalPath(second.repository) })
    XCTAssertTrue(model.cleanupCandidates.allSatisfy { $0.canSelect && $0.kind == .branch && $0.branch == chosen.branch })
    press(try await control("cleanup-select-\(selected.id)", in: sheet))
    try await waitUntil { (find("cleanup-confirm", in: sheet)?.value(forKey: "accessibilityEnabled") as? NSNumber) == true }
    press(try await control("cleanup-confirm", in: sheet))
    _ = try await control("cleanup-confirmation-back", in: sheet)
    XCTAssertTrue(renderedText(chosen.branch, in: sheet))
    XCTAssertTrue(renderedText(canonicalPath(second.repository), in: sheet))
    XCTAssertFalse(renderedText(canonicalPath(fixture.repository), in: sheet))
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertTrue(try second.branchExists())
    press(try await control("cleanup-confirmation-remove", in: sheet))
    try await waitUntil { !model.isExecutingCleanup && model.cleanupResults.count == 1 }
    XCTAssertEqual(model.cleanupResults.map(\.repositoryPath), [canonicalPath(second.repository)])
    XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true])
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertFalse(try second.branchExists())
    press(try await control("cleanup-dismiss", in: sheet))
    try await waitUntil { model.cleanupPresentation == nil }
    host.assertStayedUnshown()
    await model.cancelActions()
  }

  func testNeverOrderedCleanupHostKeepsProhibitedActivationAndRestoresAccessibilityMode() throws {
    let fixture = try NativeOwnershipFixture(prefix: "CleanupHostLifecycle")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: NativeControlDiscovery(), harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    let application = NSApplication.shared
    let originalMode = try XCTUnwrap(NativeAccessibilityMode.value(in: application))
    let originallyVisible = Set(application.windows.filter(\.isVisible).map(ObjectIdentifier.init))
    defer { NativeAccessibilityMode.set(originalMode, in: application) }
    NativeAccessibilityMode.set(false, in: application)
    XCTAssertEqual(NativeAccessibilityMode.value(in: application), false)
    let host = try NeverOrderedCleanupHost(model: model, defaults: defaults)
    host.assertStayedUnshown()
    XCTAssertEqual(NativeAccessibilityMode.value(in: application), true)
    host.close()
    XCTAssertEqual(application.activationPolicy(), .prohibited)
    XCTAssertEqual(NativeAccessibilityMode.value(in: application), false, "Cleanup host restored the previous accessibility mode")
    XCTAssertFalse(host.panel.isVisible)
    XCTAssertFalse(application.isActive)
    XCTAssertEqual(Set(application.windows.filter(\.isVisible).map(ObjectIdentifier.init)), originallyVisible)
  }

  func testNeverOrderedDirtyWorktreeCleanupRendersExplicitForceConsent() async throws {
    try await runNeverOrderedDirtyWorktreeCleanup(throwWhileExecuting: false)
  }

  func testNeverOrderedDirtyWorktreeCleanupJoinsWorkerWhenControlCheckThrows() async throws {
    do {
      try await runNeverOrderedDirtyWorktreeCleanup(throwWhileExecuting: true)
      XCTFail("Expected the controlled error while cleanup was executing")
    } catch DirtyCleanupTestError.whileExecuting {}
  }

  private enum DirtyCleanupTestError: Error { case whileExecuting }

  private func runNeverOrderedDirtyWorktreeCleanup(throwWhileExecuting: Bool) async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let draft = fixture.checkout.appendingPathComponent("draft\nwith\ttab.txt")
    let ignored = fixture.checkout.appendingPathComponent("cache\nwith\ttab")
    let displayedDraft = #""draft\nwith\ttab.txt""#
    let displayedIgnored = #""cache\nwith\ttab""#
    try Data("uncommitted".utf8).write(to: fixture.checkout.appendingPathComponent("README.md"))
    try Data("new file".utf8).write(to: draft)
    try Data("cache*\n".utf8).write(to: fixture.repository.appendingPathComponent(".git/info/exclude"))
    try Data("generated".utf8).write(to: ignored)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("dirty-cleanup").path))
    let host = try NeverOrderedCleanupHost(model: model, defaults: defaults)
    defer { host.close() }
    let panel = host.panel
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    model.maintenance.beforeMutation = { _ in gate.pauseIfArmed() }
    do {
      model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished", worktreePath: fixture.checkout.path))
      try await waitUntil { !model.isPreparingCleanup && !model.cleanupCandidates.isEmpty }
      XCTAssertFalse(try XCTUnwrap(model.cleanupPresentation).discardLocalChanges)
      var dirtySheet = try await cleanupSheet(for: model, above: panel)
      let worktreeID = try XCTUnwrap(model.cleanupCandidates.first { $0.kind == .worktree }).id
      XCTAssertFalse(try XCTUnwrap(model.cleanupCandidates.first { $0.id == worktreeID }).canSelect)
      XCTAssertTrue(renderedText("Modified and untracked files", in: dirtySheet), "Ordinary preview wording")
      XCTAssertTrue(renderedText(#""README.md""#, in: dirtySheet), "Modified path in preview")
      XCTAssertTrue(renderedText(displayedDraft, in: dirtySheet), "Escaped untracked filename in preview")
      XCTAssertFalse(renderedText(draft.lastPathComponent, in: dirtySheet))
      press(try await control("cleanup-discard-changes", in: dirtySheet))
      try await waitUntil { model.cleanupPresentation?.discardLocalChanges == true && !model.isPreparingCleanup }
      XCTAssertFalse(try XCTUnwrap(model.cleanupCandidates.first { $0.id == worktreeID }).canSelect, "Ignored files still require consent")
      dirtySheet = try await cleanupSheet(for: model, above: panel)
      press(try await control("cleanup-include-ignored", in: dirtySheet))
      try await waitUntil { model.cleanupPresentation?.includeIgnoredFiles == true && !model.isPreparingCleanup }
      XCTAssertTrue(try XCTUnwrap(model.cleanupPresentation).discardLocalChanges)
      XCTAssertTrue(try XCTUnwrap(model.cleanupCandidates.first { $0.id == worktreeID }).canSelect)
      dirtySheet = try await cleanupSheet(for: model, above: panel)
      XCTAssertTrue(renderedText("Local changes will be permanently discarded", in: dirtySheet), "Force preview wording")
      XCTAssertTrue(renderedText(displayedDraft, in: dirtySheet))
      press(try await control("cleanup-ignored-\(worktreeID)", in: dirtySheet))
      XCTAssertTrue(renderedText(displayedIgnored, in: dirtySheet), "Escaped ignored filename in preview")
      XCTAssertFalse(renderedText(ignored.lastPathComponent, in: dirtySheet))
      press(try await control("cleanup-select-\(worktreeID)", in: dirtySheet))
      press(try await control("cleanup-confirm", in: dirtySheet))
      _ = try await control("cleanup-confirmation-back", in: dirtySheet)
      XCTAssertNotNil(find("cleanup-discard-warning", in: dirtySheet, actionable: false))
      XCTAssertTrue(renderedText(forceRemovalWarning, in: dirtySheet), "Force warning discloses permanent loss and later edits")
      XCTAssertTrue(renderedText("Force remove worktree", in: dirtySheet))
      let list = try XCTUnwrap(find("cleanup-confirmation-resources", in: dirtySheet, actionable: false) as? NSOutlineView)
      let rows = (0..<list.numberOfRows).compactMap { list.view(atColumn: 0, row: $0, makeIfNecessary: true) }.map(elements)
      for (path, ignored) in [(#""README.md""#, false), (displayedDraft, false), (displayedIgnored, true)] {
        let matches = rows.filter { renderedText(path, in: $0) }
        XCTAssertEqual(matches.count, 1, "Confirmation row for \(path)")
        let row = try XCTUnwrap(matches.first, "Confirmation row for \(path)")
        XCTAssertEqual(renderedText("Ignored", in: row), ignored, "Ignored category on the confirmation row for \(path)")
      }
      XCTAssertTrue(renderedText(canonicalPath(fixture.checkout), in: dirtySheet))
      host.assertStayedUnshown()
      press(try await control("cleanup-confirmation-back", in: dirtySheet))
      XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "new file")
      press(try await control("cleanup-discard-changes", in: dirtySheet))
      try await waitUntil { model.cleanupPresentation?.discardLocalChanges == false && !model.isPreparingCleanup }
      XCTAssertTrue(try XCTUnwrap(model.cleanupPresentation).includeIgnoredFiles)
      dirtySheet = try await cleanupSheet(for: model, above: panel)
      let resetConfirm = try await control("cleanup-confirm", in: dirtySheet)
      XCTAssertEqual(resetConfirm.value(forKey: "accessibilityEnabled") as? NSNumber, false)
      XCTAssertFalse(try XCTUnwrap(model.cleanupCandidates.first { $0.id == worktreeID }).canSelect)
      press(try await control("cleanup-discard-changes", in: dirtySheet))
      try await waitUntil { model.cleanupPresentation?.discardLocalChanges == true && !model.isPreparingCleanup }
      dirtySheet = try await cleanupSheet(for: model, above: panel)
      press(try await control("cleanup-select-\(worktreeID)", in: dirtySheet))
      press(try await control("cleanup-confirm", in: dirtySheet))
      let remove = try await control("cleanup-confirmation-remove", in: dirtySheet)
      XCTAssertEqual(stringValue(remove, #selector(NSAccessibilityProtocol.accessibilityLabel)), "Force Remove Selected Resources")
      do {
        gate.arm()
        defer { gate.resume.signal() }
        press(remove)
        try await waitUntil { gate.didEnter }
        XCTAssertTrue(model.isExecutingCleanup)
        let discardToggle = try await control("cleanup-discard-changes", in: dirtySheet)
        XCTAssertEqual(discardToggle.value(forKey: "accessibilityEnabled") as? NSNumber, false, "Force consent during execution")
        host.assertStayedUnshown()
        if throwWhileExecuting { throw DirtyCleanupTestError.whileExecuting }
      }
      try await waitUntil { !model.isExecutingCleanup && model.cleanupResults.count == 1 }
      XCTAssertEqual(model.cleanupResults.map(\.id), [worktreeID])
      XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true])
      let discardToggle = try await control("cleanup-discard-changes", in: dirtySheet)
      XCTAssertEqual(discardToggle.value(forKey: "accessibilityEnabled") as? NSNumber, false, "Force consent after execution")
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
      XCTAssertTrue(try fixture.branchExists())
      press(try await control("cleanup-dismiss", in: dirtySheet))
      try await waitUntil { model.cleanupPresentation == nil }
      model.showCleanup(.repository(fixture.repository.path))
      try await waitUntil { !model.isPreparingCleanup }
      XCTAssertFalse(try XCTUnwrap(model.cleanupPresentation).discardLocalChanges)
      XCTAssertFalse(try XCTUnwrap(model.cleanupPresentation).includeIgnoredFiles)
      model.dismissCleanup()
      host.assertStayedUnshown()
    } catch {
      await model.cancelActions()
      if error is DirtyCleanupTestError {
        XCTAssertFalse(model.isExecutingCleanup, "Cleanup worker joined before the controlled error escaped")
        if model.isExecutingCleanup { await model.cancelActions() }
        host.assertStayedUnshown()
      }
      throw error
    }
    await model.cancelActions()
  }

  func testNeverOrderedReviewCleanupButtonRequestsOnlySelectedClaimsWithLocalBranches() async throws {
    let fixture = try MailboxFixture()
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery())
    let link = try XCTUnwrap(GitHubPullLink("https://github.com/org/repo/pull/7"))
    let row = ReviewedClaim(item: fixture.sender, link: link, mergedHead: "reviewed-tip", localHead: "reviewed-tip")
    let absent = ReviewedClaim(item: fixture.recipient, link: link, mergedHead: "other-tip", localHead: nil)
    var requested: CleanupScope?
    let view = NSHostingView(
      rootView: ClaimReviewSheet(model: model, review: ClaimReviewSelection(rows: [row, absent], roots: [])) { requested = $0 }.frame(
        width: 760, height: 460
      ).environment(\.accessibilityEnabled, true))
    view.setFrameSize(NSSize(width: 760, height: 460))
    func control(_ id: String) -> NSObject? {
      view.layoutSubtreeIfNeeded()
      return elements(view).first { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == id }
    }
    func cleanupEnabled() -> Bool? {
      let selector = #selector(NSAccessibilityProtocol.isAccessibilityEnabled)
      guard let button = control("claims-local-cleanup"), button.responds(to: selector) else { return nil }
      typealias Enabled = @convention(c) (AnyObject, Selector) -> Bool
      return unsafeBitCast(button.method(for: selector), to: Enabled.self)(button, selector)
    }
    try await waitUntil { cleanupEnabled() == false }
    press(try XCTUnwrap(control("claims-select-all")))
    try await waitUntil { cleanupEnabled() == true }
    press(try XCTUnwrap(control("claims-local-cleanup")))
    try await waitUntil { requested != nil }
    XCTAssertEqual(
      requested,
      .reviewedClaims([
        CleanupTarget(
          repositoryPath: row.item.repositoryPath, branch: row.item.branch, worktreePath: row.item.worktreePath, reviewedHead: row.localHead
        )
      ]))
    XCTAssertNil(view.window)
    XCTAssertTrue(try fixture.store.item(id: row.id).status.isOpen)
  }

  func testNeverOrderedVerificationIssuesShowOnlyAffectedRepositoriesBranchesAndReasons() async throws {
    let fixture = try MailboxFixture()
    let affected = fixture.sender
    var healthy = fixture.recipient
    healthy.repositoryName = "Healthy repository fixture"
    let view = NSHostingView(
      rootView: ClaimReviewIssuesView(items: [affected, healthy], issues: [affected.id: "Fixture verification failure"]).frame(
        width: 560, height: 400
      ).environment(\.accessibilityEnabled, true))
    defer { view.removeFromSuperview() }
    view.setFrameSize(NSSize(width: 560, height: 400))
    func hasText(_ text: String) -> Bool {
      view.layoutSubtreeIfNeeded()
      return elements(view).contains { stringValue($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == text }
    }
    try await waitUntil { hasText("Fixture verification failure") }
    XCTAssertNil(view.window, "The fixture never creates or orders a window")
    XCTAssertTrue(hasText(affected.repositoryName))
    XCTAssertTrue(hasText(affected.branch))
    XCTAssertFalse(hasText(healthy.branch))
    XCTAssertFalse(hasText(healthy.repositoryName))
  }
}

extension NativeControlAccessibilityTests {
  func testVerificationIssuesRemainAvailableDuringUnmatchedSearch() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: fixture.repository)
    _ = try registerWork(
      in: fixture.store, sessionID: "issue", repositoryPath: fixture.repository.path, branch: "feature/finished",
      pullRequestURL: "https://github.com/org/repo/pull/12")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: NativeControlDiscovery(),
      harnessActivityDiscovery: NativeControlHarnessDiscovery(),
      reviewService: ClaimReviewService(merge: { _ in throw LogbookError.invalid("Fixture issue for search") }))
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("issue-search-preferences").path))
    let content = activityView(model: model, preferences: defaults)
    XCTAssertFalse(content.showsVerificationIssues)
    model.selectedAttention = .readyToClose
    XCTAssertTrue(model.claimReview.issues.isEmpty)
    XCTAssertFalse(content.showsVerificationIssues)
    await model.checkReadyClaims()
    XCTAssertFalse(model.claimReview.issues.isEmpty)
    XCTAssertFalse(model.hasVisibleContent)
    XCTAssertTrue(content.showsVerificationIssues)
    model.searchText = "unmatched-search-fixture"
    XCTAssertTrue(model.isSearching)
    XCTAssertFalse(model.hasVisibleContent)
    XCTAssertTrue(content.showsVerificationIssues, "The actual toolbar presentation keeps verification issues available during search")
    model.selectedAttention = nil
    XCTAssertFalse(content.showsVerificationIssues)
  }
}
