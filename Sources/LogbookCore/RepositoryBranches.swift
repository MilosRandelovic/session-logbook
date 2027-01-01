import Darwin
import Foundation

extension Branch {
  /// A branch by its whole name, which nothing else can have.
  public struct Reference: Hashable, Sendable {
    public let name: String
    public let isRemote: Bool

    public init(name: String, isRemote: Bool = false) {
      self.name = name
      self.isRemote = isRemote
    }

    var fullName: String { (isRemote ? "refs/remotes/" : "refs/heads/") + name }
  }

  public var reference: Reference { Reference(name: name, isRemote: isRemote) }
}

public enum BranchDestination: Equatable, Sendable {
  case here
  /// A new folder with this name in `folder`, which is inside the main checkout unless it starts with `/` or `~/`.
  case worktree(folder: String, name: String)
  case nowhere

  /// A new worktree where the configuration says. Its name is the last part of the branch’s name, which is what tells worktrees apart, or all
  /// of it when one of the `others` has that already.
  public static func worktree(for branch: String, besides others: [String], settings: LogbookConfiguration.Settings) -> Self {
    let name = { (path: String) in path.split(separator: "/").last.map(String.init) ?? path }
    let isTaken = others.contains { ActivityReconciler.sameIdentity(name($0), as: name(branch)) }
    return .worktree(
      folder: settings.worktrees ?? LogbookConfiguration.defaultWorktrees,
      name: isTaken ? branch.replacingOccurrences(of: "/", with: "-") : name(branch))
  }
}

extension RepositoryWriter {
  /// Makes a branch that starts where another one is. From a remote branch of the same name, it also follows that.
  ///
  /// Returns the folder of the new worktree, if there is one.
  @discardableResult public func createBranch(
    _ name: String, from start: Branch.Reference, checkedOut destination: BranchDestination, at path: String, in workspaces: [WorkspaceRoot]
  ) throws -> String? {
    try write(path, in: workspaces) { directory in
      // Git would take `-f` for an option, and `@{-1}` for the branch before this one.
      guard !name.hasPrefix("-"), try run(["check-ref-format", "refs/heads/" + name], at: directory).status == 0 else {
        throw LogbookError.invalid("“\(name)” can’t be the name of a branch.")
      }
      let follows = start.isRemote && start.name.split(separator: "/", maxSplits: 1).last.map(String.init) == name
      let tracking = follows ? "--track" : "--no-track"
      switch destination {
      case .here: try git(["switch", "--quiet", tracking, "--create", name, start.fullName], at: directory, timeout: 600)
      case .nowhere: try git(["branch", "--quiet", tracking, name, start.fullName], at: directory)
      case .worktree(let folder, let worktree):
        let location = try location(of: worktree, in: folder, of: directory, workspaces)
        try git(["worktree", "add", "--quiet", tracking, "-b", name, location, start.fullName], at: directory, timeout: 600)
        return canonicalWorkspacePath(location)
      }
      return nil
    }
  }

  /// Checks out a branch that is here already. Git keeps uncommitted changes, or refuses when the branch has other contents for the same file.
  ///
  /// Returns the folder of the new worktree, if there is one.
  @discardableResult public func checkOut(_ name: String, _ destination: BranchDestination, at path: String, in workspaces: [WorkspaceRoot])
    throws -> String?
  {
    try write(path, in: workspaces) { directory in
      switch destination {
      case .here: try git(["switch", "--quiet", "--no-guess", name], at: directory, timeout: 600)
      case .nowhere: break
      case .worktree(let folder, let worktree):
        let location = try location(of: worktree, in: folder, of: directory, workspaces)
        try git(["worktree", "add", "--quiet", location, name], at: directory, timeout: 600)
        return canonicalWorkspacePath(location)
      }
      return nil
    }
  }

  private func location(of worktree: String, in folder: String, of directory: OwnedDirectory, _ workspaces: [WorkspaceRoot]) throws
    -> String
  {
    guard !folder.hasPrefix("/"), !folder.hasPrefix("~/") else { return LogbookConfiguration.expandedPath(folder) + "/" + worktree }
    // Git lists the main checkout first, whichever one it is asked in.
    let listed = RepositoryContentsParser.paths(try git(["worktree", "list", "--porcelain", "-z"], at: directory))
    guard let first = listed.first, first.hasPrefix("worktree ") else { throw RepositoryContentsParser.unreadable("list of worktrees") }
    return try write(String(first.dropFirst("worktree ".count)), in: workspaces) { main in
      try haveGitIgnore(folder, in: main)
      return [main.url.path, folder, worktree].joined(separator: "/")
    }
  }

