import Foundation
import LogbookCore

/// A session registered in Logbook, as far as it worked in one repository.
struct RepositorySession: Identifiable, Equatable, Sendable {
  struct Claim: Identifiable, Equatable, Sendable {
    let item: WorkItem
    /// The path of the checkout it works in, as long as that is there and has its branch.
    let checkout: String?
    var id: String { item.id }
  }

  let id: String
  let harness: String
  let title: String
  /// What it works on here. Once it has finished everything, what it worked on last.
  let claims: [Claim]
  /// Every claim of it here that is open or was finished within `finishedInterval`, also while it works on something else.
  private let listedClaims: [Claim]

  /// How long a session stays listed after it has finished.
  static let finishedInterval: TimeInterval = 30 * 24 * 60 * 60

  /// Nil without claims.
  init?(_ claims: [Claim]) {
    let recent = claims.sorted { $0.item.lastActivityAt > $1.item.lastActivityAt }
    guard let latest = recent.first else { return nil }
    let open = recent.filter(\.item.status.isOpen)
    id = SessionGroup.identity(harness: latest.item.harness, sessionID: latest.item.sessionID)
    harness = latest.item.harness
    title = recent.lazy.compactMap(\.item.sessionTitle).first ?? latest.item.summary
    self.claims = open.isEmpty ? [latest] : open
    listedClaims = recent
  }

  func claim(for item: WorkItem) -> Claim? { listedClaims.first { $0.id == item.id } }

  var isOpen: Bool { claims.contains(where: \.item.status.isOpen) }
  var lastActivityAt: Date { claims.map(\.item.lastActivityAt).max() ?? .distantPast }

  static func isListed(_ item: WorkItem, at date: Date) -> Bool {
    item.status.isOpen || date.timeIntervalSince(item.closedAt ?? item.updatedAt) <= finishedInterval
  }

  /// Those still at work first, then the most recent.
  static func precedes(_ left: Self, _ right: Self) -> Bool {
    if left.isOpen != right.isOpen { return left.isOpen }
    return left.lastActivityAt == right.lastActivityAt ? left.id < right.id : left.lastActivityAt > right.lastActivityAt
  }

  func summary(at date: Date) -> String {
    isOpen ? "\(harness.displayHarnessName), updated \(lastActivityAt.briefly(at: date))" : finished(at: date)
  }

  /// What it is doing, for the header of its page.
  func state(at date: Date) -> String {
    let name = harness.displayHarnessName
    guard let claim = claims.first(where: { $0.item.status == .active }) ?? claims.first, isOpen else { return finished(at: date) }
    if claim.item.isStale(at: date) { return "\(name), quiet since \(claim.item.lastActivityAt.briefly(at: date))" }
    guard claim.item.status == .active else { return "\(name), \(claim.item.status.rawValue)" }
    let age = date.timeIntervalSince(claim.item.createdAt)
    guard age >= 60 else { return "\(name), working" }
    let duration = Duration.seconds(age).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    return "\(name), working for \(duration)"
  }

  private func finished(at date: Date) -> String {
    let item = claims.first?.item
    let state = item?.status == .abandoned ? "abandoned" : "finished"
    return "\(harness.displayHarnessName), \(state) \((item?.closedAt ?? lastActivityAt).briefly(at: date))"
  }
}

extension [RepositoryEntry] {
  /// Where a claim is to be seen: the checkout it works in, or its session when it has none. One that asks for a review is wherever its branch
  /// is by now, because a session has nothing to review. Nil when its repository isn’t listed or no scan has looked at it yet, and for a claim
  /// that was finished too long ago to be listed.
  func location(of item: WorkItem, isAskingForReview: Bool) -> (repository: RepositoryEntry, item: RepositoryOutline.Item)? {
    for repository in self {
      for session in repository.sessions {
        guard let claim = session.claim(for: item) else { continue }
        if let checkout = claim.checkout { return (repository, .checkout(checkout)) }
        return (repository, (isAskingForReview ? repository.location(ofBranch: item.branch) : nil) ?? .session(session.id))
      }
    }
    return nil
  }
}

private extension RepositoryEntry {
  func location(ofBranch name: String) -> RepositoryOutline.Item? {
    let isIt = { (branch: String) in ActivityReconciler.sameIdentity(branch, as: name) }
    if let checkout = checkouts.first(where: { $0.status.branch.map(isIt) == true }) { return .checkout(checkout.id) }
    return unfinishedBranches.first { isIt($0.branch) }.map { .branch(Branch.id($0.branch)) }
  }
}
