import LogbookCore
import SwiftUI

/// The main window: its tabs, and the refresh that keeps all of them current.
package struct ContentView: View {
  @Bindable var model: LogbookModel
  private let preferences: UserDefaults
  @State private var tabs: OpenedTabs
  @State private var isFullScreen = false
  @State private var collapsed = CollapsedGroups()

  package init(model: LogbookModel, preferences: UserDefaults, reader: RepositoryReader, tab: WindowTab = .repositories) {
    self.init(model: model, preferences: preferences, tabs: OpenedTabs(reader: reader, preferences: preferences, selection: tab))
  }

  init(model: LogbookModel, preferences: UserDefaults, tabs: OpenedTabs) {
    self.model = model
    self.preferences = preferences
    self._tabs = State(initialValue: tabs)
  }

  package var body: some View {
    VStack(spacing: 0) {
      WindowTabStrip(tabs: tabs, workspaces: model.workspaces, repositories: model.repositories, isFullScreen: isFullScreen)
      switch tabs.current(in: model.repositories) {
      case .repositories: RepositoriesView(model: model, browser: tabs.browser, preferences: preferences) { tabs.open($0, at: $1) }
      case .activity: ActivityView(model: model, preferences: preferences, collapsed: $collapsed)
      case .repository(let id):
        if let (tab, repository) = tabs.listed(in: model.repositories).first(where: { $0.tab.id == id }) {
          RepositoryTabView(model: model, tab: tab, repository: repository, preferences: preferences).id(id)
        }
      }
    }.ignoresSafeArea(edges: .top).background(TallTitleBar(isFullScreen: $isFullScreen)).alert(
      "Workspaces Weren’t Changed",
      isPresented: Binding(get: { model.refusedChange != nil }, set: { if !$0 { model.refusedChange = nil } }),
      presenting: model.refusedChange
    ) { _ in
      Button("OK") {}
    } message: {
      Text($0)
    }.task {
      while !Task.isCancelled {
        await model.refresh()
        do { try await model.waitForRefresh() } catch { break }
      }
      await model.cancelActions()
    }
  }
}
