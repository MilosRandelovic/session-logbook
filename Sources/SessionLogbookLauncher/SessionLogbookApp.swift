import AppKit
import LogbookLive
import SessionLogbook
import SwiftUI

@main struct SessionLogbookApp: App {
  @State private var model = LiveDependencies.makeModel()
  @State private var messages = LiveDependencies.makeMessages()
  @State private var integrations = LiveDependencies.makeIntegrations()
  @AppStorage("didOfferHarnessIntegrations") private var didOfferHarnessIntegrations = false
  @State private var showIntegrationOnboarding = false

  init() {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    guard environment["SESSION_LOGBOOK_SNAPSHOT_PATH"] != nil else { return }
    switch environment["SESSION_LOGBOOK_SNAPSHOT_APPEARANCE"] {
    case "light": NSApplication.shared.appearance = NSAppearance(named: .aqua)
    case "dark": NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    default: break
    }
    #endif
  }

  var body: some Scene {
    WindowGroup("Session Logbook") { appContent }.defaultSize(width: 1_080, height: 720).commands { SessionLogbookCommands(model: model) }

    Window("About Session Logbook", id: "about") { AboutView(metadata: LiveDependencies.appMetadata) }.windowResizability(.contentSize)
      .defaultPosition(.center)

    Window("Session Messages", id: "messages") { MessagesView(model: messages).environment(\.logbookSessionTitle, model.title(for:)) }
      .defaultSize(width: 940, height: 600)

    WindowGroup("Message Session", id: "compose-message", for: String.self) { $address in
      SessionMessageComposer(model: messages, addressKey: address ?? "").environment(\.logbookSessionTitle, model.title(for:))
    }.defaultSize(width: 500, height: 310)

    Settings {
      TabView {
        IntegrationsSettingsView(model: integrations).tabItem { Label("Integrations", systemImage: "puzzlepiece.extension") }
        GitHubSettings(preferences: LiveDependencies.preferences, saveToken: LiveDependencies.setGitHubToken).tabItem {
          Label("GitHub", systemImage: "arrow.triangle.pull")
        }
        WakeSettingsView(model: messages).tabItem { Label("Session Messaging", systemImage: "bubble.left.and.bubble.right") }
      }
    }
  }

  @ViewBuilder private var appContent: some View {
    #if DEBUG
    if ProcessInfo.processInfo.environment["SESSION_LOGBOOK_SNAPSHOT_VIEW"] == "integrations" {
      HarnessOnboardingView(model: integrations, finish: {}).background(DevelopmentWindowSnapshotter())
    } else {
      ContentView(model: model, preferences: LiveDependencies.preferences).frame(minWidth: 820, minHeight: 560).background(
        DevelopmentWindowSnapshotter()
      ).onAppear {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SESSION_LOGBOOK_SNAPSHOT_PATH"] != nil else { return }
        if let lensName = environment["SESSION_LOGBOOK_SNAPSHOT_LENS"],
          let lens = WorkspaceLens.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(lensName) == .orderedSame })
        {
          model.selectedLens = lens
        }
        model.searchText = environment["SESSION_LOGBOOK_SNAPSHOT_SEARCH"] ?? ""
      }
    }
    #else
    ContentView(model: model, preferences: LiveDependencies.preferences).frame(minWidth: 820, minHeight: 560).onAppear {
      if !didOfferHarnessIntegrations { showIntegrationOnboarding = true }
    }.sheet(isPresented: $showIntegrationOnboarding) {
      HarnessOnboardingView(model: integrations) {
        didOfferHarnessIntegrations = true
        showIntegrationOnboarding = false
      }
    }
    #endif
  }
}

private struct SessionLogbookCommands: Commands {
  let model: LogbookModel
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    CommandGroup(replacing: .appInfo) { Button("About Session Logbook") { openWindow(id: "about") } }
    CommandGroup(after: .newItem) {
      Button("Session Messages…") { openWindow(id: "messages") }
      Divider()
      Button("Remove Selected Workspace") { model.removeSelectedWorkspace() }.disabled(model.selectedWorkspace == nil)
      Divider()
      Button("Refresh Logbook") { Task { await model.refresh(recheckClaims: true) } }.keyboardShortcut("r", modifiers: .command)
    }
  }
}

#if DEBUG
private struct DevelopmentWindowSnapshotter: NSViewRepresentable {
  private let outputPath = ProcessInfo.processInfo.environment["SESSION_LOGBOOK_SNAPSHOT_PATH"]

  final class Coordinator { var captureScheduled = false }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    scheduleCapture(from: view, coordinator: context.coordinator)
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { scheduleCapture(from: view, coordinator: context.coordinator) }

  private func scheduleCapture(from view: NSView, coordinator: Coordinator) {
    guard let outputPath, !coordinator.captureScheduled else { return }
    coordinator.captureScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
      NSApp.activate(ignoringOtherApps: true)
      view.window?.makeKeyAndOrderFront(nil)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
      guard let window = view.window, let contentView = window.contentView else { return }
      window.displayIfNeeded()

      var snapshotView = contentView
      while let superview = snapshotView.superview { snapshotView = superview }
      guard let representation = snapshotView.bitmapImageRepForCachingDisplay(in: snapshotView.bounds) else { return }
      snapshotView.cacheDisplay(in: snapshotView.bounds, to: representation)
      guard let png = representation.representation(using: .png, properties: [:]) else { return }

      try? png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
      NSApp.terminate(nil)
    }
  }
}
#endif
