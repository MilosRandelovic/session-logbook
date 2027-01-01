import Foundation
import LogbookCore

/// A display snapshot. Filesystem checks are repeated on each refresh, before the snapshot reaches the window.
struct WorkspaceInventory: Equatable, Sendable {
  struct Contents: Equatable, Sendable {
    var items: [WorkItem] = []
    var discoveries: [DiscoveredWork] = []
    var unclaimed: [DiscoveredWork] = []

    func currentCount(archivedThemes: Set<String>) -> Int {
      items.count { $0.status.isOpen && !archivedThemes.contains($0.theme) } + unclaimed.count
    }
  }

  var all = Contents()
  var byWorkspace: [String: Contents] = [:]
  /// Every listed repository, in the configuration’s order.
  var repositories: [RepositoryEntry] = []
  var unlisted: [UnlistedRepository] = []

  init() {}

  init(
    items: [WorkItem], workspaces: [WorkspaceRoot], discoveries: [DiscoveredWork], repositories: [RepositoryStatus] = [],
    harnessActivity: [DetectedHarnessActivity], configuration: LogbookConfiguration = .init(), at date: Date
  ) {
    let reconciler = ActivityReconciler()
    let effective = reconciler.merge(
      items: items, discoveries: discoveries, harnessActivity: harnessActivity, workspaces: workspaces, evaluatedAt: date)
    let claimsByBranch = Dictionary(grouping: items.indices) { Data(items[$0].branch.utf8) }
    // Compute each discovery's owners once, including closed claims for workspace association.
    let owners = discoveries.map { discovery in
      (claimsByBranch[Data(discovery.branch.utf8)] ?? []).filter {
        reconciler.claimMatches(items[$0], discovery: discovery, workspaces: workspaces)
      }
    }
    let unclaimed = owners.map { !$0.contains(where: { items[$0].status.isOpen }) }
    all = Contents(
      items: effective, discoveries: discoveries, unclaimed: discoveries.indices.filter { unclaimed[$0] }.map { discoveries[$0] })
    for workspace in workspaces {
      let indices = discoveries.indices.filter { Self.contains(discoveries[$0], in: workspace) }
      let associated = Set(indices.flatMap { owners[$0] })
      let scopedItems = effective.indices.filter { index in
        let item = effective[index]
        return associated.contains(index)
          || [item.repositoryPath, item.worktreePath].compactMap { $0 }.contains { pathIsAssociatedWithWorkspace($0, workspace: workspace) }
      }
      byWorkspace[workspace.id] = Contents(
        items: scopedItems.map { effective[$0] }, discoveries: indices.map { discoveries[$0] },
        unclaimed: indices.filter { unclaimed[$0] }.map { discoveries[$0] })
    }
    let statuses = Dictionary(repositories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let openClaims = Dictionary(grouping: effective.filter(\.status.isOpen)) { Data($0.branch.utf8) }
    let sessions = Dictionary(grouping: harnessActivity.filter { $0.activityAt <= date }) {
      $0.verifiedCheckout.map { canonicalWorkspacePath($0.path) }
    }
    let listedClaims = effective.filter { RepositorySession.isListed($0, at: date) }
    let folders = reconciler.folders(of: listedClaims, workspaces: workspaces)
    let claimsByFolder = Self.claimsByFolder(listedClaims, folders: folders)
    let branches = Dictionary(grouping: discoveries.filter { $0.worktreePath == nil && !$0.isDetachedCheckout }, by: \.repositoryPath)
    self.repositories = workspaces.flatMap { workspace in
      let remotes = configuration.remotes(in: workspace)
      return workspace.repositories.map { path in
        let listed = RepositoryEntry(workspaceID: workspace.id, path: path, remoteDecision: remotes[path])
        guard let status = statuses[listed.id] else { return listed }
        return RepositoryEntry(
          workspaceID: workspace.id, path: path, status: status,
          checkouts: status.checkouts.map { checkout in
            let claims = checkout.branch.flatMap { openClaims[Data($0.utf8)] } ?? []
            return CheckoutEntry(
              status: checkout,
              claims: claims.filter { reconciler.claimMatches($0, checkout: checkout, of: status, workspaces: workspaces) }.sorted {
                $0.lastActivityAt > $1.lastActivityAt
              }, detected: sessions[Self.folder(of: checkout)]?.max { $0.activityAt < $1.activityAt })
          },
          sessions: Self.sessions(of: status, claimsByFolder: claimsByFolder) { claim, checkout in
            reconciler.claimMatches(claim, checkout: checkout, of: status, workspaces: workspaces)
          }, unfinishedBranches: Self.branches(Self.folders(of: status).flatMap { branches[$0] ?? [] }, of: status),
          remoteDecision: listed.remoteDecision)
      }
    }
    unlisted = Self.unlisted(effective.filter(\.status.isOpen), in: workspaces, repositories: self.repositories)
  }

  /// Claims by each folder they name.
  private static func claimsByFolder(_ claims: [WorkItem], folders: [String: String]) -> [String: [WorkItem]] {
    var result: [String: [WorkItem]] = [:]
    for claim in claims {
      for folder in Set([claim.repositoryPath, claim.worktreePath].compactMap { $0.flatMap { folders[$0] } }) {
        result[folder, default: []].append(claim)
      }
    }
    return result
  }

  /// A listed path keeps the configuration’s spelling, while the scan resolves those of worktrees.
  private static func folder(of checkout: CheckoutStatus) -> String {
    checkout.location == .inWorkspace ? canonicalWorkspacePath(checkout.path) : checkout.path
  }
  private static func folders(of status: RepositoryStatus) -> Set<String> {
    Set([canonicalWorkspacePath(status.path)] + status.checkouts.map(folder))
  }
  /// Those that no checkout has. A worktree that couldn’t be proven to be there is found as a branch as well.
  private static func branches(_ found: [DiscoveredWork], of status: RepositoryStatus) -> [DiscoveredWork] {
    let checkedOut = Set(status.checkouts.compactMap { $0.branch.map { Data($0.utf8) } })
    return found.filter { $0.workspaceID == status.workspaceID && !checkedOut.contains(Data($0.branch.utf8)) }
  }

  private static func sessions(
    of status: RepositoryStatus, claimsByFolder: [String: [WorkItem]], matches: (_ claim: WorkItem, _ checkout: CheckoutStatus) -> Bool
  ) -> [RepositorySession] {
    let claims = Dictionary(
      folders(of: status).flatMap { claimsByFolder[$0] ?? [] }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
    ).values
    return Dictionary(grouping: claims) { SessionGroup.identity(harness: $0.harness, sessionID: $0.sessionID) }.values.compactMap {
      claims in RepositorySession(claims.map { claim in .init(item: claim, checkout: status.checkouts.first { matches(claim, $0) }?.path) })
    }.sorted { RepositorySession.precedes($0, $1) }
  }

  /// Repositories that open claims name, inside a workspace but not listed there.
  private static func unlisted(_ claims: [WorkItem], in workspaces: [WorkspaceRoot], repositories: [RepositoryEntry])
    -> [UnlistedRepository]
  {
    let known = Set(repositories.flatMap { [canonicalWorkspacePath($0.path)] + $0.checkouts.map(\.status.path) })
    let locations = Dictionary(
      uniqueKeysWithValues: Set(claims.map(\.repositoryPath)).map { path in (path, FolderLocation(path, workspaces: workspaces)) })
    let claimsByRepository = Dictionary(grouping: claims) { claim -> String? in
      // A claim can outlive the folder it names, which then can’t be added, and it can name a worktree.
      guard case .checkout(let checkout, let main) = locations[claim.repositoryPath] else { return nil }
      return main ?? checkout
    }
    return claimsByRepository.compactMap { path, claims in
      guard let path, !known.contains(path) else { return nil }
      return workspaces.closest { contains(path, in: $0) }.map { UnlistedRepository(workspaceID: $0.id, path: path, claims: claims) }
    }.sorted { $0.path < $1.path }
  }

  static func contains(_ discovery: DiscoveredWork, in workspace: WorkspaceRoot) -> Bool {
    [discovery.repositoryPath, discovery.worktreePath].compactMap { $0 }.contains { contains($0, in: workspace) }
  }
  private static func contains(_ path: String, in workspace: WorkspaceRoot) -> Bool {
    guard workspace.hasStablePath else { return false }
    let aliases = Dictionary(workspace.aliases.map { ($0, workspace.path) }, uniquingKeysWith: { first, _ in first })
    return pathIsInsideWorkspace(path, workspaces: [workspace.path], aliases: aliases)
  }
}

extension [WorkspaceRoot] {
  /// The one that something belongs to. Of workspaces inside one another, that is the innermost one.
  func closest(where contains: (_ workspace: WorkspaceRoot) -> Bool) -> WorkspaceRoot? {
    filter(contains).max { $0.path.utf8.count < $1.path.utf8.count }
  }
}
