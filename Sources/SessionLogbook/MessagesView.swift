import Foundation
import LogbookCore
import Observation
import SwiftUI

private struct LogbookSessionTitleKey: EnvironmentKey {
  static let defaultValue: @MainActor @Sendable (SessionAddress) -> String? = { _ in nil }
}

package extension EnvironmentValues {
  var logbookSessionTitle: @MainActor @Sendable (SessionAddress) -> String? {
    get { self[LogbookSessionTitleKey.self] }
    set { self[LogbookSessionTitleKey.self] = newValue }
  }
}

@MainActor @Observable package final class MessagesModel {
  enum Action { case refresh, enable(Bool), wake(WakeHarness, Bool), test(String), send(MailboxContact, String, String), clear }
  private let sleep: @Sendable (_ duration: Duration) async throws -> Void
  private var pending: Task<String?, Never>?
  private var actionCount = 0
  private let store: LogbookStore
  private let queueCodex: @Sendable (_ sessionID: String, _ notice: String) throws -> Bool
  private let startCodexDaemon: @Sendable () throws -> Void
  var wakeHarnesses: Set<WakeHarness> = []
  var contacts: [MailboxContact] = []
  var testID: String?
  var sentConversationID: String?
  var enabled = false
  var messages: [SessionMessage] = []
  var error: String?
  var isLoading = false

  package init(
    runtime: LogbookRuntime, store: LogbookStore, startCodexDaemon: @escaping @Sendable () throws -> Void = {},
    queueCodex: @escaping @Sendable (_ sessionID: String, _ notice: String) throws -> Bool = { _, _ in false }
  ) {
    self.sleep = runtime.sleep
    self.store = store
    self.queueCodex = queueCodex
    self.startCodexDaemon = startCodexDaemon
  }

  @discardableResult func perform(_ action: Action) async -> String? {
    let previous = pending
    actionCount += 1
    isLoading = true
    let operation = Task {
      _ = await previous?.value
      guard !Task.isCancelled else { return nil as String? }
      return await apply(action)
    }
    pending = operation
    let sent = await withTaskCancellationHandler {
      await operation.value
    } onCancel: {
      operation.cancel()
    }
    actionCount -= 1
    isLoading = actionCount != 0
    if actionCount == 0 { pending = nil }
    return sent
  }

  private func apply(_ action: Action) async -> String? {
    var sent: SessionMessage?
    do {
      let store = store
      let startDaemon = startCodexDaemon
      let queue = queueCodex
      switch action {
      case .test(let workID):
        sent = try await ownedBackgroundTask { try store.sendWakeTest(toWorkID: workID) }
        testID = sent?.id
      case .send(let contact, let text, let requestID):
        sent = try await ownedBackgroundTask {
          try store.sendUserMessage(toWorkID: contact.workID, recipient: contact.address, text: text, requestID: requestID)
        }
      default: break
      }
      if let sent {
        messages.removeAll { $0.id == sent.id };
        messages.insert(sent, at: 0)
      }
      let message = sent
      let snapshot = try await ownedBackgroundTask {
        switch action {
        case .refresh: break
        case .enable(let enabled): try store.setMessagingEnabled(enabled)
        case .wake(let harness, let enabled):
          if enabled && harness == .codex { try startDaemon() }
          try store.setAutomaticWake(enabled, for: harness)
        case .test, .send:
          if let message, message.recipient.harness == WakeHarness.codex.rawValue { try store.deliverCodexMessage(message, queue: queue) }
        case .clear: try store.clearMessages()
        }
        return try store.mailboxSnapshot()
      }
      wakeHarnesses = snapshot.wakeHarnesses
      contacts = snapshot.contacts
      enabled = snapshot.enabled
      messages = snapshot.messages.reversed()
      error = nil
    } catch is CancellationError {} catch { self.error = error.localizedDescription }
    if !Task.isCancelled, case .send = action, let sent { sentConversationID = sent.conversationID }
    return sent?.id
  }

  func pollReceipt(id: String) async {
    for _ in 0..<30 {
      guard !Task.isCancelled, testID == id, enabled, let message = messages.first(where: { $0.id == id }), message.acknowledgedAt == nil,
        message.deliveryState != .unavailable, error == nil
      else { return }
      do {
        try await sleep(.seconds(2));
        try Task.checkCancellation()
      } catch { return }
      guard testID == id, enabled, error == nil else { return }
      await perform(.refresh)
    }
  }

}

