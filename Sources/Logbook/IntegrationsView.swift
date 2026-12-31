import SwiftUI

package struct IntegrationsSettingsView: View {
  @Bindable var model: HarnessIntegrationModel

  package init(model: HarnessIntegrationModel) { self.model = model }

  package var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      VStack(alignment: .leading, spacing: 5) {
        Text("Harness Integrations").font(.title2.weight(.semibold))
        Text("Let coding sessions maintain their logbook entries and report local activity automatically.").foregroundStyle(.secondary)
      }

      IntegrationList(model: model)

      Label {
        Text(
          "Activity hooks retain only session identity and local activity. Grok’s full event is processed locally; other fields are ignored."
        )
      } icon: {
        Image(systemName: "hand.raised.fill")
      }.font(.caption).foregroundStyle(.secondary)

      Spacer(minLength: 0)
    }.padding(24).frame(width: 620, height: 560).task { await model.refresh() }
  }
}

package struct HarnessOnboardingView: View {
  @Bindable var model: HarnessIntegrationModel
  let finish: () -> Void

  package init(model: HarnessIntegrationModel, finish: @escaping () -> Void) {
    self.model = model
    self.finish = finish
  }

  package var body: some View {
    VStack(spacing: 22) {
      Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
      VStack(spacing: 6) {
        Text("Connect Your Coding Sessions").font(.title2.weight(.semibold))
        Text("Install the Logbook integration for each harness you use. You can change this later in Settings.").multilineTextAlignment(
          .center
        ).foregroundStyle(.secondary).frame(maxWidth: 500)
      }

      IntegrationList(model: model)

      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Label(
            "Activity hooks retain only session identity and local activity. Grok’s full event is processed locally; other fields are ignored.",
            systemImage: "hand.raised.fill")
          Text("New sessions pick up the integration; the desktop app can remain closed.")
        }.font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Done") { finish() }.keyboardShortcut(.defaultAction)
      }
    }.padding(26).frame(width: 650).task { await model.refresh() }.interactiveDismissDisabled()
  }
}

private struct IntegrationList: View {
  @Bindable var model: HarnessIntegrationModel

  var body: some View {
    VStack(spacing: 0) {
      ForEach(Array(HarnessKind.allCases.enumerated()), id: \.element.id) { index, harness in
        IntegrationRow(harness: harness, status: model.status(for: harness)) { model.install(harness) }
        if index < HarnessKind.allCases.count - 1 { Divider().padding(.leading, 62) }
      }
    }.background(.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous)).overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.separator.opacity(0.55))
    }
  }
}

struct IntegrationRow: View {
  let harness: HarnessKind
  let status: HarnessIntegrationStatus
  let install: () -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 14) {
      Image(systemName: harness.symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(.tint).frame(width: 38, height: 38)
        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

      VStack(alignment: .leading, spacing: 5) {
        Text(harness.displayName).font(.headline)
        HStack(spacing: 5) {
          statusIndicator
          Text(status.title).font(.subheadline.weight(.medium))
        }.foregroundStyle(statusColor)
        if let detail = status.detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        if harness == .grok {
          Text("Installation trusts the bundled MCP connection and activity hook in Grok.").font(.caption).foregroundStyle(.secondary)
        }
        if harness == .codex, case .installed = status {
          Text("Review and approve the bundled activity hook in Codex when prompted.").font(.caption).foregroundStyle(.secondary)
        }
      }

      Spacer(minLength: 12)
      if status == .checking || status == .installing {
        ProgressView().controlSize(.small).padding(.top, 10)
      } else if let title = status.actionTitle {
        Button(harness == .grok ? "\(title) & Trust" : title, action: install).buttonStyle(.borderedProminent).controlSize(.small).padding(
          .top, 6)
      }
    }.padding(14)
  }

  @ViewBuilder private var statusIndicator: some View {
    switch status {
    case .checking, .installing: EmptyView()
    case .installed: Image(systemName: "checkmark.circle.fill")
    case .disabled: Image(systemName: "pause.circle.fill")
    case .updateAvailable: Image(systemName: "arrow.down.circle.fill")
    case .repairNeeded: Image(systemName: "wrench.and.screwdriver.fill")
    case .harnessNotFound: Image(systemName: "minus.circle.fill")
    case .notInstalled: Image(systemName: "circle")
    case .failed: Image(systemName: "exclamationmark.triangle.fill")
    }
  }

  private var statusColor: Color {
    switch status {
    case .installed: .green
    case .updateAvailable, .disabled, .repairNeeded: .orange
    case .failed: .red
    default: .secondary
    }
  }
}
