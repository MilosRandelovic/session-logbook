import LogbookCore
import SwiftUI

/// Opens the checkout that a folder is in, which is what the `logbook` command asks for.
struct FolderOpening: ViewModifier {
  let model: LogbookModel
  let tabs: OpenedTabs
  @State private var awaitedScan: AwaitedScan?
  @State private var unknown: UnknownFolder?
  @Environment(\.openSettings) private var openSettings

  private struct Search: Equatable {
    let folder: URL?
    let scan: Int
  }

  /// The scan that knows everything there was when a folder was opened.
  private struct AwaitedScan {
    let folder: URL
    let revision: Int
  }

  private struct UnknownFolder {
    let url: URL
    /// What to add to a workspace for it. Nil for a folder in none.
    let repository: URL?

    var name: String { (repository ?? url).lastPathComponent }
  }

  func body(content: Content) -> some View {
    content.onOpenURL { if $0.isFileURL { tabs.folder = $0 } }.handlesExternalEvents(preferring: ["*"], allowing: ["*"]).onChange(
      of: Search(folder: tabs.folder, scan: model.scanRevision), initial: true
    ) { look() }.alert(
      unknown.map { "“\($0.name)” Isn’t in \($0.repository == nil ? "a Workspace" : "Logbook")" } ?? "",
      isPresented: Binding(get: { unknown != nil }, set: { if !$0 { unknown = nil } }), presenting: unknown
    ) { folder in
      if let repository = folder.repository {
        Button("Add Repository") { add(repository, toOpen: folder.url) }
      } else {
        Button("Open Settings…") { openSettings() }
      }
      Button("Cancel", role: .cancel) {}
    } message: { folder in
      Text(
        folder.repository.map { "Add \($0.path.abbreviatedPath) to the repositories of its workspace to open it." }
          ?? "Logbook shows the repositories of its workspaces. Add a workspace that \(folder.url.path.abbreviatedPath) is in first.")
    }
  }

  private func look() {
    // What is listed is known only after a scan.
    guard let folder = tabs.folder, model.scanRevision > 0 else { return }
    let awaited = awaitedScan?.folder == folder ? awaitedScan?.revision : nil
    switch FolderLocation(folder, workspaces: model.workspaces) {
    case .outside: unknown = UnknownFolder(url: folder, repository: nil)
    case .workspace: tabs.selection = .repositories
    case .checkout(let path, let main):
      if let (repository, checkout) = model.repositories.checkout(at: path) {
        tabs.open(repository, showing: checkout.map { .checkout($0.id) })
      } else if let awaited, model.scanRevision >= awaited {
        unknown = UnknownFolder(url: folder, repository: URL(fileURLWithPath: main ?? path))
      } else {
        // It can be newer than the last scan, and than one that is under way. What it waits for is decided once, because the next scan can
        // have started by the time one ends.
        awaitedScan = AwaitedScan(folder: folder, revision: awaited ?? model.scanRevision + (model.isDiscovering ? 2 : 1))
        model.reloadScan()
        return
      }
    }
    awaitedScan = nil
    tabs.folder = nil
  }

  private func add(_ repository: URL, toOpen folder: URL) {
    let change = model.addRepositories([repository])
    Task {
      await change.value
      if model.refusedChange == nil { tabs.folder = folder }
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