struct MessageConversation: Identifiable {
  let id: String
  let latest: SessionMessage
  let first: SessionMessage
  let transcript: [SessionMessage]

  // The store supplies reverse insertion order even when timestamps tie.
  static func grouped(newestFirst messages: [SessionMessage]) -> [Self] {
    var grouped = Dictionary(grouping: messages, by: \.conversationID)
    return messages.compactMap { latest in
      guard let reversed = grouped.removeValue(forKey: latest.conversationID), let first = reversed.last else { return nil }
      return Self(id: latest.conversationID, latest: latest, first: first, transcript: reversed.reversed())
    }
  }
}

package struct MessagesView: View {
  @Environment(\.openWindow) private var openWindow
  @Environment(\.logbookSessionTitle) private var discoveredTitle
  @Bindable var model: MessagesModel
  @State private var action: MessagesModel.Action = .refresh
  @State private var revision = 0
  @State private var confirmClear = false
  @State private var selection: String?
  @State private var showMailboxInfo = false
  @State private var showParticipants = false

  package init(model: MessagesModel) { self.model = model }

  package var body: some View {
    let conversations = MessageConversation.grouped(newestFirst: model.messages)
    let current = conversations.first { $0.id == selection } ?? conversations.first
    VStack(spacing: 0) {
      if let error = model.error {
        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled).frame(
          maxWidth: .infinity, alignment: .leading
        ).padding(10)
        Divider()
      }
      if let current {
        HSplitView {
          conversationList(conversations, selectedID: current.id)
          transcript(current)
        }
      } else {
        ContentUnavailableView(
          model.enabled ? "No conversations yet" : "Session messaging is off", systemImage: "bubble.left.and.bubble.right",
          description: Text(
            model.enabled ? "Choose New Message to write to a connected session." : "Turn on messaging below to connect session inboxes.")
        ).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      Divider()
      HStack(spacing: 12) {
        Toggle("Allow communication between sessions", isOn: Binding(get: { model.enabled }, set: { request(.enable($0)) }))
          .accessibilityIdentifier("messaging.enabled")
        Button("Mailbox information", systemImage: "info.circle") { showMailboxInfo.toggle() }.labelStyle(.iconOnly).buttonStyle(
          .borderless
        ).help("Messaging and retention").popover(isPresented: $showMailboxInfo) {
          VStack(alignment: .leading, spacing: 8) {
            Text("Messaging and retention").font(.headline)
            Text("Messages expire after 7 days. Resolved conversations are removed after 24 hours. Each inbox holds up to 100 messages.")
            Text("Choose automatic wake-up for each harness in Settings. Waking a session can use its model quota.")
          }.font(.callout).padding(16).frame(width: 300)
        }
        Spacer()
        Button("Clear Messages…", systemImage: "trash", role: .destructive) { confirmClear = true }.labelStyle(.iconOnly).buttonStyle(
          .borderless
        ).help("Clear all messages…").accessibilityIdentifier("messaging.clear").disabled(model.messages.isEmpty)
      }.padding(.horizontal, 16).padding(.vertical, 9).disabled(model.isLoading)
    }.frame(minWidth: 640, minHeight: 440).onChange(of: conversations.map(\.id), initial: true) { _, ids in
      if selection.map(ids.contains) != true { selection = ids.first }
    }.onChange(of: model.sentConversationID) { _, id in if let id { selection = id } }.toolbar {
      Button("Refresh", systemImage: "arrow.clockwise") { request(.refresh) }.help("Refresh messages").disabled(model.isLoading)
      Button("New Message…", systemImage: "square.and.pencil") { openWindow(id: "compose-message", value: "") }.help("New message")
        .disabled(!model.enabled || model.isLoading)
    }.task(id: revision) {
      let pending = action
      action = .refresh
      await model.perform(pending)
    }.confirmationDialog("Delete all retained messages?", isPresented: $confirmClear) {
      Button("Clear Messages", role: .destructive) { request(.clear) }
    } message: {
      Text("This removes unread messages too. Sessions keep their inbox connections.")
    }
  }

  private func conversationList(_ conversations: [MessageConversation], selectedID: String) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Conversations").font(.headline).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 12)
      List(selection: Binding(get: { selectedID }, set: { selection = $0 })) {
        ForEach(conversations) { conversation in
          let message = conversation.latest
          VStack(alignment: .leading, spacing: 5) {
            Text(threadTitle(conversation.first)).font(.headline).lineLimit(2)
            Text(message.text).lineLimit(2).font(.callout).foregroundStyle(.secondary)
            Text(message.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).tag(conversation.id)
        }
      }.listStyle(.sidebar)
    }.frame(minWidth: 185, idealWidth: 255, maxWidth: 335)
  }

  private func transcript(_ conversation: MessageConversation) -> some View {
    let last = conversation.latest
    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(threadTitle(conversation.first)).font(.title2.weight(.semibold)).lineLimit(2).accessibilityIdentifier("messaging.title")
          Spacer()
          Button("Conversation participants", systemImage: "person.2") { showParticipants.toggle() }.labelStyle(.iconOnly).buttonStyle(
            .borderless
          ).help("Conversation participants").popover(isPresented: $showParticipants) {
            VStack(alignment: .leading, spacing: 12) {
              ForEach([last.sender, last.recipient], id: \.key) { address in
                VStack(alignment: .leading, spacing: 3) {
                  Text(displayName(address)).font(.headline)
                  Text(address.harness.displayHarnessName).font(.caption).foregroundStyle(.secondary)
                  Text(address.sessionID).font(.caption.monospaced()).textSelection(.enabled)
                }
              }
            }.padding(16)
          }
        }
        Text("Expires \(last.removalDeadline.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
      }.padding(.horizontal, 22).padding(.vertical, 14)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          ForEach(conversation.transcript) { message in
            let mine = message.sender.key == SessionAddress.desktopUser.key
            VStack(alignment: .leading, spacing: 7) {
              HStack(alignment: .firstTextBaseline) {
                Label(displayName(message.sender), systemImage: mine ? "person.crop.circle" : "terminal").font(.headline).help(
                  message.sender.sessionID)
                Spacer(minLength: 6)
                Text(message.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(
                  .secondary)
              }
              Text(verbatim: message.text).accessibilityIdentifier("messaging.body.\(message.id)").textSelection(.enabled).lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12).background(
                  mine ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
              Text(receipt(message)).accessibilityIdentifier("messaging.receipt.\(message.id)").font(.caption).foregroundStyle(.secondary)
            }
          }
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
      }.id(last.conversationID)
    }.frame(minWidth: 335, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func threadTitle(_ message: SessionMessage) -> String {
    if message.sender.key == SessionAddress.desktopUser.key { return displayName(message.recipient) }
    if message.recipient.key == SessionAddress.desktopUser.key { return displayName(message.sender) }
    return "\(displayName(message.sender)) ↔ \(displayName(message.recipient))"
  }

  private func displayName(_ address: SessionAddress) -> String {
    if address.key == SessionAddress.desktopUser.key { return "You" }
    if address.harness == "session-logbook" && address.sessionID == "mcp-wake-test" { return "Wake-up test" }
    return model.contacts.first { $0.address.key == address.key }?.sessionTitle ?? discoveredTitle(address)
      ?? "\(address.harness.displayHarnessName) · \(address.sessionID.suffix(8))"
  }

  private func receipt(_ message: SessionMessage) -> String {
    if message.resolvedAt != nil { return "Resolved" }
    if message.acknowledgedAt != nil { return "Acknowledged" }
    switch message.deliveryState {
    case .queued: return "Queued"
    case .attempted: return "Delivery attempted"
    case .notified: return "Session notified"
    case .queueAccepted: return "Wake request accepted"
    case .unavailable: return "Wake-up unavailable"
    case .uncertain: return "Delivery unconfirmed"
    }
  }

  private func request(_ action: MessagesModel.Action) {
    self.action = action
    revision += 1
  }
}
