import Foundation
import LogbookCore

/// One checkout as the Repositories tab shows it: what the scan read, and who is working there.
struct CheckoutEntry: Identifiable, Equatable, Sendable {
  let status: CheckoutStatus
  /// Open claims on this checkout, the most recently active first.
  let claims: [WorkItem]
  /// The latest session a harness recorded here, whether or not it has a claim.
  let detected: DetectedHarnessActivity?

  var id: String { status.path }
  /// The agent to name for this checkout.
  var harness: String? { claims.first?.harness ?? detected?.harness }

  init(status: CheckoutStatus, claims: [WorkItem] = [], detected: DetectedHarnessActivity? = nil) {
    self.status = status
    self.claims = claims
    self.detected = detected
  }

  func hasRecentSession(at date: Date) -> Bool {
    detected.map { $0.activityAt <= date && date.timeIntervalSince($0.activityAt) <= WorkItem.logUpdateGraceInterval } ?? false
  }

  /// A session says that it is working here, or a harness recorded one that was a short while ago.
  func isActive(at date: Date) -> Bool { claims.contains { $0.status == .active && !$0.isStale(at: date) } || hasRecentSession(at: date) }
}

/// One repository the configuration lists.
struct RepositoryEntry: Identifiable, Equatable, Sendable {
  let workspaceID: String
  let path: String
  /// Nil until a scan of the current workspaces has read it.
  let status: RepositoryStatus?
  let checkouts: [CheckoutEntry]

  var id: String { workspaceID + ":" + path }
  var name: String { URL(fileURLWithPath: path).lastPathComponent }
  var main: CheckoutEntry? { checkouts.first { $0.status.path == path } }
  var worktrees: [CheckoutEntry] { checkouts.filter { $0.status.path != path } }

  init(workspaceID: String, path: String, status: RepositoryStatus? = nil, checkouts: [CheckoutEntry] = []) {
    self.workspaceID = workspaceID
    self.path = path
    self.status = status
    self.checkouts = checkouts
  }
}

/// A repository someone works in that no workspace lists, so that it can be added.
struct UnlistedRepository: Identifiable, Equatable, Sendable {
  let workspaceID: String
  let path: String
  let claims: [WorkItem]

  var id: String { workspaceID + ":" + path }
  var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

/// What a row says about a checkout at a glance, in the order it is drawn.
enum RepositoryBadge: Equatable, Hashable {
  case conflicts(Int)
  case changes(Int)
  case ahead(Int, of: String)
  case behind(Int, of: String)
  case merged
  case upstreamGone(String)
  case unpublished
  case noRemote

  static func badges(for checkout: CheckoutEntry, in repository: RepositoryEntry) -> [Self] {
    let status = checkout.status
    var badges: [Self] = []
    if let changes = status.changes, changes.conflictCount > 0 { badges.append(.conflicts(changes.conflictCount)) }
    if let changes = status.changes, changes.count > 0 { badges.append(.changes(changes.count)) }
    if status.isMerged { return badges + [.merged] }
    if let upstream = status.upstream {
      if upstream.isGone { badges.append(.upstreamGone(upstream.name)) }
      if upstream.ahead > 0 { badges.append(.ahead(upstream.ahead, of: upstream.name)) }
      if upstream.behind > 0 { badges.append(.behind(upstream.behind, of: upstream.name)) }
      return badges
    }
    if let ahead = status.aheadOfDefault, ahead > 0, let name = repository.status?.defaultBranch { badges.append(.ahead(ahead, of: name)) }
    // Said once, on the repository itself: a worktree without an upstream shows what it is ahead by.
    if checkout.id == repository.path, status.branch != nil, let remotes = repository.status?.remotes {
      badges.append(remotes.isEmpty ? .noRemote : .unpublished)
    }
    return badges
  }

  var explanation: String {
    switch self {
    case .conflicts(let count): count == 1 ? "1 file with conflicts" : "\(count) files with conflicts"
    case .changes(let count): count == 1 ? "1 uncommitted change" : "\(count) uncommitted changes"
    case .ahead(let count, let name): "\(Self.commits(count)) not on \(name)"
    case .behind(let count, let name): "\(Self.commits(count)) on \(name) not here yet"
    case .merged: "The default branch has all of its commits"
    case .upstreamGone(let name): "\(name) no longer exists on the remote"
    case .unpublished: "This branch isn’t on a remote"
    case .noRemote: "This repository has no remote"
    }
  }

  private static func commits(_ count: Int) -> String { count == 1 ? "1 commit" : "\(count) commits" }
}
