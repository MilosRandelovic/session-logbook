import AppKit
import Logbook
import LogbookLive
import SwiftUI

@main struct LogbookApp: App {
  @NSApplicationDelegateAdaptor private var delegate: ApplicationDelegate
  @State private var model: LogbookModel
  @State private var tabs: OpenedTabs
  @State private var workspaceSettings: WorkspaceSettingsModel
  @State private var messages = LiveDependencies.makeMessages()
  @State private var integrations = LiveDependencies.makeIntegrations()
  @AppStorage("didOfferHarnessIntegrations") private var didOfferHarnessIntegrations = false
  @State private var showIntegrationOnboarding = false

  init() {
    let model = LiveDependencies.makeModel()
    _model = State(initialValue: model)
    _tabs = State(
      initialValue: OpenedTabs(
        reader: LiveDependencies.repositoryReader, writer: LiveDependencies.repositoryWriter, preferences: LiveDependencies.preferences,
        selection: Self.firstTab))
    _workspaceSettings = State(initialValue: LiveDependencies.makeWorkspaceSettings { await model.refresh() })
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    guard environment["LOGBOOK_SNAPSHOT_PATH"] != nil else { return }
    switch environment["LOGBOOK_SNAPSHOT_APPEARANCE"] {
    case "light": NSApplication.shared.appearance = NSAppearance(named: .aqua)
    case "dark": NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    default: break
    }
    #endif
  }

  private static var firstTab: WindowTab {
    #if DEBUG
    if ["LOGBOOK_SNAPSHOT_LENS", "LOGBOOK_SNAPSHOT_SEARCH"].contains(where: { ProcessInfo.processInfo.environment[$0] != nil }) {
      return .activity
    }
    #endif
    return .repositories
  }

  var body: some Scene {
    // Only one, because two would save their opened tabs over each other.
    Window("Logbook", id: "main") { appContent }.defaultSize(width: 1_240, height: 800).windowStyle(.hiddenTitleBar).commands {
      LogbookCommands(model: model)
    }

    Window("About Logbook", id: "about") { AboutView(metadata: LiveDependencies.appMetadata) }.windowResizability(.contentSize)
      .defaultPosition(.center)

    Window("Session Messages", id: "messages") { MessagesView(model: messages).environment(\.logbookSessionTitle, model.title(for:)) }
      .defaultSize(width: 940, height: 600)

    WindowGroup("Message Session", id: "compose-message", for: String.self) { $address in
      SessionMessageComposer(model: messages, addressKey: address ?? "").environment(\.logbookSessionTitle, model.title(for:))
    }.defaultSize(width: 500, height: 310)

    Settings {
      TabView {
        WorkspaceSettingsView(model: workspaceSettings).tabItem { Label("Workspaces", systemImage: "square.stack.3d.up") }
        IntegrationsSettingsView(model: integrations).tabItem { Label("Integrations", systemImage: "puzzlepiece.extension") }
        GitHubSettings(preferences: LiveDependencies.preferences, saveToken: LiveDependencies.setGitHubToken).tabItem {
          Label("GitHub", systemImage: "arrow.triangle.pull")
        }
        WakeSettingsView(model: messages).tabItem { Label("Session Messaging", systemImage: "bubble.left.and.bubble.right") }
      }.frame(width: SettingsPage.size.width, height: SettingsPage.size.height)
    }
  }

  @ViewBuilder private var appContent: some View {
    #if DEBUG
    if ProcessInfo.processInfo.environment["LOGBOOK_SNAPSHOT_VIEW"] == "integrations" {
      HarnessOnboardingView(model: integrations, finish: {}).background(DevelopmentWindowSnapshotter())
    } else {
      ContentView(model: model, preferences: LiveDependencies.preferences, tabs: tabs).frame(minWidth: 900, minHeight: 560).background(
        DevelopmentWindowSnapshotter()
      ).onAppear {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LOGBOOK_SNAPSHOT_PATH"] != nil else { return }
        if let lensName = environment["LOGBOOK_SNAPSHOT_LENS"],
          let lens = WorkspaceLens.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(lensName) == .orderedSame })
        {
          model.selectedLens = lens
        }
        model.searchText = environment["LOGBOOK_SNAPSHOT_SEARCH"] ?? ""
      }
    }
    #else
    ContentView(model: model, preferences: LiveDependencies.preferences, tabs: tabs).frame(minWidth: 900, minHeight: 560).onAppear {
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

/// Keeps the app running after its main window is closed. SwiftUI may otherwise quit an app whose main scene is a single `Window`.
private final class ApplicationDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldTerminateAfterLastWindowClosed(_ application: NSApplication) -> Bool { false }
}

private struct LogbookCommands: Commands {
  let model: LogbookModel
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    CommandGroup(replacing: .appInfo) { Button("About Logbook") { openWindow(id: "about") } }
    CommandGroup(replacing: .newItem) {
      Button("Session Messages…") { openWindow(id: "messages") }
      Divider()
      // Named, because it can be picked in a tab that isn’t in front.
      Button(model.selectedWorkspace.map { "Remove Workspace “\($0.name)”…" } ?? "Remove Workspace…") {
        // It asks there, and can have been closed.
        openWindow(id: "main")
        model.askToRemoveSelectedWorkspace()
      }.disabled(model.selectedWorkspace == nil)
      Divider()
      Button("Rescan Workspaces") { model.reloadScan() }.keyboardShortcut("r", modifiers: .command)
    }
  }
}

#if DEBUG
private struct DevelopmentWindowSnapshotter: NSViewRepresentable {
  private let outputPath = ProcessInfo.processInfo.environment["LOGBOOK_SNAPSHOT_PATH"]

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
