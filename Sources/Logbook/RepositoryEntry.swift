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
  var branchName: String { status.branch ?? "Detached at \(status.head.prefix(7))" }
  init(status: CheckoutStatus, claims: [WorkItem] = [], detected: DetectedHarnessActivity? = nil) {
    self.status = status
    self.claims = claims
    self.detected = detected
  }

  var lastActivityAt: Date? {
    (claims.map(\.lastActivityAt) + [detected?.activityAt, status.latestChange?.modifiedAt, status.lastCommitAt].compactMap { $0 }).max()
  }

  func hasRecentSession(at date: Date) -> Bool {
    detected.map { $0.activityAt <= date && date.timeIntervalSince($0.activityAt) <= WorkItem.logUpdateGraceInterval } ?? false
  }

  /// The claim of a session that says it is working here.
  func workingClaim(at date: Date) -> WorkItem? { claims.first { $0.status == .active && !$0.isStale(at: date) } }

  /// A session says that it is working here, or a harness recorded one that was a short while ago.
  func isActive(at date: Date) -> Bool { workingClaim(at: date) != nil || hasRecentSession(at: date) }

  /// The agent to name for this checkout: the one that is working here, by its claim or as detected a short while ago, or else that of the
  /// newest claim. Without a claim, it is the last one detected.
  func harness(at date: Date) -> String? {
    if let claim = workingClaim(at: date) { return claim.harness }
    return hasRecentSession(at: date) ? detected?.harness : claims.first?.harness ?? detected?.harness
  }
}

extension CheckoutEntry {
  /// Who works here and how it is going, in a few words.
  func summary(at date: Date, askingHarness: String? = nil) -> String {
    switch status.location {
    case .outsideWorkspaces: return "Outside the workspaces"
    case .unreachable: return "Its folder is gone"
    case .inWorkspace: break
    }
    if let askingHarness { return "\(askingHarness.displayHarnessName), asked for a review" }
    if isActive(at: date), let harness = harness(at: date) { return "\(harness.displayHarnessName), working" }
    if let claim = claims.first {
      let state = claim.isStale(at: date) ? "quiet since \(claim.lastActivityAt.briefly(at: date))" : claim.status.rawValue
      return "\(claim.harness.displayHarnessName), \(state)"
    }
    if status.isMerged, status.changes?.count == 0 { return "Ready to clean up" }
    return status.lastCommitAt.map { "No session, \($0.briefly(at: date))" } ?? "No session"
  }
}

extension Date {
  /// How long ago while that is today’s work, then the day.
  func briefly(at now: Date) -> String {
    let age = now.timeIntervalSince(self)
    switch age {
    case ..<0: return formatted(date: .abbreviated, time: .shortened)
    case ..<60: return "just now"
    case ..<3_600: return "\(Int(age / 60)) min ago"
    case ..<86_400: return "\(Int(age / 3_600)) h ago"
    case ..<604_800: return Int(age / 86_400).counted("day") + " ago"
    default: return formatted(date: .abbreviated, time: .omitted)
    }
  }
}

extension Int {
  /// The number with what it counts, as in “1 commit” and “2 commits”.
  func counted(_ noun: String, plural: String? = nil) -> String { "\(self) " + (self == 1 ? noun : plural ?? noun + "s") }
}

/// One repository the configuration lists.
struct RepositoryEntry: Identifiable, Equatable, Sendable {
  let workspaceID: String
  let path: String
  /// Nil until a scan of the current workspaces has read it.
  let status: RepositoryStatus?
  let checkouts: [CheckoutEntry]
  /// The sessions that work here, then those that finished lately.
  let sessions: [RepositorySession]
  /// Local branches that aren’t checked out and have commits the default branch doesn’t.
  let unfinishedBranches: [DiscoveredWork]
  /// What the configuration says about its remote.
  let remoteDecision: LogbookConfiguration.RemoteDecision?

  var id: String { RepositoryStatus.id(workspaceID: workspaceID, path: path) }
  var name: String { URL(fileURLWithPath: path).lastPathComponent }
  /// The checked out branch, or why there is none to show.
  var summary: String {
    guard let status else { return "Not read yet" }
    switch status.condition {
    case .absent: return "Not on this Mac"
    case .unreadable: return "Couldn’t be read"
    case .read: return main?.branchName ?? "No checkout"
    }
  }
  func isDefaultBranch(_ branch: String?) -> Bool {
    guard let branch, let defaultBranch = status?.defaultBranch else { return false }
    return ActivityReconciler.sameIdentity(branch, as: defaultBranch)
  }
  var main: CheckoutEntry? { checkouts.first { $0.status.path == path } }
  var worktrees: [CheckoutEntry] { checkouts.filter { $0.status.path != path } }

