import LogbookCore
import SwiftUI

/// The main window: its tabs, and the refresh that keeps all of them current.
package struct ContentView: View {
  @Bindable var model: LogbookModel
  private let preferences: UserDefaults
  @State private var tab: WindowTab
  @State private var isFullScreen = false
  @State private var collapsed = CollapsedGroups()
  @State private var browser: RepositoryBrowser

  package init(model: LogbookModel, preferences: UserDefaults, reader: RepositoryReader, tab: WindowTab = .repositories) {
    self.init(model: model, preferences: preferences, browser: RepositoryBrowser(reader: reader), tab: tab)
  }

  init(model: LogbookModel, preferences: UserDefaults, browser: RepositoryBrowser, tab: WindowTab = .repositories) {
    self.model = model
    self.preferences = preferences
    self._tab = State(initialValue: tab)
    self._browser = State(initialValue: browser)
  }

  package var body: some View {
    VStack(spacing: 0) {
      WindowTabStrip(selection: $tab, isFullScreen: isFullScreen)
      switch tab {
      case .repositories: RepositoriesView(model: model, browser: browser, preferences: preferences)
      case .activity: ActivityView(model: model, preferences: preferences, collapsed: $collapsed)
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
