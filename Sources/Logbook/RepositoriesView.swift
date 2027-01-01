import LogbookCore
import SwiftUI

/// The Repositories tab: every listed repository, and the details of the chosen one.
struct RepositoriesView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  private let preferences: UserDefaults
  @AppStorage private var storedSidebar: Data

  init(model: LogbookModel, browser: RepositoryBrowser, preferences: UserDefaults) {
    self.model = model
    self.browser = browser
    self.preferences = preferences
    self._storedSidebar = AppStorage(wrappedValue: Data(), "repositorySidebar", store: preferences)
  }

  /// What another version wrote and this one can’t read starts over.
  private var sidebarState: Binding<RepositorySidebarState> {
    Binding {
      (try? JSONDecoder().decode(RepositorySidebarState.self, from: storedSidebar)) ?? RepositorySidebarState()
    } set: { state in
      if let data = try? JSONEncoder().encode(state) { storedSidebar = data }
    }
  }

  private var chosen: RepositoryEntry? { model.repositories.first { $0.id == browser.subject?.repository } }

  var body: some View {
    SidebarLayout(preferences: preferences) {
      RepositorySidebar(model: model, browser: browser, state: sidebarState)
    } detail: {
      if let chosen {
        RepositoryDetailView(
          model: model, browser: browser, preferences: preferences, repository: chosen,
          checkout: chosen.checkouts.first { $0.id == browser.subject?.checkout } ?? chosen.main)
      } else {
        ContentUnavailableView(
          "No Repository Selected", systemImage: "folder", description: Text("Choose a repository to see its changes and history."))
      }
    }.onChange(of: model.repositories.map(\.id), initial: true) {
      // Something to look at from the start, and after the chosen repository left the configuration.
      if chosen == nil, let first = model.repositories.first { browser.show(first.path, of: first) }
    }.sheet(isPresented: Binding(get: { model.cleanupPresentation != nil }, set: { if !$0 { model.dismissCleanup() } })) {
      if let presentation = model.cleanupPresentation { CleanupSheet(model: model, presentation: presentation) }
    }
  }
}
