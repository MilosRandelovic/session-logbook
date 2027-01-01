import Foundation
import LogbookCore

/// What the search of the window finds: everything a scan knows that can be opened in a tab, and the commands of the window.
struct SearchResults: Equatable {
  enum Command: String, CaseIterable {
    case rescan = "Rescan Workspaces"
    case repositories = "Show Repositories"
    case activity = "Show Activity"
    case messages = "Session Messages"
    case settings = "Settings"

    var symbol: String {
      switch self {
      case .rescan: "arrow.clockwise"
      case .repositories: "list.bullet"
      case .activity: "waveform.path.ecg"
      case .messages: "bubble.left.and.bubble.right"
      case .settings: "gearshape"
      }
    }
    /// The one in the menus, if it has one.
    var shortcut: String? {
      switch self {
      case .rescan: "⌘R"
      case .settings: "⌘,"
      case .repositories, .activity, .messages: nil
      }
    }
  }

  struct Item: Identifiable, Equatable {
    enum Target: Equatable {
      /// A repository, and what its tab shows. Nil leaves that as it is.
      case repository(RepositoryEntry, RepositoryOutline.Item?)
      case command(Command)
    }

    let id: String
    let title: String
    let detail: String
    /// The agent at work there.
    var harness: String?
    let symbol: String
    let target: Target
  }

  struct Section: Identifiable, Equatable {
    let title: String
    let items: [Item]
    var id: String { title }
  }

  /// Those with something in them, each with its best matches.
  let sections: [Section]
  var items: [Item] { sections.flatMap(\.items) }
  static let sectionLimit = 5

  init(_ search: String, repositories: [RepositoryEntry], workspaces: [WorkspaceRoot], at date: Date) {
    let query = Query(search)
    let places = repositories.flatMap { Self.places(in: $0, at: date) }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    let sessions = repositories.flatMap { repository in repository.sessions.map { (repository, $0) } }.sorted {
      RepositorySession.precedes($0.1, $1.1)
    }
    let repositoriesBySession = Dictionary(grouping: sessions, by: \.1.id).mapValues(\.count)
    let names = Dictionary(workspaces.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    sections = [
      Section(title: "Worktrees and branches", items: query.best(places.map { (item: $0.item, names: [$0.repository]) })),
      Section(
        title: "Repositories",
        items: query.best(
          repositories.map { repository in
            let workspace = names[repository.workspaceID] ?? ""
            return (
              Item(
                id: "repository-" + repository.id, title: repository.name, detail: "\(workspace), \(repository.summary)", symbol: "folder",
                target: .repository(repository, nil)), [workspace]
            )
          })),
      Section(
        title: "Sessions",
        items: query.best(
          sessions.map { repository, session in
            // One that works in several repositories is listed for each of them, and has to say which is which.
            let place = repositoriesBySession[session.id] == 1 ? "" : repository.name + ", "
            return (
              Item(
                id: "session-\(session.id)-\(repository.id)", title: session.title, detail: place + session.summary(at: date),
                harness: session.harness, symbol: "terminal", target: .repository(repository, .session(session.id))), [repository.name]
            )
          })),
      Section(
        title: "Commands",
        items: query.best(
          Command.allCases.map { (Item(id: "command-\($0)", title: $0.rawValue, detail: "", symbol: $0.symbol, target: .command($0)), []) })
      ),
    ].filter { !$0.items.isEmpty }
  }

  /// The worktrees of a repository, its main checkout while that is on another branch than usual, and the branches with unfinished work.
  private static func places(in repository: RepositoryEntry, at date: Date) -> [(item: Item, repository: String, date: Date?)] {
    let isUsual: (_ checkout: CheckoutEntry) -> Bool = { checkout in
      guard checkout.id == repository.path, let branch = checkout.status.branch, let usual = repository.status?.defaultBranch else {
        return false
      }
      return ActivityReconciler.sameIdentity(branch, as: usual)
    }
    let checkouts = repository.checkouts.filter { !isUsual($0) }.map { checkout in
      (
        Item(
          id: "checkout-\(repository.id)-\(checkout.id)", title: checkout.branchName,
          detail: "\(repository.name), \(checkout.summary(at: date))", harness: checkout.harness(at: date), symbol: "arrow.triangle.branch",
          target: .repository(repository, .checkout(checkout.id))), repository.name, checkout.lastActivityAt
      )
    }
    return checkouts
      + repository.unfinishedBranches.map { branch in
        (
          Item(
            id: "branch-\(repository.id)-\(branch.branch)", title: branch.branch,
            detail: [repository.name, branch.lastCommitAt.map { "last commit \($0.briefly(at: date))" }].compactMap { $0 }.joined(
              separator: ", "), symbol: "arrow.triangle.branch", target: .repository(repository, .branch(Branch.id(branch.branch)))),
          repository.name, branch.lastCommitAt
        )
      }
  }

  private struct Query {
    private let text: String
    private let words: [Substring]
    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    init(_ search: String) {
      text = search.trimmingCharacters(in: .whitespaces)
      words = text.split(whereSeparator: \.isWhitespace)
    }

    /// Titles that start with the text first, then those that have all of its words, then those that need the other names for that.
    private func rank(_ title: String, _ names: [String]) -> Int? {
      if words.isEmpty || title.range(of: text, options: Self.options.union(.anchored)) != nil { return 0 }
      let missing = words.filter { title.range(of: $0, options: Self.options) == nil }
      if missing.isEmpty { return 1 }
      return missing.allSatisfy { word in names.contains { $0.range(of: word, options: Self.options) != nil } } ? 2 : nil
    }

    /// Equally good matches keep their order.
    func best(_ candidates: [(item: Item, names: [String])]) -> [Item] {
      let ranked = candidates.compactMap { candidate in rank(candidate.item.title, candidate.names).map { (rank: $0, item: candidate.item) }
      }
      return Array((0...2).flatMap { rank in ranked.filter { $0.rank == rank }.map(\.item) }.prefix(SearchResults.sectionLimit))
    }
  }
}
