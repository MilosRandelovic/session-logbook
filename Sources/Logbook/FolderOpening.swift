import LogbookCore
import SwiftUI

/// Opens the checkout that a folder is in, which is what the `logbook` command asks for.
struct FolderOpening: ViewModifier {
  let model: LogbookModel
  let tabs: OpenedTabs
  /// The scan that knows everything there was when the folder was opened.
  @State private var lastScan: Int?
  @State private var unknown: UnknownFolder?
  @Environment(\.openSettings) private var openSettings

  private struct Search: Equatable {
    let folder: URL?
    let scan: Int
  }

  private struct UnknownFolder {
    let url: URL
    let isInWorkspace: Bool
  }

  func body(content: Content) -> some View {
    content.onOpenURL { if $0.isFileURL { tabs.folder = $0 } }.handlesExternalEvents(preferring: ["*"], allowing: ["*"]).onChange(
      of: Search(folder: tabs.folder, scan: model.scanRevision), initial: true
    ) { look() }.alert(
      unknown.map { "“\($0.url.lastPathComponent)” Isn’t in \($0.isInWorkspace ? "Logbook" : "a Workspace")" } ?? "",
      isPresented: Binding(get: { unknown != nil }, set: { if !$0 { unknown = nil } }), presenting: unknown
    ) { folder in
      if folder.isInWorkspace { Button("Add Repository") { add(folder.url) } } else { Button("Open Settings…") { openSettings() } }
      Button("Cancel", role: .cancel) {}
    } message: { folder in
      Text(
        folder.isInWorkspace
          ? "Add \(folder.url.path.abbreviatedPath) to the repositories of its workspace to open it."
          : "Logbook shows the repositories of its workspaces. Add a workspace that \(folder.url.path.abbreviatedPath) is in first.")
    }
  }

  private func look() {
    // What is listed is known only after a scan.
    guard let folder = tabs.folder, model.scanRevision > 0 else { return }
    switch FolderLocation(folder, workspaces: model.workspaces) {
    case .outside: unknown = UnknownFolder(url: folder, isInWorkspace: false)
    case .workspace: tabs.selection = .repositories
    case .checkout(let path):
      if let (repository, checkout) = model.repositories.checkout(at: path) {
        tabs.open(repository, showing: checkout.map { .checkout($0.id) })
      } else if let lastScan, model.scanRevision >= lastScan {
        unknown = UnknownFolder(url: URL(fileURLWithPath: path), isInWorkspace: true)
      } else {
        // It can be newer than the last scan, and than one that is under way.
        lastScan = lastScan ?? model.scanRevision + (model.isDiscovering ? 2 : 1)
        model.reloadScan()
        return
      }
    }
    lastScan = nil
    tabs.folder = nil
  }

  private func add(_ repository: URL) {
    let change = model.addRepositories([repository])
    Task {
      await change.value
      if model.refusedChange == nil { tabs.folder = repository }
    }
  }
}

extension [RepositoryEntry] {
  /// The repository with a checkout at a path without links. The checkout is nil while the repository can’t be read.
  func checkout(at path: String) -> (repository: RepositoryEntry, checkout: CheckoutEntry?)? {
    for repository in self {
      // The path of a repository is as the configuration has it, while those of its worktrees come from the scan, without links.
      let isListed = canonicalWorkspacePath(repository.path) == path
      let checkout = repository.checkouts.first { $0.id == path || isListed && $0.id == repository.path }
      if isListed || checkout != nil { return (repository, checkout) }
    }
    return nil
  }
}
