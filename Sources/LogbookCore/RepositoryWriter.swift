import Darwin
import Foundation

/// Changes one checkout when the user asks for it: what is staged, the files themselves and the commits. Like `RepositoryReader`, it opens
/// only a folder that a configured workspace grants.
///
/// Each change comes back with what it takes to undo it. Undoing it refuses when the same thing was changed again since.
public struct RepositoryWriter: Sendable {
  struct Command: Sendable {
    let directory: OwnedDirectory
    let arguments: [String]
    let input: Data?
    let timeout: TimeInterval
    var storage: ObjectStorage?
  }

  var capture: @Sendable (_ command: Command) throws -> SubprocessOutput
  public internal(set) var reader: RepositoryReader
  let now: @Sendable () -> Date
  /// A hook can run the tests, a server can take its time, and files can come from Git LFS. Git that is stopped leaves things half done.
  private static let longestTime: TimeInterval = 1_800

  public init(runtime: LogbookRuntime) {
    reader = RepositoryReader(runtime: runtime)
    now = runtime.now
    capture = { command in
      // What the user set up for Git counts here: who they are, how they sign, their filters, and the hooks of the repository.
      var environment = GitDiscoveryEnvironment.withUserConfiguration(inherited: runtime.environment)
      environment["GIT_CEILING_DIRECTORIES"] = command.directory.url.deletingLastPathComponent().path
      // An app that isn’t started from a terminal doesn’t know where the programs that hooks start are usually installed.
      environment["PATH"] = [environment["PATH"] ?? "/usr/bin:/bin", "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
      if let storage = command.storage { environment.merge(storage.environment) { $1 } }
      return try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: Self.fixedArguments + command.arguments, timeout: command.timeout,
        maximumOutputBytes: 64 * 1_024 * 1_024, workingDirectoryDescriptor: command.directory.descriptor, standardInput: command.input,
        environment: environment, isGroup: true, afterLaunch: nil)
    }
  }

  private static let fixedArguments =
    ["--literal-pathspecs", "-C", "."]
    + [
      // Housekeeping in the background would keep the output open after Git is done.
      "gc.autoDetach=false", "maintenance.autoDetach=false",
      // The user can have Git put changes aside before it merges or rebases. It then forgets what was staged, and ends well even when it can’t
      // bring them back. Like this it refuses instead.
      "merge.autoStash=false", "rebase.autoStash=false",
    ].flatMap { ["-c", $0] }
  static let newFiles = ["ls-files", "-z", "--others", "--exclude-standard"]
  private static let pathsFromInput = ["--pathspec-from-file=-", "--pathspec-file-nul"]

  // MARK: What the next commit will have

  /// Has the next commit include these files as they are now.
  public func stage(_ files: [ChangedFile], at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try changeIndex(of: files, at: path, in: workspaces) { directory in
      try git(["add", "--all"], for: try single(files, at: directory), at: directory)
    }
  }

  /// Leaves the changes of these files out of the next commit. The files stay as they are.
  public func unstage(_ files: [ChangedFile], at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try changeIndex(of: files, at: path, in: workspaces) { directory in try git(["reset", "--quiet"], for: files, at: directory) }
  }

