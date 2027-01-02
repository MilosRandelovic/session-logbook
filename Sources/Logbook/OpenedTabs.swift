import Foundation
import LogbookCore
import Observation

package enum WindowTab: Hashable {
  case repositories
  case activity
  case repository(String)
}

/// The tabs of the main window: what is picked in the Repositories tab, and a tab for each opened repository. It outlives the window, because
/// a message that was begun and the steps that can be undone are still wanted when the window is opened again.
@MainActor @Observable package final class OpenedTabs {
  var selection: WindowTab
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  /// One that was opened from outside the window, until it is found.
  var folder: URL?
  private(set) var repositories: [RepositoryTab]
  private let runtime: LogbookRuntime
  private let reader: RepositoryReader
  private let preferences: UserDefaults
  private static let key = "openedRepositories"

  package init(
    runtime: LogbookRuntime, reader: RepositoryReader, writer: RepositoryWriter, preferences: UserDefaults,
    selection: WindowTab = .repositories
  ) {
    self.runtime = runtime
    self.reader = reader
    self.preferences = preferences
    self.selection = selection
    browser = RepositoryBrowser(runtime: runtime, reader: reader)
    editor = CheckoutEditor(runtime: runtime, reader: reader, writer: writer)
    repositories = (preferences.stringArray(forKey: Self.key) ?? []).map { RepositoryTab(id: $0, runtime: runtime, reader: reader) }
  }

  /// Those that can be shown. A tab whose repository has left the configuration waits for it, because the file can also be edited by hand.
  func listed(in entries: [RepositoryEntry]) -> [(tab: RepositoryTab, repository: RepositoryEntry)] {
    repositories.compactMap { tab in entries.first { $0.id == tab.id }.map { (tab, $0) } }
  }

  /// The tab in front, which is Repositories while the selected one can’t be shown.
  func current(in entries: [RepositoryEntry]) -> WindowTab {
    guard case .repository(let id) = selection else { return selection }
    return listed(in: entries).contains { $0.tab.id == id } ? selection : .repositories
  }

  /// Opens a repository or goes to the tab it has. Without something to show, the tab keeps what it shows.
  func open(_ repository: RepositoryEntry, showing item: RepositoryOutline.Item? = nil) {
    let tab: RepositoryTab
    if let opened = self.repository(repository.id) {
      tab = opened
    } else {
      tab = RepositoryTab(id: repository.id, runtime: runtime, reader: reader)
      repositories.append(tab)
      store()
    }
    if let item { tab.show(item, in: repository) }
    selection = .repository(repository.id)
  }

  /// Opens a checkout in the view it had in the Repositories tab.
  func open(_ repository: RepositoryEntry, at checkout: String) {
    open(repository, showing: .checkout(checkout))
    guard let place = repository.checkouts.first(where: { $0.id == checkout }).map(RepositoryPlace.checkout) else { return }
    // Where there are no checks after all, both tabs show something else in their place.
    let sections = { repository.sections(of: place, inOwnTab: $0, hasChecks: true) }
    let shown = browser.shownSection(of: sections(false))
    if sections(true).contains(shown) { self.repository(repository.id)?.browser.section = shown }
  }

  /// The tab in front gives way to the next one, or to the one before when it was the last.
  func close(_ id: String, in entries: [RepositoryEntry]) {
    if selection == .repository(id) {
      let shown = listed(in: entries).map(\.tab.id)
      let index = shown.firstIndex(of: id) ?? 0
      let others = shown.filter { $0 != id }
      selection = others.isEmpty ? .repositories : .repository(others[min(index, others.count - 1)])
    }
    repositories.removeAll { $0.id == id }
    store()
  }

  private func repository(_ id: String) -> RepositoryTab? { repositories.first { $0.id == id } }
  private func store() { preferences.set(repositories.map(\.id), forKey: Self.key) }
}

/// What is picked in the tab of one repository.
@MainActor @Observable final class RepositoryTab: Identifiable {
  enum Detail: Equatable {
    case place(RepositoryPlace)
    case session(RepositorySession)
    case stash(Stash)
    case tag(Tag)
  }

  /// That of the repository.
  let id: String
  let browser: RepositoryBrowser
  var search = ""
  private var picked: RepositoryOutline.Item?
  private var lastCheckout: String?

  init(id: String, runtime: LogbookRuntime, reader: RepositoryReader) {
    self.id = id
    browser = RepositoryBrowser(runtime: runtime, reader: reader)
  }

  func show(_ item: RepositoryOutline.Item, in repository: RepositoryEntry) {
    lastCheckout = checkout(in: repository)?.id
    picked = item
    if case .branch(let id) = item, browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) == nil {
      // It is shown as soon as the branches are read.
      browser.show(id, of: repository)
    } else if case .place(let place) = detail(in: repository) {
      browser.show(place.id, of: repository)
    }
  }

  func outline(of repository: RepositoryEntry) -> RepositoryOutline {
    let subject = RepositoryBrowser.repositorySubject(of: repository)
    return RepositoryOutline(
      repository: repository, branches: browser.branches.value(for: subject) ?? [], stashes: browser.stashes.value(for: subject) ?? [],
      tags: browser.tags.value(for: subject)?.tags ?? [], search: search)
  }

  /// The picked item, or the main checkout while nothing is picked or what was picked is gone.
  func selection(in repository: RepositoryEntry) -> RepositoryOutline.Item? {
    if let picked, pickedDetail(in: repository) != nil { return picked }
    return (repository.main ?? repository.checkouts.first).map { .checkout($0.id) }
  }

  /// The checkout that actions change: the one that is shown, or for a stash or a branch without one, the one that was shown last, or the main
  /// one. A branch that is shown can be checked out meanwhile.
  func checkout(in repository: RepositoryEntry) -> CheckoutEntry? {
    if case .place(.checkout(let checkout)) = detail(in: repository) { return checkout }
    return repository.checkouts.first { $0.id == lastCheckout } ?? repository.main
  }

  /// Nil when the repository couldn’t be read.
  func detail(in repository: RepositoryEntry) -> Detail? {
    pickedDetail(in: repository) ?? (repository.main ?? repository.checkouts.first).map { .place(.checkout($0)) }
  }

  private func pickedDetail(in repository: RepositoryEntry) -> Detail? {
    let subject = RepositoryBrowser.repositorySubject(of: repository)
    return switch picked {
    case nil: nil
    case .checkout(let id): repository.checkouts.first { $0.id == id }.map { .place(.checkout($0)) }
    case .session(let id): repository.sessions.first { $0.id == id }.map(Detail.session)
    case .branch(let id): browser.branches.value(for: subject)?.first { $0.id == id }.map { .place(repository.place(of: $0)) }
    case .stash(let id): browser.stashes.value(for: subject)?.first { $0.id == id }.map(Detail.stash)
    case .tag(let id): browser.tags.value(for: subject)?.tags.first { $0.id == id }.map(Detail.tag)
    }
  }
}
