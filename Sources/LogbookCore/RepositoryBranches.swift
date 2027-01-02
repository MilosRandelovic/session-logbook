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

extension Collection<Branch> {
  /// The branch of a remote that a new one with this name has to go on from. One that starts elsewhere would be another branch with its name,
  /// which can’t be pushed there.
  public func pushed(as name: String, remotes: [String]?) -> Branch? {
    (["origin"] + (remotes ?? [])).lazy.compactMap { self.named($0 + "/" + name, isRemote: true) }.first
  }

  /// Where a new branch starts when nobody says it: at the default branch, or where its remote had it last when this Mac only lacks commits
  /// of that.
  public func start(fromDefault name: String) -> Branch? {
    guard let local = named(name, isRemote: false) else { return named("origin/" + name, isRemote: true) }
    guard let upstream = local.upstream, upstream.behind > 0, upstream.ahead == 0, !upstream.isHere else { return local }
    return named(upstream.name, isRemote: true) ?? local
  }

  private func named(_ name: String, isRemote: Bool) -> Branch? {
    first { $0.isRemote == isRemote && $0.name.utf8.elementsEqual(name.utf8) }
  }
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
      case .here:
        try refuseFilesInTheWay(ofMovingTo: start.fullName, at: directory)
        try checkOut(name, by: ["switch", "--quiet", "--no-overwrite-ignore", tracking, "--create", name, start.fullName], at: directory)
      case .nowhere: try git(["branch", "--quiet", tracking, name, start.fullName], at: directory)
      case .worktree(let folder, let worktree):
        let location = try location(of: worktree, in: folder, of: directory, workspaces)
        let wasThere = try resolve("refs/heads/" + name, at: directory) != nil
        do {
          try addWorktree(
            at: location, by: ["worktree", "add", "--quiet", tracking, "-b", name, location, start.fullName], from: directory)
        } catch {
          // Git takes back the folder, but not the branch, which would then be in the way of another try.
          if !wasThere, let made = try resolve("refs/heads/" + name, at: directory), try made == resolve(start.fullName, at: directory) {
            _ = try? git(["branch", "--quiet", "--delete", "--force", name], at: directory)
          }
          throw error
        }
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
      case .here:
        try refuseFilesInTheWay(ofMovingTo: "refs/heads/" + name, at: directory)
        try checkOut(name, by: ["switch", "--quiet", "--no-overwrite-ignore", "--no-guess", name], at: directory)
      case .nowhere: break
      case .worktree(let folder, let worktree):
        let location = try location(of: worktree, in: folder, of: directory, workspaces)
        try addWorktree(at: location, by: ["worktree", "add", "--quiet", location, name], from: directory)
        return canonicalWorkspacePath(location)
      }
      return nil
    }
  }

  // Git runs a hook when everything is done, such as one that installs what the branch needs, and ends as that does. So these look for
  // themselves whether it was the checkout that failed.
  private func checkOut(_ name: String, by arguments: [String], at directory: OwnedDirectory) throws {
    let wasCheckedOut = try branch(of: directory) == "refs/heads/" + name
    let result = try run(arguments, at: directory)
    guard try result.status == 0 || (!wasCheckedOut && branch(of: directory) == "refs/heads/" + name) else {
      throw failure(result, at: directory)
    }
  }

  private func addWorktree(at location: String, by arguments: [String], from directory: OwnedDirectory) throws {
    let isThere = { FileManager.default.fileExists(atPath: location + "/.git") }
    let wasThere = isThere()
    let result = try run(arguments, at: directory)
    guard result.status == 0 || (!wasThere && isThere()) else { throw failure(result, at: directory) }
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
    let information = try reader.commonDirectory(of: directory).makeChild(named: "info")
    let file = openat(information.descriptor, "exclude", O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o644)
    guard file >= 0 else { throw OwnedDirectory.posixError(operation: "Open \(information.url.path)/exclude", errorNumber: errno) }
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
      // Git would forget what is being merged, and a stash doesn’t remember it.
      guard try !isEndedByCommit(at: directory) else {
        throw LogbookError.invalid("Something is being merged here. Commit it or cancel it first.")
      }
      guard try head(of: directory) != nil else {
        throw LogbookError.invalid("There is no commit here yet, and a stash needs one to start from.")
      }
      try refuseNewInPlaceOfDeleted(at: directory)
      let before = try resolve("refs/stash", at: directory)
      // Git clears away the new files by a pattern of its own.
      let named = message.isEmpty ? [] : ["--message", message]
      try git(["--no-literal-pathspecs", "stash", "push", "--quiet", "--include-untracked"] + named, at: directory)
      guard let stash = try resolve("refs/stash", at: directory), stash != before else {
        throw LogbookError.invalid("There is nothing to put aside.")
      }
      return UndoableChange(.stashed(stash))
    }
  }

  /// A stash keeps what is deleted apart from what is new. Git can’t bring back both where one is in the place of the other.
  private func refuseNewInPlaceOfDeleted(at directory: OwnedDirectory) throws {
    // A file that is staged as new and deleted since is only missing in the second one.
    let deleted = try [["HEAD"], []].reduce(into: Set<Data>()) {
      $0.formUnion(try reader.changedPaths(["--diff-filter=D"] + $1, at: directory))
    }
    guard !deleted.isEmpty else { return }
    let folders = Set(deleted.flatMap(Self.folders))
    let new = RepositoryContentsParser.exactPaths(try git(Self.newFiles, at: directory))
    guard let file = new.filter({ folders.contains($0) || !deleted.isDisjoint(with: [$0] + Self.folders(of: $0)) }).firstPath else {
      return
    }
    throw LogbookError.invalid("\(file) is new where something was deleted, which a stash can’t bring back. Stage it first.")
  }

  /// Every folder on the way to a path.
  private static func folders(of path: Data) -> [Data] { path.indices.filter { path[$0] == UInt8(ascii: "/") }.map { Data(path[..<$0]) } }

  public func apply(_ stash: Stash, deleting: Bool, at path: String, in workspaces: [WorkspaceRoot]) throws -> StashOutcome {
    try write(path, in: workspaces) { directory in
      guard try position(of: stash.id, at: directory) != nil else { throw Self.noStash }
      // Git would only find out about these after it has put back some of the files.
      let contents = try contents(of: stash.id, at: directory)
      if let file = try contents.changed.intersection(changedFiles(at: directory)).firstPath {
        throw LogbookError.invalid("\(file) has changes that aren’t staged. Commit them or put them aside first.")
      }
      if let file = contents.new.filter({ !isNothing(at: $0, in: directory) }).firstPath {
        throw LogbookError.invalid("\(file) is there already. Move it away first.")
      }
      try refuseFilesInTheWay(ofApplying: stash.id, at: directory)
      // What was staged is staged again where that is possible. Git first unstages everything else for that, so only when there is nothing.
      let isNothingStaged = try reader.changedPaths(["--cached"], at: directory).isEmpty
      var result = try run(["stash", "apply", "--quiet"] + (isNothingStaged ? ["--index"] : []) + [stash.id], at: directory)
      if isNothingStaged, result.status != 0, try !reader.hasUnmergedFiles(at: directory) {
        result = try run(["stash", "apply", "--quiet", stash.id], at: directory)
      }
      guard try !reader.hasUnmergedFiles(at: directory) else { return .conflicts }
      guard result.status == 0 else { throw failure(result, at: directory) }
      if deleting { try drop(stash.id, at: directory) }
      return .applied
    }
  }

  public func delete(_ stash: Stash, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in UndoableChange(.deletedStash(stash.id, message: try drop(stash.id, at: directory))) }
  }

  /// Puts everything back as it was, what was staged included, and refuses when that isn’t possible any more.
  func takeBack(_ stash: String, in directory: OwnedDirectory) throws {
    guard try position(of: stash, at: directory) != nil else { throw Self.noStash }
    guard try reader.changedPaths(["--cached"], at: directory).isEmpty else {
      throw LogbookError.invalid("Something else is staged by now, so this can’t be undone. The stash can still be applied.")
    }
    let contents = try contents(of: stash, at: directory)
    let changed = try reader.changedPaths(["\(stash)^1", "HEAD"], at: directory).union(changedFiles(at: directory))
    let isThere = contents.new.filter { !isNothing(at: $0, in: directory) }
    if let file = contents.changed.intersection(changed).union(isThere).firstPath {
      throw LogbookError.invalid("\(file) has changed since, so this can’t be undone.")
    }
    try refuseFilesInTheWay(ofApplying: stash, at: directory)
    try git(["stash", "apply", "--quiet", "--index", stash], at: directory)
    try drop(stash, at: directory)
  }

  private func refuseFilesInTheWay(ofApplying stash: String, at directory: OwnedDirectory) throws {
    try refuseFilesInTheWay(ofChangesIn: [stash + "^1", stash], at: directory)
    let files: IncomingFiles
    do { files = try pathsWritten(merging: stash, into: "HEAD", since: stash + "^1", at: directory) } catch is CannotTryMerge {
      // What could still be in the way needs a folder that was renamed.
      return
    }
    try refuseFilesInTheWay(of: files, at: directory)
  }

  /// The files it has changes of, staged or not, and those that were new to Git.
  private func contents(of stash: String, at directory: OwnedDirectory) throws -> (changed: Set<Data>, new: Set<Data>) {
    let base = stash + "^1"
    let changed = try reader.changedPaths([base, stash], at: directory).union(reader.changedPaths([base, stash + "^2"], at: directory))
    guard let new = try resolve(stash + "^3", at: directory) else { return (changed, []) }
    let files = try files(of: new, at: directory)
    return (changed, files.paths.subtracting(files.submodules))
  }

  private static var noStash: LogbookError { .invalid("This stash no longer exists.") }

  /// Where it is in the list that all worktrees share, and what Git calls it there.
  private func position(of stash: String, at directory: OwnedDirectory) throws -> (index: Int, name: String)? {
    let listed = String(decoding: try git(["stash", "list", "-z", "--format=%H %gs"], at: directory), as: UTF8.self).split(separator: "\0")
    return listed.firstIndex { $0.hasPrefix(stash) }.map { ($0, String(listed[$0].dropFirst(stash.count + 1))) }
  }

  /// Returns what Git called it in its list.
  @discardableResult func drop(_ stash: String, at directory: OwnedDirectory) throws -> String {
    guard let (index, name) = try position(of: stash, at: directory) else { throw Self.noStash }
    let output = String(decoding: try git(["stash", "drop", "stash@{\(index)}"], at: directory), as: UTF8.self)
    // All worktrees share the list, and Git only takes a place in it. Another program can have changed that in between.
    guard output.contains(stash) else {
      if let other = output.split(whereSeparator: { "()\n ".contains($0) }).last(where: { RepositoryContentsParser.isHash(String($0)) }) {
        try git(["stash", "store", "--message", "Put back by Logbook", String(other)], at: directory)
      }
      throw LogbookError.invalid("Another program is changing the stashes. Try again in a moment.")
    }
    return name
  }
}
