import AppKit
import LogbookCore
import SwiftUI

/// The tabs at the top of the window, in the place of its title bar.
struct WindowTabStrip: View {
  let tabs: OpenedTabs
  let workspaces: [WorkspaceRoot]
  let repositories: [RepositoryEntry]
  let isFullScreen: Bool
  let search: () -> Void
  static let height: CGFloat = 52

  var body: some View {
    let current = tabs.current(in: repositories)
    HStack(alignment: .bottom, spacing: 2) {
      Group {
        fixedTab("Repositories", symbol: "list.bullet", .repositories, current)
        fixedTab("Activity", symbol: "waveform.path.ecg", .activity, current)
        if !repositories.isEmpty { Divider().frame(height: 20).padding(.horizontal, 8).padding(.bottom, 11) }
      }.layoutPriority(1)
      ViewThatFits(in: .horizontal) {
        repositoryTabs(current)
        ScrollViewReader { proxy in
          ScrollView(.horizontal) { repositoryTabs(current) }.scrollIndicators(.never).frame(height: TabShape.height).onChange(
            of: current, initial: true
          ) { proxy.scrollTo(current) }
        }
      }.layoutPriority(0.5)
      if !repositories.isEmpty { openMenu.layoutPriority(1) }
      Spacer(minLength: 0)
      searchButton.layoutPriority(1)
    }.padding(.leading, isFullScreen ? 12 : 92).padding(.trailing, 12).frame(height: Self.height, alignment: .bottom).background(
      Color.sidebarBackground.overlay(Color.primary.opacity(0.04))
    ).overlay(alignment: .bottom) { Divider() }
  }

  private func repositoryTabs(_ current: WindowTab) -> some View {
    HStack(alignment: .bottom, spacing: 2) {
      ForEach(tabs.listed(in: repositories), id: \.tab.id) { tab, repository in
        RepositoryTabButton(
          repository: repository, isSelected: current == .repository(tab.id), select: { tabs.selection = .repository(tab.id) },
          close: { tabs.close(tab.id, in: repositories) }
        ).id(WindowTab.repository(tab.id))
      }
    }
  }

  private func fixedTab(_ title: String, symbol: String, _ tab: WindowTab, _ current: WindowTab) -> some View {
    Button {
      tabs.selection = tab
    } label: {
      Label(title, systemImage: symbol).tabTitle(isSelected: current == tab).fixedSize().padding(.horizontal, 14).frame(
        height: TabShape.height
      ).contentShape(Rectangle())
    }.buttonStyle(.plain).background(TabShape(isSelected: current == tab)).accessibilityAddTraits(current == tab ? .isSelected : [])
      .accessibilityIdentifier("tab-\(title.lowercased())")
  }

  private var searchButton: some View {
    Button(action: search) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
        Text("Search")
        Spacer(minLength: 0)
        Text("⌘K").font(.callout)
      }.foregroundStyle(.secondary).padding(.horizontal, 10).frame(width: 150, height: 28).background(
        Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7)
      ).overlay { RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor)) }.contentShape(Rectangle())
    }.buttonStyle(.plain).keyboardShortcut("k").padding(.leading, 8).padding(.bottom, 9).help("Search everything").accessibilityLabel(
      "Search"
    ).accessibilityIdentifier("window-search-open")
  }

  private var openMenu: some View {
    Menu {
      ForEach(workspaces) { workspace in
        Section(workspace.name) {
          ForEach(repositories.filter { $0.workspaceID == workspace.id }) { repository in Button(repository.name) { tabs.open(repository) }
          }
        }
      }
    } label: {
      Image(systemName: "plus").foregroundStyle(.secondary)
    }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).frame(width: 34, height: TabShape.height).fixedSize().help(
      "Open a repository in a tab"
    ).accessibilityLabel("Open a repository in a tab").accessibilityIdentifier("tab-open")
  }
}

private struct RepositoryTabButton: View {
  let repository: RepositoryEntry
  let isSelected: Bool
  let select: () -> Void
  let close: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      Button(action: select) {
        HStack(spacing: 7) {
          if let state = repository.tabState { Circle().fill(state.color).frame(width: 7, height: 7).accessibilityHidden(true) }
          Text(repository.name).lineLimit(1).truncationMode(.middle).tabTitle(isSelected: isSelected)
          Spacer(minLength: 0)
        }.padding(.leading, 12).frame(maxHeight: .infinity).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityLabel(repository.name).accessibilityValue(repository.tabState?.rawValue ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityIdentifier("tab-\(repository.id)")
      Button(action: close) {
        Image(systemName: "xmark").font(.caption.weight(.medium)).foregroundStyle(.secondary).frame(width: 30).frame(maxHeight: .infinity)
          .contentShape(Rectangle())
      }.buttonStyle(.plain).keyboardShortcut(isSelected ? KeyboardShortcut("w") : nil).help("Close tab").accessibilityLabel(
        "Close \(repository.name)")
      // Wide enough for a name such as `session-logbook`. The tabs scroll as soon as they don’t fit at their ideal width.
    }.frame(minWidth: 168, idealWidth: 168, maxWidth: 184).frame(height: TabShape.height).background(TabShape(isSelected: isSelected)).help(
      repository.path.abbreviatedPath)
  }
}

private struct TabShape: View {
  let isSelected: Bool
  static let height: CGFloat = 42

  var body: some View { if isSelected { UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8).fill(Color.detailBackground) } }
}

private extension View {
  func tabTitle(isSelected: Bool) -> some View {
    fontWeight(isSelected ? .semibold : .regular).foregroundStyle(isSelected ? .primary : .secondary)
  }
}

extension RepositoryEntry {
  /// What the dot on a tab stands for.
  enum TabState: String {
    case changed = "Uncommitted changes"
    case behind = "Behind its remote"

    var color: Color {
      switch self {
      case .changed: .accentColor
      case .behind: .orange
      }
    }
  }

  var tabState: TabState? {
    if checkouts.contains(where: { ($0.status.changes?.count ?? 0) > 0 }) { return .changed }
    return (main?.status.upstream?.behind ?? 0) > 0 ? .behind : nil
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
