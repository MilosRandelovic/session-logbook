import Foundation

public struct ActivityReconciler: Sendable {
  public init() {}

  public func merge(
    items: [WorkItem], discoveries: [DiscoveredWork], harnessActivity: [DetectedHarnessActivity], workspaces: [WorkspaceRoot] = [],
    evaluatedAt: Date
  ) -> [WorkItem] {
    let grants = stableGrants(workspaces)
    var titles: [String: String] = [:]
    for session in harnessActivity where session.activityAt <= evaluatedAt && session.verifiedCheckout != nil {
      if let title = session.sessionTitle { titles[SessionGroup.identity(harness: session.harness, sessionID: session.sessionID)] = title }
    }
    return items.map { item in
      var merged = item
      if merged.sessionTitle == nil, !titles.isEmpty {
        merged.sessionTitle = titles[SessionGroup.identity(harness: item.harness, sessionID: item.sessionID)]
      }
      guard item.status.isOpen else { return merged }
      let authorized = authorizedPath(item, grants: grants) != nil
      let gitActivityAt =
        authorized
        ? discoveries.lazy.filter { claimMatches(item, discovery: $0, grants: grants) }.compactMap {
          $0.detectedActivityAt(noLaterThan: evaluatedAt)
        }.max() : nil
      let sessionActivityAt =
        authorized
        ? harnessActivity.lazy.filter { $0.activityAt.timeIntervalSince1970.isFinite && $0.activityAt <= evaluatedAt }.filter {
          activity($0, matches: item, items: items, grants: grants)
        }.map(\.activityAt).max() : nil
      guard let latest = [gitActivityAt, sessionActivityAt].compactMap({ $0 }).max(), latest > (item.observedActivityAt ?? .distantPast)
      else { return merged }
      merged.observedActivityAt = latest
      return merged
    }
  }

  public func claimMatches(_ item: WorkItem, discovery: DiscoveredWork, workspaces: [WorkspaceRoot] = []) -> Bool {
    claimMatches(item, discovery: discovery, grants: stableGrants(workspaces))
  }

  /// The same rule for a checkout the repository list shows, which can be one without work of its own.
  public func claimMatches(_ item: WorkItem, checkout: CheckoutStatus, of repository: RepositoryStatus, workspaces: [WorkspaceRoot]) -> Bool
  {
    // Most claims are on another branch, which is known without looking at the folders of the workspaces.
    guard let branch = checkout.branch, Self.sameIdentity(item.branch, as: branch) else { return false }
    return claimMatches(
      item,
      discovery: DiscoveredWork(
        workspaceID: repository.workspaceID, repositoryPath: repository.path, repositoryName: repository.name, branch: branch,
        worktreePath: checkout.path, lastCommitSubject: ""), workspaces: workspaces)
  }

  /// The folder that each path in these claims stands for. A path under no stable grant stays as it is written, because a claim alone must
  /// not make the app look at it.
  public func folders(of items: [WorkItem], workspaces: [WorkspaceRoot]) -> [String: String] {
    let grants = stableGrants(workspaces)
    let paths = Set(items.flatMap { [$0.repositoryPath, $0.worktreePath].compactMap { $0 } })
    return Dictionary(uniqueKeysWithValues: paths.compactMap { path in matchingPath(path, grants: grants).map { (path, $0) } })
  }

  private func claimMatches(_ item: WorkItem, discovery: DiscoveredWork, grants: [WorkspacePathGrant]) -> Bool {
    guard item.hasEligiblePaths, !discovery.isDetachedCheckout, Self.sameIdentity(item.branch, as: discovery.branch) else { return false }
    if let worktreePath = item.worktreePath {
      guard let discoveredCheckout = discovery.worktreePath, let claimPath = matchingPath(worktreePath, grants: grants),
        let checkoutPath = matchingPath(discoveredCheckout, grants: grants)
      else { return false }
      return claimPath == checkoutPath
    }
    let claimPaths = [item.repositoryPath, item.worktreePath].compactMap { $0 }.compactMap { matchingPath($0, grants: grants) }
    let discoveryPaths = [discovery.repositoryPath, discovery.worktreePath].compactMap { $0 }.compactMap {
      matchingPath($0, grants: grants)
    }
    return !Set(claimPaths).isDisjoint(with: discoveryPaths)
  }

  private func activity(_ activity: DetectedHarnessActivity, matches item: WorkItem, items: [WorkItem], grants: [WorkspacePathGrant])
    -> Bool
  {
    guard Self.canonicalHarness(activity.harness) == Self.canonicalHarness(item.harness) else { return false }
    guard let checkout = activity.verifiedCheckout else { return false }
    guard let headChangedAt = checkout.headChangedAt, let verifiedAt = checkout.verifiedAt, activity.activityAt >= headChangedAt,
      activity.activityAt <= verifiedAt
    else { return false }
    if let branch = activity.branch, !Self.sameIdentity(branch, as: checkout.branch) { return false }
    guard let checkoutPath = standardizedPath(checkout.path) else { return false }
    let eligibleItems = items.filter {
      $0.hasEligiblePaths && $0.status.isOpen && Self.canonicalHarness($0.harness) == Self.canonicalHarness(activity.harness)
    }
    let candidates = eligibleItems.filter { candidate in
      return Self.sameIdentity(candidate.branch, as: checkout.branch) && authorizedPath(candidate, grants: grants) == checkoutPath
    }
    let owned = candidates.filter { Self.sameIdentity($0.sessionID, as: activity.sessionID) }
    if owned.count == 1 { return owned[0].id == item.id }
    return !eligibleItems.contains { Self.sameIdentity($0.sessionID, as: activity.sessionID) } && candidates.count == 1
      && candidates[0].id == item.id
  }

  // Opaque claim identity follows SQLite's binary equality rather than canonical Unicode equivalence.
  public static func sameIdentity(_ identity: String, as other: String) -> Bool { identity.utf8.elementsEqual(other.utf8) }

  public static func canonicalHarness(_ harness: String) -> String {
    switch harness.lowercased().replacingOccurrences(of: "_", with: "-") {
    case "claude", "claude-code", "claudecode": "claude-code"
    case "grok", "grok-build": "grok"
    default: harness.lowercased()
    }
  }

  private func stableGrants(_ workspaces: [WorkspaceRoot]) -> [WorkspacePathGrant] {
    workspaces.filter(\.hasStablePath).flatMap { root in
      ([root.path] + root.aliases).map { WorkspacePathGrant(lexicalPath: $0, canonicalRoot: root.path) }
    }
  }

  private func authorizedPath(_ item: WorkItem, grants: [WorkspacePathGrant]) -> String? {
    guard item.hasEligiblePaths else { return nil }
    let resolution = workspacePathResolution(item.worktreePath ?? item.repositoryPath, grants: grants)
    guard resolution.authorizedRoot != nil else { return nil }
    return standardizedPath(resolution.path)
  }

  private func matchingPath(_ path: String, grants: [WorkspacePathGrant]) -> String? {
    guard standardizedPath(path) != nil else { return nil }
    // A path under no stable grant stays lexical; only current stable grants permit resolution.
    return standardizedPath(workspacePathResolution(path, grants: grants).path)
  }

  private func standardizedPath(_ value: String) -> String? {
    guard value.utf8.first == 0x2F, !value.utf8.contains(0) else { return nil }
    return macOSRootAlias(URL(fileURLWithPath: value).standardizedFileURL.path)
  }
}
