import LogbookCore
import SwiftUI

/// Opens the checkout that a folder is in, which is what the `logbook` command asks for.
struct FolderOpening: ViewModifier {
  let model: LogbookModel
  let tabs: OpenedTabs
  @State private var awaitedScan: AwaitedScan?
  @State private var unopened: UnopenedFolder?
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

  /// A folder there is nothing to show for.
  private struct UnopenedFolder {
    enum Reason {
      case inNoWorkspace
      /// This is what to add to the workspace.
      case unlisted(repository: URL)
      /// Git has lost track of it, although it still names the repository it belongs to.
      case unknownToGit(repository: String)
    }

    let url: URL
    let reason: Reason

    var title: String {
      switch reason {
      case .inNoWorkspace: "“\(url.lastPathComponent)” Isn’t in a Workspace"
      case .unlisted(let repository): "“\(repository.lastPathComponent)” Isn’t in Logbook"
      case .unknownToGit(let repository): "“\(url.lastPathComponent)” Isn’t Among the Worktrees of “\(repository)”"
      }
    }
    var advice: String {
      switch reason {
      case .inNoWorkspace: "Logbook shows the repositories of its workspaces. Add a workspace that \(url.path.abbreviatedPath) is in first."
      case .unlisted(let repository): "Add \(repository.path.abbreviatedPath) to the repositories of its workspace to open it."
      case .unknownToGit: "If the folder was moved, run git worktree repair in it and open it again."
      }
    }
  }

  func body(content: Content) -> some View {
    content.onOpenURL { if $0.isFileURL { tabs.folder = $0 } }.handlesExternalEvents(preferring: ["*"], allowing: ["*"]).onChange(
      of: Search(folder: tabs.folder, scan: model.scanRevision), initial: true
    ) { look() }.alert(
      unopened?.title ?? "", isPresented: Binding(get: { unopened != nil }, set: { if !$0 { unopened = nil } }), presenting: unopened
    ) { folder in
      switch folder.reason {
      case .inNoWorkspace:
        Button("Open Settings…") { openSettings() }
        Button("Cancel", role: .cancel) {}
      case .unlisted(let repository):
        Button("Add Repository") { add(repository, toOpen: folder.url) }
        Button("Cancel", role: .cancel) {}
      case .unknownToGit: Button("OK") {}
      }
    } message: {
      Text($0.advice)
    }
  }

  private func look() {
    // What is listed is known only after a scan.
    guard let folder = tabs.folder, model.scanRevision > 0 else { return }
    let awaited = awaitedScan?.folder == folder ? awaitedScan?.revision : nil
    switch FolderLocation(folder, workspaces: model.workspaces) {
    case .outside: unopened = UnopenedFolder(url: folder, reason: .inNoWorkspace)
    case .workspace: tabs.selection = .repositories
    case .checkout(let path, let main):
      if let (repository, checkout) = model.repositories.checkout(at: path) {
        tabs.open(repository, showing: checkout.map { .checkout($0.id) })
      } else if let awaited, model.scanRevision >= awaited {
        if let (repository, _) = main.flatMap(model.repositories.checkout) {
          tabs.open(repository)
          // A repository that couldn’t be read says so in its tab.
          if repository.status?.condition == .read {
            unopened = UnopenedFolder(url: folder, reason: .unknownToGit(repository: repository.name))
          }
        } else {
          unopened = UnopenedFolder(url: folder, reason: .unlisted(repository: URL(fileURLWithPath: main ?? path)))
        }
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