  /// Stages some lines of a file, or unstages them when they are from what is staged.
  ///
  /// `lines` counts from the first line of the hunk, which has to be what Git still finds in the file.
  public func moveLines(
    _ lines: Set<Int>, of hunk: FileDifference.Hunk, in file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]
  ) throws -> UndoableChange {
    guard let part = try part(lines, of: hunk, in: file, for: file.isStaged ? .new : .old, at: path, in: workspaces) else {
      return file.isStaged ? try unstage([file], at: path, in: workspaces) : try stage([file], at: path, in: workspaces)
    }
    return try changeIndex(of: [file], at: path, in: workspaces) { directory in
      let direction = file.isStaged ? ["--reverse"] : []
      try git(["apply", "--cached", "--whitespace=nowarn"] + direction + ["-"], input: part, at: directory)
    }
  }

  private func git(_ arguments: [String], for files: [ChangedFile], at directory: OwnedDirectory) throws {
    // Git takes an empty list for everything there is.
    guard !files.isEmpty else { throw LogbookError.invalid("There is nothing to change.") }
    try git(arguments + Self.pathsFromInput, input: Self.list(files.flatMap(\.paths)), at: directory)
  }

  /// What somebody else staged of other files in the same moment isn’t a part of the step.
  private func changeIndex(
    of files: [ChangedFile], at path: String, in workspaces: [WorkspaceRoot], _ change: (_ directory: OwnedDirectory) throws -> Void
  ) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      let before = try index(at: directory)
      try change(directory)
      return UndoableChange(.index(before.changes(to: try index(at: directory), in: files.flatMap(\.paths))))
    }
  }

  func index(at directory: OwnedDirectory) throws -> IndexEntries {
    try IndexEntries(git(["ls-files", "--stage", "-z"], at: directory), onlyNamed: reader.changedPaths(["--diff-filter=A"], at: directory))
  }

  /// The files that aren’t as they are staged. Only the user’s own Git can tell: the reader doesn’t know their filters, such as the one of Git
  /// LFS, and takes what goes through one for changed.
  func changedFiles(at directory: OwnedDirectory) throws -> Set<Data> {
    try refresh(directory)
    return RepositoryContentsParser.exactPaths(
      try git(["diff", "-z", "--name-only", "--no-renames", "--no-ext-diff", "--"], at: directory))
  }

  /// Without this, a file that was only touched would count as changed. Git reports those that did change with a status of their own.
  func refresh(_ directory: OwnedDirectory) throws { try git(["update-index", "--refresh"], at: directory, acceptedStatus: 1) }

  /// The files in new folders in place of these, without what Git ignores there, such as a worktree or a `.env`.
  private func single(_ files: [ChangedFile], at directory: OwnedDirectory) throws -> [ChangedFile] {
    try files.flatMap { file in
      guard file.isFolder else { return [file] }
      let paths = RepositoryContentsParser.paths(try git(Self.newFiles + ["--", file.path], at: directory))
      guard !paths.isEmpty else { throw LogbookError.invalid("\(file.path) has nothing new in it any more.") }
      return try paths.map { path in
        // Git would stage it as nothing but a link to its last commit, and discarding it would take its history along.
        guard path.utf8.last != UInt8(ascii: "/") else {
          throw LogbookError.invalid("\(path.dropLast()) is a repository of its own. Have Git ignore it, or work in it there.")
        }
        return ChangedFile(path: path, kind: .untracked)
      }
    }
  }

  // MARK: The files themselves

  /// Puts these files back to what is staged, or else committed, and removes those that are new. What Git ignores in a new folder stays.
  ///
  /// What they were moves into the folder that Git keeps for the checkout, so that it can come back.
  public func discard(_ files: [ChangedFile], at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      // After `git add --intent-to-add` Git lists a renaming that isn’t staged. It is a file that is gone and one that is new.
      let files = try single(files, at: directory).flatMap { file in
        file.kind == .renamed ? file.paths.map { ChangedFile(path: $0, kind: $0 == file.path ? .added : .deleted) } : [file]
      }
      let index = try index(at: directory)
      let held = try files.map { file in
        let isNew = file.kind == .untracked || file.kind == .added
        return HeldFile(
          path: file.path, wasThere: try isThere(file, in: directory), staged: isNew ? [] : index[file.path], wasNamed: file.kind == .added)
      }
      let store = DiscardedFiles(checkout: directory, gitDirectory: try reader.gitDirectory(of: directory), startingAt: now())
      var taken: [HeldFile] = []
      do {
        for file in held where file.wasThere {
          try store.take(file.path)
          taken.append(file)
        }
        let forgotten = files.filter { $0.kind == .added }.map(\.path)
        if !forgotten.isEmpty { try git(["update-index", "--force-remove", "-z", "--stdin"], input: Self.list(forgotten), at: directory) }
        let replaced = held.filter(\.isReplaced).map(\.path)
        if !replaced.isEmpty {
          try git(["checkout-index", "--force", "--index", "-z", "--stdin"], input: Self.list(replaced), at: directory)
        }
      } catch { throw store.putBack(taken.reversed().map { ($0.path, $0.isReplaced) }, after: error) }
      for file in held where !file.isReplaced { directory.removeEmptyDirectories(above: file.path) }
      return UndoableChange(.files(held, folder: store.name))
    }
  }

  /// Git would clear away whatever is in the place of a file that it puts back, whether it knows it or not.
  private func isThere(_ file: ChangedFile, in directory: OwnedDirectory) throws -> Bool {
    guard file.kind != .conflicted else { throw LogbookError.invalid("\(file.path) is in a conflict, which has to be solved first.") }
    let inTheWay = LogbookError.invalid("Something else is where \(file.path) was. Move it away first.")
    let information: stat?
    do { information = try directory.information(at: file.path) } catch let error as POSIXError where error.code == .ENOTDIR {
      throw inTheWay
    }
    guard let information else { return false }
    guard file.kind != .deleted else { throw inTheWay }
    guard information.st_mode & S_IFMT != S_IFDIR else {
      guard file.kind != .untracked else { throw LogbookError.invalid("\(file.path) is a folder by now. Look at it again first.") }
      throw LogbookError.invalid("\(file.path) is a repository of its own. Discard its changes there.")
    }
    return true
  }

  /// Takes some lines of a file back to what is staged, or else committed.
  public func discardLines(
    _ lines: Set<Int>, of hunk: FileDifference.Hunk, in file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]
  ) throws -> UndoableChange {
    guard let part = try part(lines, of: hunk, in: file, for: .new, at: path, in: workspaces) else {
      return try discard([file], at: path, in: workspaces)
    }
    return try write(path, in: workspaces) { directory in
      try git(["apply", "--whitespace=nowarn", "--reverse", "-"], input: part, at: directory)
      return UndoableChange(.lines(part, in: file.path, leaving: try contents(of: file.path, at: directory)))
    }
  }

  /// A patch with only these lines. Nil when they are all that changed in the file, because its name and mode then belong to them, which a
  /// part can’t have. It changes nothing, but asks Git with the configuration that the patch will be applied with.
  private func part(
    _ lines: Set<Int>, of hunk: FileDifference.Hunk, in file: ChangedFile, for target: GitPatch.Target, at path: String,
    in workspaces: [WorkspaceRoot]
  ) throws -> Data? {
    try write(path, in: workspaces) { directory in
      let patch = try reader.patch(of: file, at: directory)
      guard let current = patch.hunks.first(where: { $0.shown == hunk }) else {
        throw LogbookError.invalid("\(file.path) has changed in the meantime. Look at it again first.")
      }
      let changed = Set(current.lines.indices.filter { current.lines[$0].kind != .context })
      guard !changed.isDisjoint(with: lines) else { throw LogbookError.invalid("None of these lines has changed.") }
      if patch.hunks.count == 1, lines.isSuperset(of: changed) { return nil }
      guard file.kind != .typeChanged, file.kind != .conflicted else {
        throw LogbookError.invalid("\(file.path) can only be changed as a whole.")
      }
      try refuseUnknownFilter(of: file.path, at: directory)
      let isNew = target == .old && (file.kind == .untracked || file.kind == .added)
      let isExecutable = try directory.information(at: file.path).map { $0.st_mode & S_IXUSR != 0 } ?? false
      return try GitPatch.part(
        of: current, picking: lines, path: file.path, target: target, creatingWithMode: isNew ? (isExecutable ? "100755" : "100644") : nil)
    }
  }

  /// Git’s name for what is in a file, or nil when it is gone.
  private func contents(of path: String, at directory: OwnedDirectory) throws -> String? {
    guard try directory.information(at: path) != nil else { return nil }
    return GitOutput.line(from: try git(["hash-object", "--no-filters", "--", path], at: directory))
  }

  /// The lines come from the reader, which doesn’t know the filters of the user’s own configuration, such as the one of Git LFS, nor whether
  /// Git changes the ends of lines. Git would put them into what it makes of the file.
  private func refuseUnknownFilter(of path: String, at directory: OwnedDirectory) throws {
    let attribute = RepositoryContentsParser.paths(try git(["check-attr", "-z", "filter", "--", path], at: directory)).last ?? ""
    let settings = { (output: Data) in
      Set(RepositoryContentsParser.paths(output).filter { $0.utf8.starts(with: "filter.\(attribute).".utf8) })
    }
    let list = ["config", "--null", "--list"]
    guard try settings(git(list, at: directory)) == settings(reader.git(list, at: directory)) else {
      throw LogbookError.invalid("\(path) goes through the filter “\(attribute)”, so it can only be changed as a whole.")
    }
    let lineEnds = { (output: Data) in
      let settings = RepositoryContentsParser.paths(output).map { $0.lowercased() }
      // The last one counts. These are what Git does anyway.
      let values = ["core.autocrlf\n", "core.eol\n"].map { name in settings.last { $0.hasPrefix(name) }?.dropFirst(name.count) }
      return values.map { value in value.flatMap { ["false", "no", "off", "0", "lf", "native"].contains($0) ? nil : $0 } }
    }
    guard try lineEnds(git(list, at: directory)) == lineEnds(reader.git(list, at: directory)) || !hasWindowsLines(path, at: directory)
    else { throw LogbookError.invalid("Git changes the ends of the lines in \(path), so it can only be changed as a whole.") }
  }

  private func hasWindowsLines(_ path: String, at directory: OwnedDirectory) throws -> Bool {
    try directory.contents(at: path, limit: .max)?.range(of: Data("\r\n".utf8)) != nil
  }

  // MARK: Commits

  /// Commits what is staged, or has it and the message replace the last commit. `branch` and `last` are what the user saw, so that nothing
  /// ends up on another branch, or in a commit that somebody made since.
  ///
  /// There is no way back when the commit ended something else, such as a merge, which undoing it would not bring back, or when somebody else
  /// made a commit in the same moment.
  public func commit(_ message: String, amending last: String? = nil, on branch: String?, at path: String, in workspaces: [WorkspaceRoot])
    throws -> UndoableChange?
  {
    try write(path, in: workspaces) { directory in
      try refuseBranch(otherThan: branch, at: directory)
      let amending = last != nil
      let previous = try head(of: directory)
      if let last {
        guard last == previous else { throw LogbookError.notLastCommit }
        guard try !isOnRemote(last, at: directory) else {
          throw LogbookError.invalid("The last commit is on a remote already, so others can have it. Make a new one instead.")
        }
      }
      let endsSomethingElse = try isEndedByCommit(at: directory)
      let parents = try amending ? parents(of: previous, at: directory) : [previous].compactMap { $0 }
      try git(["commit", "--quiet", "--file=-"] + (amending ? ["--amend"] : []), input: Data(message.utf8), at: directory)
      guard !endsSomethingElse, let created = try head(of: directory), try self.parents(of: created, at: directory) == parents else {
        return nil
      }
      return UndoableChange(.commit(created, previous: previous, branch: branch.map { "refs/heads/" + $0 }))
    }
  }

  /// Whether something is unfinished that the next commit ends.
  func isEndedByCommit(at directory: OwnedDirectory) throws -> Bool {
    try ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"].contains { try resolve($0, at: directory) != nil }
  }

  func head(of directory: OwnedDirectory) throws -> String? { try resolve("HEAD", at: directory) }

  func resolve(_ name: String, at directory: OwnedDirectory) throws -> String? { try reader.resolve(name, at: directory) }

  func parents(of commit: String?, at directory: OwnedDirectory) throws -> [String] {
    guard let commit else { return [] }
    return String(decoding: try git(["rev-parse", commit + "^@"], at: directory), as: UTF8.self).split(separator: "\n").map(String.init)
  }

  /// Nil while no branch is checked out.
  func branch(of directory: OwnedDirectory) throws -> String? {
    GitOutput.line(from: try git(["symbolic-ref", "--quiet", "HEAD"], at: directory, acceptedStatus: 1)).flatMap { $0.isEmpty ? nil : $0 }
  }

  /// The window only finds out about another branch with the next scan. Nil stands for no branch.
  func refuseBranch(otherThan expected: String?, at directory: OwnedDirectory) throws {
    let current = try branch(of: directory)
    guard current.map({ Data($0.utf8) }) != expected.map({ Data(("refs/heads/" + $0).utf8) }) else { return }
    let name = current.map { String($0.dropFirst("refs/heads/".count)) }
    throw LogbookError.invalid("\(name ?? "No branch") is checked out here by now, and not \(expected ?? "a commit without a branch").")
  }

  func isOnRemote(_ commit: String, at directory: OwnedDirectory) throws -> Bool {
    try git(["rev-list", "--max-count=1", "--stdin", commit, "--not", "--remotes"], input: pushedTags(at: directory), at: directory).isEmpty
  }

  // MARK: Undoing

  public func undo(_ change: UndoableChange, at path: String, in workspaces: [WorkspaceRoot]) throws {
    try write(path, in: workspaces) { directory in
      switch change.action {
      case .index(let changes):
        try refuseChanges(since: changes, in: directory)
        try revert(changes, in: directory)
      case .files(let files, let folder): try putBack(files, from: folder, in: directory)
      case .lines(let part, let path, let contents):
        // Git would also take them to another place that looks like this one.
        guard try self.contents(of: path, at: directory) == contents else {
          throw LogbookError.invalid("\(path) has changed since, so this can’t be undone.")
        }
        try git(["apply", "--whitespace=nowarn", "-"], input: part, at: directory)
      case .moved(let change): try moveBack(change, in: directory)
      case .squashed(let tree, let head): try unsquash(tree, onto: head, in: directory)
      case .solved(let change): try unsolve(change, in: directory)
      case .chosen(let file, let folder, let changes): try unchoose(file, from: folder, changes, in: directory)
      case .stashed(let stash): try takeBack(stash, in: directory)
      case .remote(let change): try setBack(change, in: directory)
      case .tag(let change): try undo(change, at: directory)
      case .deletedStash(let stash, let message): try git(["stash", "store", "--message", message, stash], at: directory)
      case .commit(let created, let previous, let branch):
        guard try head(of: directory) == created, try self.branch(of: directory) == branch else {
          throw LogbookError.invalid("Another commit is checked out by now, so this one can’t be undone.")
        }
        guard try !isOnRemote(created, at: directory) else {
          throw LogbookError.invalid("The commit is on a remote already, so others can have it.")
        }
        // Names the commit it expects, so that one made in the same moment stays. What was staged for it is staged again by this alone.
        let arguments = previous.map { ["HEAD", $0, created] } ?? ["-d", "HEAD", created]
        try git(["update-ref", "-m", "reset: undo commit"] + arguments, at: directory)
      }
    }
  }

  func refuseChanges(since changes: [IndexEntries.Change], in directory: OwnedDirectory) throws {
    if let other = try index(at: directory).firstDifference(from: changes) {
      throw LogbookError.invalid("What is staged of \(other) has changed since, so this can’t be undone.")
    }
  }

  func revert(_ changes: [IndexEntries.Change], in directory: OwnedDirectory) throws {
    guard !changes.isEmpty else { return }
    let (entries, onlyNamed) = IndexEntries.reverting(changes)
    try git(["update-index", "-z", "--index-info"], input: entries, at: directory)
    name(onlyNamed, in: directory)
  }

  /// Tells Git about files without staging anything of them. Everything else is undone by then and can’t be undone again, so when another
  /// program has the index right now, the files are only listed as new.
  private func name(_ paths: Set<Data>, in directory: OwnedDirectory) {
    let paths = paths.filter { !isNothing(at: $0, in: directory) }
    guard !paths.isEmpty else { return }
    let list = Data(paths.map { $0 + Data([0]) }.joined())
    _ = try? git(["add", "--intent-to-add", "--force"] + Self.pathsFromInput, input: list, at: directory)
  }

  /// Takes what is staged back as well, before any file moves, because another program can have the index right now.
  func putBack(_ files: [HeldFile], from folder: String, reverting changes: [IndexEntries.Change] = [], in directory: OwnedDirectory) throws
  {
    let (index, changed) = (try index(at: directory), try changedFiles(at: directory))
    for file in files {
      let isAsLeft =
        file.isReplaced
        ? index[file.path] == file.staged && !changed.contains(Data(file.path.utf8)) : isNothing(at: Data(file.path.utf8), in: directory)
      guard isAsLeft else { throw LogbookError.invalid("\(file.path) has changed since, so this can’t be undone.") }
    }
    let store = DiscardedFiles(checkout: directory, gitDirectory: try reader.gitDirectory(of: directory), name: folder)
    try revert(changes, in: directory)
    for file in files {
      if file.wasThere {
        try store.putBack(file.path, replacing: file.isReplaced)
      } else if file.isReplaced {
        try directory.removeFile(at: file.path)
      }
    }
    store.remove()
    name(Set(files.filter(\.wasNamed).map { Data($0.path.utf8) }), in: directory)
  }

  func isNothing(at path: Data, in directory: OwnedDirectory) -> Bool {
    // It throws when something that isn’t a folder is on the way there by now.
    do { return try directory.information(at: String(decoding: path, as: UTF8.self)) == nil } catch { return false }
  }

  // MARK: Git

  /// Unlike `RepositoryReader.read` this doesn’t look at the folder again afterwards. What was done is done, and Git worked in the folder that
  /// was opened, wherever it is by now.
  func write<Value>(_ path: String, in workspaces: [WorkspaceRoot], _ body: (_ directory: OwnedDirectory) throws -> Value) throws -> Value {
    try body(RepositoryReader.open(path, in: workspaces).checkout)
  }

  private static func list(_ paths: [String]) -> Data { Data(paths.flatMap { Array($0.utf8) + [0] }) }

  @discardableResult func git(
    _ arguments: [String], input: Data? = nil, at directory: OwnedDirectory, timeout: TimeInterval = longestTime, acceptedStatus: Int32 = 0
  ) throws -> Data {
    let result = try run(arguments, input: input, at: directory, timeout: timeout)
    guard result.status == 0 || result.status == acceptedStatus else { throw failure(result, at: directory) }
    return result.standardOutput
  }

  func run(
    _ arguments: [String], input: Data? = nil, at directory: OwnedDirectory, timeout: TimeInterval = longestTime,
    storage: ObjectStorage? = nil
  ) throws -> SubprocessOutput {
    try capture(Command(directory: directory, arguments: arguments, input: input, timeout: timeout, storage: storage))
  }

  func failure(_ result: SubprocessOutput, at directory: OwnedDirectory) -> LogbookError {
    // Git says on standard output that there is nothing to commit.
    let reasons = [result.standardError, result.standardOutput].map {
      String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let reason = reasons.first { !$0.isEmpty } ?? "Git couldn’t change \(directory.url.path)."
    guard let lock = reason.firstMatch(of: /'([^'\n]+index\.lock)': File exists/)?.1 else { return .invalid(reason) }
    return .invalid(
      "Another program is changing what is staged here. Try again in a moment. If that doesn’t help, a program that was stopped left "
        + "\(lock) behind, which then has to be deleted.")
  }
}

