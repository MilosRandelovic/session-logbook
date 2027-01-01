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
  /// The commits it starts from are still the same: those of the checkouts or, in the history of a single branch, that branch’s own. What it
  /// starts from by name can have moved.
  private let isCurrent: Bool

  init(history: History, of place: RepositoryPlace, in repository: RepositoryEntry) {
    // A checkout whose commit isn’t loaded yet has nowhere for its line to go, and shows its changes under File Status.
    let commits = Set(history.commits.map(\.id))
    // What isn’t committed anywhere is no part of a single branch’s history.
    let changed = (place.checkout == nil ? [] : repository.checkouts).compactMap { checkout -> Row? in
      guard let count = checkout.status.changes?.count, count > 0, !checkout.status.hasCommits || commits.contains(checkout.status.head)
      else { return nil }
      return .uncommitted(checkout, count: count)
    }
    let checkouts = Dictionary(grouping: repository.checkouts, by: \.status.head)
    rows = changed + history.commits.map { .commit($0, checkouts: checkouts[$0.id] ?? []) }
    let defaultBranch = repository.status?.defaultBranch
    let mainline =
      changed.first { if case .uncommitted(let checkout, _) = $0 { repository.isDefaultBranch(checkout.status.branch) } else { false } }?.id
      ?? history.commits.first { $0.isTip(of: defaultBranch) }?.id
    graph = CommitGraph(
      nodes: rows.map { row in
        switch row {
        case .uncommitted(let checkout, _): .init(id: row.id, parents: checkout.status.hasCommits ? [checkout.status.head] : [])
        case .commit(let commit, _): .init(id: commit.id, parents: commit.parents)
        }
      }, mainline: defaultBranch == nil ? nil : mainline)
    hasMore = history.hasMore
    isCurrent = history.tips == repository.historyTips(of: place)
  }

  /// What to show before anything was picked: the newest state of `place`. Nil when its last commit isn’t among those loaded so far.
  func initialRow(for place: RepositoryPlace) -> Row? {
    rows.first { $0.id == Row.uncommittedID(place.id) } ?? rows.first { $0.id == place.head }
  }

  /// Why there is no initial row. Nil while the history was read before the latest commit, which then only isn’t there yet.
  func missingCommit(of place: RepositoryPlace) -> String? {
    guard place.head != nil else { return "\(place.title) has no commits yet." }
    return isCurrent ? "The last commit of \(place.title) is further down in the history." : nil
  }
}

private extension Commit {
  func isTip(of branch: String?) -> Bool {
    guard let branch else { return false }
    return references.contains { reference in
      switch reference.kind {
      case .branch: ActivityReconciler.sameIdentity(reference.name, as: branch)
      // The remote’s own name comes first, and has no slash in any repository Git set up itself.
      case .remoteBranch:
        reference.name.pathComponents.first.flatMap { reference.name.path(below: $0) }.map {
          ActivityReconciler.sameIdentity($0, as: branch)
        } == true
      case .tag: false
      }
    }
  }
}
