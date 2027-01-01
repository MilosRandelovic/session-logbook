import Foundation
import LogbookCore

/// Everything the sidebar of an opened repository lists, by section.
struct RepositoryOutline: Equatable {
  /// What can be picked in it.
  enum Item: Hashable, Sendable {
    case checkout(String)
    case session(RepositorySession.ID)
    case branch(Branch.ID)
    case stash(Stash.ID)
    case tag(Tag.ID)
  }

  enum Row: Identifiable, Equatable {
    case checkout(CheckoutEntry)
    case session(RepositorySession)
    case branch(Branch, title: String)
    case stash(Stash)
    case tag(Tag)

    var id: Item {
      switch self {
      case .checkout(let checkout): .checkout(checkout.id)
      case .session(let session): .session(session.id)
      case .branch(let branch, _): .branch(branch.id)
      case .stash(let stash): .stash(stash.id)
      case .tag(let tag): .tag(tag.id)
      }
    }

    var title: String {
      switch self {
      case .checkout(let checkout): checkout.branchName
      case .session(let session): session.title
      case .branch(_, let title): title
      case .stash(let stash): stash.message
      case .tag(let tag): tag.name
      }
    }
  }

  struct Section: Identifiable, Equatable {
    /// Stored with what is folded, so it must stay the same.
    let id: String
    let title: String
    /// Long lists of what is rarely looked for start folded.
    var startsExpanded = true
    let rows: [Row]
  }

  /// Those with something in them.
  let sections: [Section]
  let isSearching: Bool

  init(repository: RepositoryEntry, branches: [Branch] = [], stashes: [Stash] = [], tags: [Tag] = [], search: String = "") {
    let search = search.trimmingCharacters(in: .whitespaces)
    isSearching = !search.isEmpty
    let main = repository.main.map { [$0] } ?? []
    let sections =
      [
        Section(id: "checkouts", title: "Checkouts", rows: (main + repository.worktrees).map(Row.checkout)),
        Section(id: "sessions", title: "Sessions", rows: repository.sessions.map(Row.session)),
        Section(id: "branches", title: "Branches", rows: branches.filter { !$0.isRemote }.map { .branch($0, title: $0.name) }),
      ] + Self.remotes(branches.filter(\.isRemote), named: repository.status?.remotes ?? []) + [
        Section(id: "stashes", title: "Stashes", rows: stashes.map(Row.stash)),
        Section(id: "tags", title: "Tags", startsExpanded: false, rows: tags.map(Row.tag)),
      ]
    self.sections = sections.compactMap { section in
      let rows = search.isEmpty ? section.rows : section.rows.filter { $0.title.localizedStandardContains(search) }
      return rows.isEmpty ? nil : Section(id: section.id, title: section.title, startsExpanded: section.startsExpanded, rows: rows)
    }
  }

  /// A remote’s name can have a slash, so the names Git lists decide where it ends. Branches of a remote that was removed can still be there.
  private static func remotes(_ branches: [Branch], named names: [String]) -> [Section] {
    let grouped = Dictionary(grouping: branches) { branch in
      names.filter { branch.name.hasPrefix($0 + "/") }.max { $0.count < $1.count } ?? branch.name.split(separator: "/", maxSplits: 1).first
        .map(String.init) ?? branch.name
    }
    return grouped.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { remote, branches in
      Section(
        id: "remote:" + remote, title: remote, startsExpanded: false,
        rows: branches.map { .branch($0, title: String($0.name.dropFirst(remote.count + 1))) })
    }
  }

  /// A search shows what it finds, also in a section that is folded.
  func isExpanded(_ section: Section, toggled: Set<String>) -> Bool {
    isSearching || section.startsExpanded != toggled.contains(section.id)
  }

  /// The item above or below another one, among those that can be seen.
  func neighbour(of item: Item?, isBelow: Bool, toggled: Set<String>) -> Item? {
    let items = sections.filter { isExpanded($0, toggled: toggled) }.flatMap(\.rows).map(\.id)
    guard let item, let index = items.firstIndex(of: item) else { return isBelow ? items.first : items.last }
    return items[min(max(0, index + (isBelow ? 1 : -1)), items.count - 1)]
  }
}
