import Foundation
import LogbookCore

enum RepositoryStatusFilter: String, Codable, CaseIterable, Identifiable {
  case all = "All"
  case active = "Active"
  case changed = "Changed"
  case behind = "Behind"
  case merged = "Merged"

  var id: String { rawValue }

  func includes(_ checkout: CheckoutEntry, at date: Date) -> Bool {
    switch self {
    case .all: true
    case .active: checkout.isActive(at: date)
    case .changed: (checkout.status.changes?.count ?? 0) > 0
    case .behind: (checkout.status.upstream?.behind ?? 0) > 0
    case .merged: checkout.status.isMerged
    }
  }
}

/// Which repositories the list shows and how, apart from their status. Kept between launches.
struct RepositoryViewOptions: Codable, Equatable {
  enum Worktrees: String, Codable, CaseIterable { case all, with, without }
  enum CheckedOut: String, Codable, CaseIterable { case any, defaultBranch, otherBranch }
  enum Remote: String, Codable, CaseIterable { case any, published, unpublished }
  enum Order: String, Codable, CaseIterable { case name, lastCommit, mostBehind }
  enum Agent: Codable, Equatable, Hashable {
    case any
    case none
    /// By the name `ActivityReconciler.canonicalHarness` gives it.
    case harness(String)
  }

  var worktrees = Worktrees.all
  var showsWorktrees = true
  /// By path, because a workspace keeps its folder when it is renamed.
  var hiddenWorkspaces: Set<String> = []
  var checkedOut = CheckedOut.any
  var agent = Agent.any
  var remote = Remote.any
  var order = Order.name

  /// The options that leave some of these workspaces or their repositories out, each with a name for it and a way back.
  func filters(among workspaces: [WorkspaceRoot]) -> [Filter] {
    var filters: [Filter] = []
    if worktrees != .all {
      filters.append(Filter(id: .worktrees, name: worktrees == .with ? "With worktrees" : "Without worktrees") { $0.worktrees = .all })
    }
    let shown = workspaces.filter { !hiddenWorkspaces.contains($0.path) }
    if shown.count < workspaces.count {
      let name = shown.count == 1 ? "\(shown[0].name) only" : "Some workspaces"
      filters.append(Filter(id: .workspaces, name: name) { $0.hiddenWorkspaces = [] })
    }
    if checkedOut != .any {
      let name = checkedOut == .defaultBranch ? "On default branch" : "Not on default branch"
      filters.append(Filter(id: .checkedOut, name: name) { $0.checkedOut = .any })
    }
    switch agent {
    case .any: break
    case .none: filters.append(Filter(id: .agent, name: "No agent") { $0.agent = .any })
    case .harness(let name): filters.append(Filter(id: .agent, name: name.displayHarnessName) { $0.agent = .any })
    }
    if remote != .any {
      filters.append(Filter(id: .remote, name: remote == .published ? "Published" : "Not published") { $0.remote = .any })
    }
    return filters
  }

  struct Filter: Identifiable {
    enum Kind { case worktrees, workspaces, checkedOut, agent, remote }
    let id: Kind
    let name: String
    let remove: (_ options: inout RepositoryViewOptions) -> Void
  }

  func includes(_ repository: RepositoryEntry, at date: Date) -> Bool {
    let includesWorktrees =
      switch worktrees {
      case .all: true
      case .with: !repository.worktrees.isEmpty
      case .without: repository.worktrees.isEmpty
      }
    let isOnDefault = repository.main.map { repository.isDefaultBranch($0.status.branch) } ?? false
    let isPublished = repository.main?.status.upstream.map { !$0.isGone } ?? false
    let agents = Set(repository.checkouts.compactMap { $0.harness(at: date) }.map(ActivityReconciler.canonicalHarness))
    let includesAgent =
      switch agent {
      case .any: true
      case .none: agents.isEmpty
      case .harness(let name): agents.contains(name)
      }
    return includesWorktrees && includesAgent && (checkedOut == .any || isOnDefault == (checkedOut == .defaultBranch))
      && (remote == .any || isPublished == (remote == .published))
  }

  func isOrderedBefore(_ left: RepositoryEntry, _ right: RepositoryEntry) -> Bool {
    switch order {
    case .name: break
    case .lastCommit:
      let (leftDate, rightDate) = (left.lastCommitAt, right.lastCommitAt)
      if leftDate != rightDate { return leftDate > rightDate }
    case .mostBehind:
      let (leftCount, rightCount) = (left.main?.status.upstream?.behind ?? 0, right.main?.status.upstream?.behind ?? 0)
      if leftCount != rightCount { return leftCount > rightCount }
    }
    let comparison = left.name.localizedStandardCompare(right.name)
    return comparison == .orderedSame ? left.path < right.path : comparison == .orderedAscending
  }
}

extension RepositoryEntry { var lastCommitAt: Date { checkouts.compactMap(\.status.lastCommitAt).max() ?? .distantPast } }

