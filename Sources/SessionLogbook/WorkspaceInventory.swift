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

  init() {}

  init(
    items: [WorkItem], workspaces: [WorkspaceRoot], discoveries: [DiscoveredWork], harnessActivity: [DetectedHarnessActivity], at date: Date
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
  }

  static func contains(_ discovery: DiscoveredWork, in workspace: WorkspaceRoot) -> Bool {
    guard workspace.hasStablePath else { return false }
    let aliases = Dictionary(workspace.aliases.map { ($0, workspace.path) }, uniquingKeysWith: { first, _ in first })
    return [discovery.repositoryPath, discovery.worktreePath].compactMap { $0 }.contains {
      pathIsInsideWorkspace($0, workspaces: [workspace.path], aliases: aliases)
    }
  }
}