  /// A worktree inside the repository would be an untracked folder of it. That is noted for this clone only, not in a file that is committed.
  private func haveGitIgnore(_ folder: String, in directory: OwnedDirectory) throws {
    guard
      try run(["--no-literal-pathspecs", "check-ignore", "--quiet", "--no-index", "--", folder + "/worktree"], at: directory).status == 1
    else { return }
    guard let common = GitOutput.line(from: try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: directory)) else {
      throw RepositoryContentsParser.unreadable("folder")
    }
    let information = try OwnedDirectory.open(path: common).makeChild(named: "info")
    let file = openat(information.descriptor, "exclude", O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o644)
    guard file >= 0 else { throw OwnedDirectory.posixError(operation: "Open \(common)/info/exclude", errorNumber: errno) }
    // The line before can lack its end. Git reads `*`, `?`, `[` and `\` as more than themselves.
    let pattern = folder.map { "*?[\\".contains($0) ? "\\\($0)" : String($0) }.joined()
    try FileHandle(fileDescriptor: file, closeOnDealloc: true).write(contentsOf: Data("\n/\(pattern)/\n".utf8))
  }
}

// MARK: Stashes

public enum StashOutcome: Equatable, Sendable {
  case applied
  /// The stash stays, whatever was asked.
  case conflicts
}

extension RepositoryWriter {
  /// Puts all changes aside, those of new files as well.
  public func stash(_ message: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      let before = try resolve("refs/stash", at: directory)
      // Git clears away the new files by a pattern of its own.
      let named = message.isEmpty ? [] : ["--message", message]
      try git(["--no-literal-pathspecs", "stash", "push", "--quiet", "--include-untracked"] + named, at: directory, timeout: 600)
      guard let stash = try resolve("refs/stash", at: directory), stash != before else {
        throw LogbookError.invalid("There is nothing to put aside.")
      }
      return UndoableChange(.stashed(stash))
    }
  }

  public func apply(_ stash: Stash, deleting: Bool, at path: String, in workspaces: [WorkspaceRoot]) throws -> StashOutcome {
    try write(path, in: workspaces) { directory in
      // What was staged is staged again where that is possible. Git changes nothing when it isn’t.
      var result = try run(["stash", "apply", "--quiet", "--index", stash.id], at: directory, timeout: 600)
      if result.status != 0, try !hasUnmergedFiles(at: directory) {
        result = try run(["stash", "apply", "--quiet", stash.id], at: directory, timeout: 600)
      }
      guard try !hasUnmergedFiles(at: directory) else { return .conflicts }
      guard result.status == 0 else { throw failure(result, at: directory) }
      if deleting { try drop(stash.id, at: directory) }
      return .applied
    }
  }

  public func delete(_ stash: Stash, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in UndoableChange(.deletedStash(stash.id, message: try drop(stash.id, at: directory))) }
  }

  private func hasUnmergedFiles(at directory: OwnedDirectory) throws -> Bool {
    try !git(["ls-files", "--unmerged", "-z"], at: directory).isEmpty
  }

  /// Returns what Git called it in its list.
  @discardableResult func drop(_ stash: String, at directory: OwnedDirectory) throws -> String {
    let listed = String(decoding: try git(["stash", "list", "-z", "--format=%H %gs"], at: directory), as: UTF8.self).split(separator: "\0")
    guard let index = listed.firstIndex(where: { $0.hasPrefix(stash) }) else { throw LogbookError.invalid("This stash no longer exists.") }
    let output = String(decoding: try git(["stash", "drop", "stash@{\(index)}"], at: directory), as: UTF8.self)
    // All worktrees share the list, and Git only takes a place in it. Another program can have changed that in between.
    guard output.contains(stash) else {
      if let other = output.split(whereSeparator: { "()\n ".contains($0) }).last(where: { RepositoryContentsParser.isHash(String($0)) }) {
        try git(["stash", "store", "--message", "Put back by Logbook", String(other)], at: directory)
      }
      throw LogbookError.invalid("Another program is changing the stashes. Try again in a moment.")
    }
    return String(listed[index].dropFirst(stash.count + 1))
  }
}