/// The sidebar’s content: the listed repositories grouped by workspace, with what the filters leave.
struct RepositoryList: Equatable {
  struct Row: Identifiable, Equatable {
    let repository: RepositoryEntry
    /// The worktrees to show under it. Fewer than it has when a filter leaves some out.
    let worktrees: [CheckoutEntry]
    var id: String { repository.id }
  }

  struct Section: Identifiable, Equatable {
    let workspace: WorkspaceRoot
    let rows: [Row]
    let unlisted: [UnlistedRepository]
    /// Whether the search or the filters leave out some of its repositories.
    let isPart: Bool
    var id: String { workspace.id }
    var otherRemoteCount: Int { rows.count { $0.repository.remoteDifference != nil } }

    /// The main checkouts that have a remote to ask.
    var fetched: [CheckoutEditor.Round.Turn] {
      rows.map(\.repository).filter { $0.main?.status.location == .inWorkspace && $0.status?.remotes?.isEmpty == false }.map {
        .init(checkouts: [$0.path], repository: $0.checkouts.map(\.id))
      }
    }

    /// The checkouts that lack commits of their upstream.
    var behind: [CheckoutEntry] { rows.flatMap(behind) }

    /// Those of them that can have the commits without a question. One with commits of its own needs a merge, and files aren’t to change under
    /// a session at work.
    func pulled(at date: Date) -> [CheckoutEditor.Round.Turn] {
      rows.compactMap { row in
        let checkouts = behind(in: row).filter {
          $0.status.location == .inWorkspace && $0.status.upstream?.ahead == 0 && !$0.isActive(at: date)
        }
        return checkouts.isEmpty ? nil : .init(checkouts: checkouts.map(\.id), repository: row.repository.checkouts.map(\.id))
      }
    }

    /// The worktrees that are of no more use.
    var merged: [CleanupTarget] {
      rows.flatMap { row in
        row.worktrees.filter(\.status.isMerged).map {
          CleanupTarget(repositoryPath: row.repository.path, branch: $0.status.branch, worktreePath: $0.id)
        }
      }
    }

    /// Only what is shown, so that nothing happens to a worktree that a filter leaves out.
    private func behind(in row: Row) -> [CheckoutEntry] {
      ((row.repository.main.map { [$0] } ?? []) + row.worktrees).filter { RepositoryStatusFilter.behind.includes($0, at: .distantPast) }
    }
  }

  let sections: [Section]
  var isEmpty: Bool { sections.allSatisfy { $0.rows.isEmpty && $0.unlisted.isEmpty } }

  init(
    workspaces: [WorkspaceRoot], repositories: [RepositoryEntry], unlisted: [UnlistedRepository] = [],
    filter: RepositoryStatusFilter = .all, options: RepositoryViewOptions = RepositoryViewOptions(), search: String = "", at date: Date
  ) {
    let terms = search.split(whereSeparator: \.isWhitespace).map(String.init)
    let found: (_ texts: [String?]) -> Bool = { texts in
      terms.allSatisfy { term in texts.contains { $0?.localizedStandardContains(term) == true } }
    }
    let byWorkspace = Dictionary(grouping: repositories, by: \.workspaceID)
    let unlistedByWorkspace = Dictionary(grouping: unlisted, by: \.workspaceID)
    // A repository nobody has listed has no status to filter by.
    let showsUnlisted = filter == .all && options.filters(among: workspaces).allSatisfy { $0.id == .workspaces }
    sections = workspaces.filter { !options.hiddenWorkspaces.contains($0.path) }.map { workspace in
      let listed = byWorkspace[workspace.id] ?? []
      let rows = listed.filter { options.includes($0, at: date) }.compactMap { repository -> Row? in
        let isFound = found([repository.name, repository.main?.status.branch])
        let worktrees = repository.worktrees.filter {
          filter.includes($0, at: date) && (isFound || found([repository.name, $0.status.branch]))
        }
        let isIncluded = isFound && (filter == .all || repository.main.map { filter.includes($0, at: date) } == true)
        guard isIncluded || !worktrees.isEmpty else { return nil }
        return Row(repository: repository, worktrees: options.showsWorktrees ? worktrees.sorted(by: Self.isOrderedBefore) : [])
      }
      return Section(
        workspace: workspace, rows: rows.sorted { options.isOrderedBefore($0.repository, $1.repository) },
        unlisted: showsUnlisted ? (unlistedByWorkspace[workspace.id] ?? []).filter { found([$0.name]) } : [],
        isPart: rows.count < listed.count)
    }
  }

  private static func isOrderedBefore(_ left: CheckoutEntry, _ right: CheckoutEntry) -> Bool {
    let comparison = (left.status.branch ?? "").localizedStandardCompare(right.status.branch ?? "")
    return comparison == .orderedSame ? left.id < right.id : comparison == .orderedAscending
  }
}

extension RepositoryStatusFilter {
  func includes(_ checkouts: [CheckoutEntry], at date: Date) -> Bool { checkouts.contains { includes($0, at: date) } }
}
