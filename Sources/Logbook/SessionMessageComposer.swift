import LogbookCore
import SwiftUI

package struct SessionMessageComposer: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openWindow) private var openWindow
  @Environment(\.logbookSessionTitle) private var discoveredTitle
  @Bindable private var model: MessagesModel
  @State private var selectedKey: String
  @State private var draft = ""
  @State private var requestID = UUID().uuidString
  @State private var sending = false
  @State private var ready = false
  @State private var action: MessagesModel.Action = .refresh
  @State private var revision = 0
  private let targeted: Bool

  package init(model: MessagesModel, addressKey: String) {
    self.model = model
    _selectedKey = State(initialValue: addressKey)
    targeted = !addressKey.isEmpty
  }

  private var recipient: MailboxContact? { model.contacts.first { $0.address.key == selectedKey } }

  package var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let contact = recipient, targeted {
        LabeledContent("To", value: contactLabel(contact))
      } else if !targeted {
        Picker("To", selection: $selectedKey) {
          Text("Choose a session").tag("")
          ForEach(model.contacts, id: \.workID) { contact in Text(contactLabel(contact)).tag(contact.address.key) }
        }.accessibilityIdentifier("compose.recipient")
      }
      if ready && !model.enabled {
        Text("Enable messaging in Session Messages to send a message.")
      } else if ready && targeted && recipient == nil {
        Text("This session has no connected inbox. Have it open its inbox in Logbook.")
      } else if ready && model.contacts.isEmpty {
        Text("No sessions have connected an inbox.")
      }
      if let contact = recipient {
        Text(contact.address.sessionID).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
      }
      TextField("Message", text: $draft, axis: .vertical).lineLimit(4...10).textFieldStyle(.roundedBorder).accessibilityIdentifier(
        "compose.text")
      if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Button("Refresh") { request(.refresh) }.accessibilityIdentifier("compose.refresh")
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Send") {
          guard !sending, let recipient else { return }
          sending = true
          request(.send(recipient, draft, requestID))
        }.keyboardShortcut(.return, modifiers: .command).accessibilityIdentifier("compose.send").disabled(
          !ready || !model.enabled || recipient == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || draft.utf8.count > LogbookStore.maximumMessageBytes || model.isLoading)
      }
    }.padding(20).frame(minWidth: 400, minHeight: 240).disabled(sending).task(id: revision) {
      let pending = action
      action = .refresh
      let sent = await model.perform(pending)
      guard !Task.isCancelled else { return }
      ready = true
      sending = false
      if sent != nil {
        openWindow(id: "messages")
        dismiss()
      }
    }
  }

  private func request(_ action: MessagesModel.Action) {
    self.action = action
    revision += 1
  }

  private func contactLabel(_ contact: MailboxContact) -> String {
    "\(contact.sessionTitle ?? discoveredTitle(contact.address) ?? contact.summary) · \(contact.address.harness.displayHarnessName) · \(contact.address.sessionID.suffix(8))"
  }
}

extension OpenWindowAction {
  @MainActor func composeMessage(toHarness harness: String, sessionID: String) {
    self(id: "compose-message", value: SessionAddress(harness: harness, sessionID: sessionID).key)
  }
}
