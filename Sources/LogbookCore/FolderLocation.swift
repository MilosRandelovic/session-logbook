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

  /// Looks at the folders between the workspace and this one, and for a worktree at those of its main checkout. It looks at nothing outside the
  /// workspaces.
  public init(_ folder: URL, workspaces: [WorkspaceRoot]) {
    let grants = stableGrants(workspaces)
    guard let folders = Self.folders(to: folder, grants: grants) else {
      self = .outside
      return
    }
    guard let checkout = Self.innermostCheckout(in: folders) else {
      self = .workspace
      return
    }
    let main = Self.mainCheckout(ofWorktree: checkout).flatMap { Self.folders(to: $0, grants: grants) }.flatMap(Self.innermostCheckout)
    self = .checkout(canonicalWorkspacePath(checkout.url.path), main: main.map { canonicalWorkspacePath($0.url.path) })
  }

  /// Those from a workspace to this one. Nil for a folder that is in no workspace.
  private static func folders(to folder: URL, grants: [WorkspacePathGrant]) -> [OwnedDirectory]? {
    let resolution = workspacePathResolution(folder.path, grants: grants)
    return resolution.authorizedRoot.flatMap { try? OwnedDirectory.open(path: $0).descendantAncestry(to: resolution.path) }
  }

  /// A workspace can’t list its own folder, even when that is a repository.
  private static func innermostCheckout(in folders: [OwnedDirectory]) -> OwnedDirectory? {
    folders.dropFirst().last { (try? $0.information(named: ".git")) != nil }
  }

  /// Git gives a linked worktree a file in place of a folder, which names `.git/worktrees/<name>` of the main checkout.
  private static func mainCheckout(ofWorktree worktree: OwnedDirectory) -> URL? {
    let prefix = "gitdir: "
    guard let data = try? worktree.openRegularFile(named: ".git").read(upToCount: 4_096),
      let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first, line.hasPrefix(prefix)
    else { return nil }
    let folder = URL(fileURLWithPath: String(line.dropFirst(prefix.count)), relativeTo: worktree.url).standardizedFileURL
    let (worktrees, git) = (folder.deletingLastPathComponent(), folder.deletingLastPathComponent().deletingLastPathComponent())
    return worktrees.lastPathComponent == "worktrees" && git.lastPathComponent == ".git" ? git.deletingLastPathComponent() : nil
  }
}
