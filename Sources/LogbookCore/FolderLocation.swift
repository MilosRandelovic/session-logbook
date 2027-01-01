import Foundation

/// Where a folder is that someone wants to see.
public enum FolderLocation: Equatable, Sendable {
  /// In none of the workspaces, or not there at all.
  case outside
  /// In a workspace, but not in a repository.
  case workspace
  /// In the repository or worktree at this path, which has no links in it. `main` is the checkout a linked worktree belongs to, as far as
  /// that is in a workspace.
  case checkout(String, main: String? = nil)

  /// Looks at the folders between the workspace and this one, and at nothing outside the workspaces.
  public init(_ folder: URL, workspaces: [WorkspaceRoot]) {
    let resolution = workspacePathResolution(folder.path, grants: stableGrants(workspaces))
    guard let root = resolution.authorizedRoot, let folders = try? OwnedDirectory.open(path: root).descendantAncestry(to: resolution.path)
    else {
      self = .outside
      return
    }
    // A workspace can’t list its own folder, even when that is a repository.
    guard let checkout = folders.dropFirst().last(where: { (try? $0.information(named: ".git")) != nil }) else {
      self = .workspace
      return
    }
    self = .checkout(canonicalWorkspacePath(checkout.url.path), main: Self.mainCheckout(ofWorktree: checkout, workspaces: workspaces))
  }

  /// Git gives a linked worktree a file in place of a folder, which names `.git/worktrees/<name>` of the main checkout.
  private static func mainCheckout(ofWorktree worktree: OwnedDirectory, workspaces: [WorkspaceRoot]) -> String? {
    let prefix = "gitdir: "
    guard let data = try? worktree.openRegularFile(named: ".git").read(upToCount: 4_096),
      let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first, line.hasPrefix(prefix)
    else { return nil }
    let folder = URL(fileURLWithPath: String(line.dropFirst(prefix.count)), relativeTo: worktree.url).standardizedFileURL
    let (worktrees, git) = (folder.deletingLastPathComponent(), folder.deletingLastPathComponent().deletingLastPathComponent())
    guard worktrees.lastPathComponent == "worktrees", git.lastPathComponent == ".git",
      case .checkout(let main, _) = FolderLocation(git.deletingLastPathComponent(), workspaces: workspaces)
    else { return nil }
    return main
  }
}