  init(
    workspaceID: String, path: String, status: RepositoryStatus? = nil, checkouts: [CheckoutEntry] = [], sessions: [RepositorySession] = [],
    unfinishedBranches: [DiscoveredWork] = [], remoteDecision: LogbookConfiguration.RemoteDecision? = nil
  ) {
    self.workspaceID = workspaceID
    self.path = path
    self.status = status
    self.checkouts = checkouts
    self.sessions = sessions
    self.unfinishedBranches = unfinishedBranches
    self.remoteDecision = remoteDecision
  }
}

extension RepositoryEntry {
  /// Also those whose checkout is gone or has another branch by now.
  func openClaims(on branch: String) -> [WorkItem] {
    sessions.flatMap(\.claims).map(\.item).filter { $0.status.isOpen && ActivityReconciler.sameIdentity($0.branch, as: branch) }
  }

  /// The open claims that what is done here concerns, those of the checkout first. A session can also work on a branch that is checked out
  /// nowhere at the moment, or elsewhere than it said.
  func claims(on place: RepositoryPlace) -> [WorkItem] {
    let own = place.checkout?.claims ?? []
    return own + (place.branchName.map(openClaims) ?? []).filter { claim in !own.contains { $0.id == claim.id } }
  }

  /// The repository has another remote than the configuration says.
  struct RemoteDifference: Equatable {
    /// Nil when it has none.
    let current: String?
    let decision: LogbookConfiguration.RemoteDecision
  }

  /// Nil also when nothing is written down, or Git couldn’t say.
  var remoteDifference: RemoteDifference? {
    guard let remoteDecision, let status, status.condition == .read, let remotes = status.remotes,
      remotes.isEmpty || status.remoteAddress != nil
    else { return nil }
    switch (status.remoteAddress, remoteDecision.remote) {
    case (nil, .noRemote): return nil
    case (let current?, .address(let address)) where RemoteAddress.areSame(current, address): return nil
    default: return RemoteDifference(current: status.remoteAddress, decision: remoteDecision)
    }
  }

  /// Whether it is listed without being on this Mac.
  var isMissing: Bool { status?.condition == .absent }

  /// Where it can be had from, when it isn’t on this Mac.
  var cloneAddress: String? {
    guard isMissing, case .address(let address)? = remoteDecision?.remote else { return nil }
    return address
  }
}

/// A repository someone works in that no workspace lists, so that it can be added.
struct UnlistedRepository: Identifiable, Equatable, Sendable {
  let workspaceID: String
  let path: String
  let claims: [WorkItem]

  var id: String { RepositoryStatus.id(workspaceID: workspaceID, path: path) }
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
  case otherRemote

  static func badges(for checkout: CheckoutEntry, in repository: RepositoryEntry) -> [Self] {
    let status = checkout.status
    let hasOtherRemote = checkout.id == repository.path && repository.remoteDifference != nil
    var badges: [Self] = hasOtherRemote ? [.otherRemote] : []
    if let changes = status.changes, changes.conflictCount > 0 { badges.append(.conflicts(changes.conflictCount)) }
    if let changes = status.changes, changes.count > 0 { badges.append(.changes(changes.count)) }
    if status.isMerged { return badges + [.merged] }
    if let upstream = status.upstream { return badges + Self.badges(for: upstream) }
    if let ahead = status.aheadOfDefault, ahead > 0, let name = repository.status?.defaultBranch { badges.append(.ahead(ahead, of: name)) }
    // Said once, on the repository itself: a worktree without an upstream shows what it is ahead by.
    if checkout.id == repository.path, status.branch != nil, let remotes = repository.status?.remotes {
      if !remotes.isEmpty { badges.append(.unpublished) } else if !hasOtherRemote { badges.append(.noRemote) }
    }
    return badges
  }

  static func badges(for branch: Branch, in repository: RepositoryEntry) -> [Self] {
    if branch.isMerged { return [.merged] }
    if let upstream = repository.ownUpstream(of: branch) { return badges(for: upstream) }
    guard let ahead = branch.aheadOfDefault, ahead > 0, let name = repository.status?.defaultBranch else { return [] }
    return [.ahead(ahead, of: name)]
  }

  static func badges(for upstream: CheckoutStatus.Upstream) -> [Self] {
    if upstream.isGone { return [.upstreamGone(upstream.name)] }
    return (upstream.ahead > 0 ? [.ahead(upstream.ahead, of: upstream.name)] : [])
      + (upstream.behind > 0 ? [.behind(upstream.behind, of: upstream.name)] : [])
  }

  var explanation: String {
    switch self {
    case .conflicts(let count): count.counted("file") + " with conflicts"
    case .changes(let count): count.counted("uncommitted change")
    case .ahead(let count, let name): "\(count.counted("commit")) not on \(name)"
    case .behind(let count, let name): "\(count.counted("commit")) on \(name) not here yet"
    case .merged: "The default branch has all of its commits"
    case .upstreamGone(let name): "\(name) no longer exists on the remote"
    case .unpublished: "This branch has no upstream of its own"
    case .noRemote: "This repository has no remote"
    case .otherRemote: "Its remote isn’t the one in config.yml"
    }
  }
}
