import LogbookCore
import SwiftUI

/// The Repositories tab: every listed repository, and the details of the chosen one.
struct RepositoriesView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let open: (_ repository: RepositoryEntry, _ checkout: String) -> Void
  private let preferences: UserDefaults
  @AppStorage private var storedSidebar: Data

  init(
    model: LogbookModel, browser: RepositoryBrowser, editor: CheckoutEditor, preferences: UserDefaults,
    open: @escaping (_ repository: RepositoryEntry, _ checkout: String) -> Void
  ) {
    self.model = model
    self.browser = browser
    self.editor = editor
    self.open = open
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

  var body: some View {
    let shown = browser.shownSubject(in: model.repositories)
    let chosen = model.repositories.first { $0.id == shown?.repository }
    SidebarLayout(preferences: preferences) {
      RepositorySidebar(model: model, browser: browser, editor: editor, state: sidebarState, open: open)
    } detail: {
      if let chosen {
        RepositoryDetailView(
          model: model, browser: browser, editor: editor, preferences: preferences, repository: chosen,
          checkout: chosen.checkouts.first { $0.id == shown?.place }, open: { open(chosen, shown?.place ?? chosen.path) })
      } else {
        ContentUnavailableView(
          "No Repository Selected", systemImage: "folder", description: Text("Choose a repository to see its changes and history."))
      }
    }.onChange(of: model.repositories.map(\.id), initial: true) {
      // Something to look at from the start, and after the chosen repository left the configuration.
      if chosen == nil, let first = model.repositories.first { browser.show(first.path, of: first) }
    }.cleanupSheet(for: model)
  }
}

extension View {
  /// Shows what Clean Up found wherever it was asked for.
  func cleanupSheet(for model: LogbookModel) -> some View {
    sheet(isPresented: Binding(get: { model.cleanup.presentation != nil }, set: { if !$0 { model.cleanup.dismiss() } })) {
      if let presentation = model.cleanup.presentation { CleanupSheet(model: model, presentation: presentation) }
    }
  }
}
