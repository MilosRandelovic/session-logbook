import LogbookCore
import SwiftUI

package struct WakeSettingsView: View {
  @Bindable var model: MessagesModel
  @State private var action: MessagesModel.Action = .refresh
  @State private var revision = 0

  package init(model: MessagesModel) { self.model = model }

  package var body: some View {
    Form {
      Section { Toggle("Allow communication between sessions", isOn: Binding(get: { model.enabled }, set: { request(.enable($0)) })) }
      Section("Automatically wake sessions for incoming messages") {
        Text("Claiming work connects eligible sessions to their inboxes.").font(.caption)
        wakeToggle(.codex, title: "Codex")
        Text("Starts the local Codex daemon. Allow inbox access and acknowledgement in Codex for unattended delivery.").font(.caption)
        wakeToggle(.claudeCode, title: "Claude Code")
        Text("Start Claude Code with the Session Logbook channel enabled. Managed organizations must allow channels.").font(.caption)
        wakeToggle(.grok, title: "Grok")
        Text("Grok starts an inbox monitor when it claims work. Allow the monitor and inbox tools for unattended delivery.").font(.caption)
      }.disabled(!model.enabled)
      Section("Test wake-up") {
        let targets = model.contacts.filter { $0.delivery != .pull }
        Menu("Send test to session…") {
          ForEach(targets, id: \.workID) { target in
            Button("\(target.address.harness) · \(target.summary) · \(target.address.sessionID)") { request(.test(target.workID)) }
          }
        }.disabled(!model.enabled || targets.isEmpty)
        if let id = model.testID {
          if let message = model.messages.first(where: { $0.id == id }) {
            if let date = message.acknowledgedAt {
              Text("Acknowledged at \(date.formatted(date: .omitted, time: .standard)).")
            } else {
              Text("Awaiting recipient acknowledgement · \(message.deliveryState.rawValue)")
            }
          } else {
            Text("Test message expired or cleared.")
          }

        } else if targets.isEmpty {
          Text("Claim work in an enabled harness to make a session available here.").font(.caption)
        }
        Button("Refresh sessions and receipts") { request(.refresh) }.accessibilityIdentifier("wake.refresh")
      }
      if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
    }.formStyle(.grouped).frame(width: 620, height: 520).disabled(model.isLoading).task(id: revision) {
      let pending = action
      action = .refresh
      let sent = await model.perform(pending)
      guard case .test = pending, model.error == nil, let id = sent else { return }
      await model.pollReceipt(id: id)
    }
  }

  private func wakeToggle(_ harness: WakeHarness, title: String) -> some View {
    Toggle(title, isOn: Binding(get: { model.wakeHarnesses.contains(harness) }, set: { request(.wake(harness, $0)) }))
  }

  private func request(_ action: MessagesModel.Action) {
    self.action = action
    revision += 1
  }
}
