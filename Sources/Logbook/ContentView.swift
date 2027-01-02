import LogbookCore
import SwiftUI

/// The main window: its tabs, and the refresh that keeps all of them current.
package struct ContentView: View {
  @Bindable var model: LogbookModel
  private let preferences: UserDefaults
  @State private var tabs: OpenedTabs
  @State private var isFullScreen = false
  @State private var collapsed = CollapsedGroups()
  @State private var isSearching = false
  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings

  package init(
    model: LogbookModel, preferences: UserDefaults, reader: RepositoryReader, writer: RepositoryWriter, tab: WindowTab = .repositories
  ) {
    self.init(
      model: model, preferences: preferences, tabs: OpenedTabs(reader: reader, writer: writer, preferences: preferences, selection: tab))
  }

  init(model: LogbookModel, preferences: UserDefaults, tabs: OpenedTabs) {
    self.model = model
    self.preferences = preferences
    self._tabs = State(initialValue: tabs)
    tabs.editor.changed = { [weak model] in model?.rescanAfterChange() }
  }

  package var body: some View {
    VStack(spacing: 0) {
      // Drawn last, because the backgrounds below reach up under the title bar, where the tabs are.
      WindowTabStrip(
        tabs: tabs, workspaces: model.workspaces, repositories: model.repositories, isFullScreen: isFullScreen,
        search: { isSearching.toggle() }
      ).zIndex(1)
      switch tabs.current(in: model.repositories) {
      case .repositories:
        RepositoriesView(model: model, browser: tabs.browser, editor: tabs.editor, preferences: preferences) { tabs.open($0, at: $1) }
      case .activity: ActivityView(model: model, preferences: preferences, collapsed: $collapsed) { tabs.open($0, showing: $1) }
      case .repository(let id):
        if let (tab, repository) = tabs.listed(in: model.repositories).first(where: { $0.tab.id == id }) {
          RepositoryTabView(model: model, tab: tab, editor: tabs.editor, repository: repository, preferences: preferences).id(id)
        }
      }
    }.accessibilityHidden(isSearching).overlay { if isSearching { SearchPanel(model: model, choose: choose) { isSearching = false } } }
      .ignoresSafeArea(edges: .top).background(TallTitleBar(isFullScreen: $isFullScreen)).alert(
        "Workspaces Weren’t Changed",
        isPresented: Binding(get: { model.refusedChange != nil }, set: { if !$0 { model.refusedChange = nil } }),
        presenting: model.refusedChange
      ) { _ in
        Button("OK") {}
      } message: {
        Text($0)
      }.asksAboutRemoval($model.removal) { model.remove($0) }.task {
        while !Task.isCancelled {
          await model.refresh()
          do { try await model.waitForRefresh() } catch { break }
        }
        await model.cancelActions()
      }.onChange(of: tabs.folder) { isSearching = false }.modifier(FolderOpening(model: model, tabs: tabs))
  }

  private func choose(_ target: SearchResults.Item.Target) {
    isSearching = false
    switch target {
    case .repository(let repository, let item): tabs.open(repository, showing: item)
    case .command(.rescan): model.reloadScan()
    case .command(.repositories): tabs.selection = .repositories
    case .command(.activity): tabs.selection = .activity
    case .command(.messages): openWindow(id: "messages")
    case .command(.settings): openSettings()
    }
  }
}
