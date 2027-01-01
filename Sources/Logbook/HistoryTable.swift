import LogbookCore

/// The rows of the History list: what isn’t committed in each checkout, then the commits.
struct HistoryTable: Equatable {
  enum Row: Identifiable, Equatable {
    case uncommitted(CheckoutEntry, count: Int)
    case commit(Commit, checkouts: [CheckoutEntry])

    var id: String {
      switch self {
      case .uncommitted(let checkout, _): Self.uncommittedID(checkout.id)
      case .commit(let commit, _): commit.id
      }
    }

    static func uncommittedID(_ checkout: String) -> String { "uncommitted:" + checkout }
  }

  let rows: [Row]
  let graph: CommitGraph
  let hasMore: Bool

  init(history: History, repository: RepositoryEntry) {
    // A checkout whose commit isn’t loaded yet has nowhere for its line to go, and shows its changes under File Status.
    let commits = Set(history.commits.map(\.id))
    let changed = repository.checkouts.compactMap { checkout -> Row? in
      guard let count = checkout.status.changes?.count, count > 0, !checkout.status.hasCommits || commits.contains(checkout.status.head)
      else { return nil }
      return .uncommitted(checkout, count: count)
    }
    let checkouts = Dictionary(grouping: repository.checkouts, by: \.status.head)
    rows = changed + history.commits.map { .commit($0, checkouts: checkouts[$0.id] ?? []) }
    let defaultBranch = repository.status?.defaultBranch
    let mainline =
      changed.first { if case .uncommitted(let checkout, _) = $0 { checkout.status.branch == defaultBranch } else { false } }?.id
      ?? history.commits.first { $0.isTip(of: defaultBranch) }?.id
    graph = CommitGraph(
      nodes: rows.map { row in
        switch row {
        case .uncommitted(let checkout, _): .init(id: row.id, parents: checkout.status.hasCommits ? [checkout.status.head] : [])
        case .commit(let commit, _): .init(id: commit.id, parents: commit.parents)
        }
      }, mainline: defaultBranch == nil ? nil : mainline)
    hasMore = history.hasMore
  }

  /// What to show before anything was picked: the newest state of `checkout`.
  func initialRow(for checkout: CheckoutEntry) -> Row? {
    rows.first { $0.id == Row.uncommittedID(checkout.id) } ?? rows.first { $0.id == checkout.status.head } ?? rows.first
  }
}

private extension Commit {
  func isTip(of branch: String?) -> Bool {
    guard let branch else { return false }
    return references.contains { reference in
      switch reference.kind {
      case .branch: reference.name == branch
      // The remote’s own name comes first, and has no slash in any repository Git set up itself.
      case .remoteBranch: reference.name.split(separator: "/", maxSplits: 1).last.map(String.init) == branch
      case .tag: false
      }
    }
  }
}
