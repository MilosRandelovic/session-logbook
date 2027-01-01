import Foundation

/// Where a folder is that someone wants to see.
public enum FolderLocation: Equatable, Sendable {
  /// In none of the workspaces, or not there at all.
  case outside
  /// In a workspace, but not in a repository.
  case workspace
  /// In the repository or worktree at this path, which has no links in it.
  case checkout(String)

  /// Looks at the folders between the workspace and this one, and at nothing outside the workspaces.
  public init(_ folder: URL, workspaces: [WorkspaceRoot]) {
    let resolution = workspacePathResolution(folder.path, grants: stableGrants(workspaces))
    guard let root = resolution.authorizedRoot, let folders = try? OwnedDirectory.open(path: root).descendantAncestry(to: resolution.path)
    else {
      self = .outside
      return
    }
    // A workspace can’t list its own folder, even when that is a repository.
    let checkout = folders.dropFirst().last { (try? $0.information(named: ".git")) != nil }
    self = checkout.map { .checkout(canonicalWorkspacePath($0.url.path)) } ?? .workspace
  }
}
