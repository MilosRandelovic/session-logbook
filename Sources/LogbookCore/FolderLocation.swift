import Darwin
import Foundation

/// Where a folder is that someone wants to see or that a claim names.
public enum FolderLocation: Equatable, Sendable {
  /// In none of the workspaces, not there at all, or not an absolute path, as in some older claims.
  case outside
  /// In a workspace, but not in a repository. That includes a worktree whose main checkout was in a workspace and is gone,
  /// because Git can’t read it.
  case workspace
  /// In the repository or worktree at this path, which has no links in it. `main` is the checkout a linked worktree belongs to, as far as
  /// that is in a workspace.
  case checkout(String, main: String? = nil)

  /// Looks at the folders between the workspace and this one, and for a worktree at those of its main checkout. It looks at nothing outside the
  /// workspaces.
  public init(_ path: String, workspaces: [WorkspaceRoot]) {
    let grants = stableGrants(workspaces)
    guard let folders = Self.folders(to: workspacePathResolution(path, grants: grants)) else {
      self = .outside
      return
    }
    // A workspace can’t list its own folder, even when that is a repository.
    guard let checkout = folders.dropFirst().last(where: { Self.kindOfGit(in: $0) != nil }) else {
      self = .workspace
      return
    }
    let checkoutPath = canonicalWorkspacePath(checkout.url.path)
    guard let main = Self.mainCheckout(ofWorktree: checkout),
      workspaces.contains(where: { pathIsAssociatedWithWorkspace(main, workspace: $0) })
    else {
      self = .checkout(checkoutPath)
      return
    }
    guard let mainFolders = Self.folders(to: workspacePathResolution(main, grants: grants)), let last = mainFolders.last,
      Self.kindOfGit(in: last) == S_IFDIR
    else {
      self = .workspace
      return
    }
    self = .checkout(checkoutPath, main: mainFolders.count > 1 ? canonicalWorkspacePath(last.url.path) : nil)
  }

  /// Those from a workspace to this one. Nil for a folder that is in no workspace, is gone or can’t be opened.
  private static func folders(to folder: WorkspacePathResolution) -> [OwnedDirectory]? {
    folder.authorizedRoot.flatMap { try? OwnedDirectory.open(path: $0).descendantAncestry(to: folder.path) }
  }

  /// A folder in a main checkout that holds its own Git folder, and a file in a worktree, a submodule or a checkout whose Git folder is
  /// elsewhere. Nil where there is no checkout.
  private static func kindOfGit(in folder: OwnedDirectory) -> mode_t? {
    (try? folder.information(named: ".git")).map { $0.st_mode & S_IFMT }
  }

  /// Git gives a linked worktree a file in place of a folder, which names `.git/worktrees/<name>` of the main checkout.
  private static func mainCheckout(ofWorktree worktree: OwnedDirectory) -> String? {
    let prefix = "gitdir: "
    guard let data = try? worktree.openRegularFile(named: ".git").read(upToCount: 4_096),
      let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first, line.hasPrefix(prefix)
    else { return nil }
    let folder = URL(fileURLWithPath: String(line.dropFirst(prefix.count)), relativeTo: worktree.url).standardizedFileURL
    let (worktrees, git) = (folder.deletingLastPathComponent(), folder.deletingLastPathComponent().deletingLastPathComponent())
    return worktrees.lastPathComponent == "worktrees" && git.lastPathComponent == ".git" ? git.deletingLastPathComponent().path : nil
  }
}
