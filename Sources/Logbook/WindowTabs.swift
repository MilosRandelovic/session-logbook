import AppKit
import SwiftUI

package enum WindowTab: String, CaseIterable, Identifiable {
  case repositories = "Repositories"
  case activity = "Activity"

  package var id: String { rawValue }
  var symbol: String {
    switch self {
    case .repositories: "list.bullet"
    case .activity: "waveform.path.ecg"
    }
  }
}

/// The tabs at the top of the window, in the place of its title bar.
struct WindowTabStrip: View {
  @Binding var selection: WindowTab
  let isFullScreen: Bool
  static let height: CGFloat = 52

  var body: some View {
    HStack(alignment: .bottom, spacing: 2) {
      ForEach(WindowTab.allCases) { tab in
        WindowTabButton(title: tab.rawValue, symbol: tab.symbol, isSelected: selection == tab) { selection = tab }.accessibilityIdentifier(
          "tab-\(tab.rawValue.lowercased())")
      }
      Spacer(minLength: 0)
    }.padding(.leading, isFullScreen ? 12 : 92).padding(.trailing, 12).frame(height: Self.height, alignment: .bottom).background(
      Color.sidebarBackground.overlay(Color.primary.opacity(0.04))
    ).overlay(alignment: .bottom) { Divider() }
  }
}

private struct WindowTabButton: View {
  let title: String
  let symbol: String
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label(title, systemImage: symbol).fontWeight(isSelected ? .semibold : .regular).foregroundStyle(isSelected ? .primary : .secondary)
        .padding(.horizontal, 14).frame(height: 42).contentShape(Rectangle())
    }.buttonStyle(.plain).background {
      if isSelected { UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8).fill(Color.detailBackground) }
    }.accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}

/// Makes the title bar as tall as the tab strip, so that the window’s buttons are centred in it.
struct TallTitleBar: NSViewRepresentable {
  @Binding var isFullScreen: Bool

  func makeCoordinator() -> Coordinator { Coordinator(isFullScreen: $isFullScreen) }
  func makeNSView(context: Context) -> NSView {
    let view = WindowFollower()
    view.coordinator = context.coordinator
    return view
  }
  func updateNSView(_: NSView, context _: Context) {}

  final class WindowFollower: NSView {
    weak var coordinator: Coordinator?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { coordinator?.follow(window) }
    }
  }

  @MainActor final class Coordinator: NSObject {
    private let isFullScreen: Binding<Bool>
    private weak var window: NSWindow?

    init(isFullScreen: Binding<Bool>) { self.isFullScreen = isFullScreen }

    func follow(_ window: NSWindow) {
      guard self.window !== window else { return }
      NotificationCenter.default.removeObserver(self)
      self.window = window
      window.titlebarSeparatorStyle = .none
      addToolbar()
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(removeToolbar), name: NSWindow.willEnterFullScreenNotification, object: window)
      center.addObserver(self, selector: #selector(addToolbar), name: NSWindow.willExitFullScreenNotification, object: window)
    }

    /// An empty toolbar is what makes the title bar taller.
    @objc private func addToolbar() {
      guard let window else { return }
      let toolbar = NSToolbar(identifier: "tabs")
      toolbar.showsBaselineSeparator = false
      window.toolbar = toolbar
      window.toolbarStyle = .unified
      isFullScreen.wrappedValue = false
    }

    /// In full screen it would stay above the tabs as an empty bar.
    @objc private func removeToolbar() {
      window?.toolbar = nil
      isFullScreen.wrappedValue = true
    }
  }
}