private extension ChangedFile {
  /// What Git has to be told about: for a file that was renamed, also the name that is gone.
  var paths: [String] { kind == .renamed ? [previousPath, path].compactMap { $0 } : [path] }
}

/// A change the user made through `RepositoryWriter`, and can take back.
public struct UndoableChange: Equatable, Sendable {
  enum Action: Equatable, Sendable {
    case index([IndexEntries.Change])
    case files([HeldFile], folder: String)
    /// A patch that brings the lines back, and Git’s name for what the file had without them.
    case lines(Data, in: String, leaving: String?)
    case commit(String, previous: String?, branch: String?)
    case moved(BranchMove)
    /// What Git names everything that was staged as a whole.
    case squashed(String, onto: String)
    case solved(SolvedConflict)
    case chosen(HeldFile, folder: String, [IndexEntries.Change])
    case stashed(String)
    case deletedStash(String, message: String)
    case remote(RemoteChange)
    case tag(TagChange)
  }

  let action: Action

  init(_ action: Action) { self.action = action }

  public var createdCommit: String? { if case .commit(let created, _, _) = action { created } else { nil } }
  public var createdTag: Tag.Reference? {
    guard case .tag(let change) = action, change.from == nil, let object = change.to else { return nil }
    return Tag.Reference(name: change.name, object: object)
  }

  /// Whether it can still be taken back once the branch ends at another commit, or its commits are on a remote.
  public var isApartFromCommits: Bool {
    switch action {
    case .files, .lines, .deletedStash, .remote, .tag: true
    case .index, .commit, .moved, .squashed, .solved, .chosen, .stashed: false
    }
  }
}
