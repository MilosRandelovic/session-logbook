import Darwin
import Foundation

extension Set<Data> {
  /// The first of these paths in the order that Git has them.
  var firstPath: String? { self.min { $0.lexicographicallyPrecedes($1) }.map { String(decoding: $0, as: UTF8.self) } }
}

/// Reads the history and changes of one checkout for the window. It never changes a repository, and reads only a folder that a configured
/// workspace grants.
public struct RepositoryReader: Sendable {
  var capture: @Sendable (_ query: GitDiscoveryQuery) throws -> SubprocessOutput

  public init(runtime: LogbookRuntime) {
    capture = { query in
      var environment = GitDiscoveryEnvironment.restricted(inherited: runtime.environment)
      // In a folder whose own .git is broken, Git would otherwise answer for a repository further up.
      environment["GIT_CEILING_DIRECTORIES"] = query.directory.url.deletingLastPathComponent().path
      // In a partial clone, Git would otherwise fetch what is missing and store it in the repository.
      environment["GIT_NO_LAZY_FETCH"] = "1"
      if let storage = query.storage {
        environment["GIT_OBJECT_DIRECTORY"] = storage.folder.path
        environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = storage.existing
      }
      let ignored = GitDiscoveryEnvironment.ignoreSetting(for: query, runtime: runtime)
      return try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: Self.fixedArguments + ignored + query.arguments, timeout: 20,
        maximumOutputBytes: 4 * 1_024 * 1_024, workingDirectoryDescriptor: query.directory.descriptor, environment: environment,
        afterLaunch: nil)
    }
  }

  /// The newest commits that can be reached from `tips`, each a commit or a branch. A tip that no longer exists is left out.
  public func history(of path: String, in workspaces: [WorkspaceRoot], tips: [String], limit: Int) throws -> History {
    guard !tips.isEmpty else { return History(commits: []) }
    return try read(path, in: workspaces) { directory in
      let commits = try self.commits(tips, limit: limit + 1, at: directory)
      return History(commits: Array(commits.prefix(limit)), hasMore: commits.count > limit, tips: tips)
    }
  }

  func commits(_ revisions: [String], limit: Int, at directory: OwnedDirectory, options: [String] = []) throws -> [Commit] {
    let output = try git(["log"] + Self.historyOptions(limit: limit) + options + ["--end-of-options"] + revisions + ["--"], at: directory)
    return try RepositoryContentsParser.history(output)
  }

  /// What `git log` needs to print commits the way the parser reads them.
  static func historyOptions(limit: Int) -> [String] {
    [
      "-z", "--date-order", "--decorate=full", "--no-show-signature", "--ignore-missing", "--max-count=\(limit)",
      "--format=" + RepositoryContentsParser.historyFormat,
    ]
  }

  public func details(of commit: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> CommitDetails {
    try validate(commit)
    return try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.details(
        git(
          ["show", "-z", "--format=" + RepositoryContentsParser.detailsFormat, "--raw", "--numstat"] + Self.commitOptions
            + Self.comparisonOptions + ["--end-of-options", commit, "--"], at: directory))
    }
  }

  /// The commit that is checked out now. Nil before the first one.
  public func head(at path: String, in workspaces: [WorkspaceRoot]) throws -> String? {
    try read(path, in: workspaces) { try resolve("HEAD", at: $0) }
  }

  /// Nil for a name that stands for nothing.
  func resolve(_ name: String, at directory: OwnedDirectory) throws -> String? {
    GitOutput.line(from: try git(["rev-parse", "--verify", "--quiet", name], at: directory, acceptedStatus: 1)).flatMap {
      $0.isEmpty ? nil : $0
    }
  }

  public func lastCommit(at path: String, in workspaces: [WorkspaceRoot]) throws -> CommitDetails? {
    try head(at: path, in: workspaces).map { try details(of: $0, at: path, in: workspaces) }
  }

  public func difference(of file: ChangedFile, fromCommit commit: String, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> FileDifference
  {
    try validate(commit)
    return try read(path, in: workspaces) { directory in
      try difference(
        ["show", "--format="] + Self.commitOptions + Self.comparisonOptions + Self.patchOptions + ["--end-of-options", commit, "--"]
          + paths(of: file), at: directory)
    }
  }

  /// What is staged, and then what isn’t. A file can be in both.
  public func changes(at path: String, in workspaces: [WorkspaceRoot]) throws -> [ChangedFile] {
    try read(path, in: workspaces) { directory in try changes(at: directory) }
  }

  func changes(at directory: OwnedDirectory) throws -> [ChangedFile] {
    try RepositoryContentsParser.changes(git(RepositoryContentsParser.statusArguments, at: directory))
  }

  /// What is different in a file that `changes` named: what is staged of it, or what has been changed since.
  public func difference(of file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]) throws -> FileDifference {
    try read(path, in: workspaces) { directory in
      if file.isFolder {
        let files = try git(["ls-files", "-z", "--others", "--exclude-standard", "--", file.path], at: directory)
        return .folder(RepositoryContentsParser.paths(files))
      }
      do { return try patch(of: file, at: directory).difference } catch SubprocessError.outputLimit { return .tooLarge }
    }
  }

  func patch(of file: ChangedFile, at directory: OwnedDirectory) throws -> GitPatch {
    if file.kind == .untracked {
      // Git shows a tracked link as the path it leads to, but follows an untracked one to a folder, and reads a file there.
      if let target = try directory.linkTarget(relativePath: file.path) { return GitPatch(linkTo: target) }
      return try GitPatch(
        git(
          ["diff", "--no-index"] + Self.comparisonOptions + Self.patchOptions + ["--", "/dev/null", "./" + file.path], at: directory,
          acceptedStatus: 1))
    }
    // In a conflict there is nothing staged to compare with.
    let base = file.isStaged ? ["--cached"] : file.kind == .conflicted ? ["HEAD"] : []
    return try GitPatch(git(["diff"] + Self.comparisonOptions + Self.patchOptions + base + ["--"] + paths(of: file), at: directory))
  }

  /// What `head` changed since it left the default branch, with at most `limit` of the commits a pull request would have.
  public func comparison(of head: String, with defaultBranch: String, at path: String, in workspaces: [WorkspaceRoot], limit: Int) throws
    -> Comparison
  {
    try validate(head)
    return try read(path, in: workspaces) { directory in
      // Either can be ahead of the other. Git then takes the newest commit that `head` has in common with one of them, so that what others
      // did in the meantime doesn’t count as a change.
      let tips = try git(
        ["for-each-ref", "--format=%(objectname)", "refs/heads/" + defaultBranch, "refs/remotes/origin/" + defaultBranch], at: directory)
      let defaults = String(decoding: tips, as: UTF8.self).split(separator: "\n").map(String.init)
      guard !defaults.isEmpty else { throw LogbookError.invalid("This repository has no branch \(defaultBranch).") }
      let common = try git(["merge-base", head] + defaults, at: directory, acceptedStatus: 1)
      guard let base = GitOutput.line(from: common), RepositoryContentsParser.isHash(base) else {
        throw LogbookError.invalid("It has no commit in common with \(defaultBranch).")
      }
      let files = try git(
        ["diff", "-z", "--raw", "--no-abbrev", "--numstat"] + Self.comparisonOptions + [base, head, "--"], at: directory)
      let onlyHere = [head] + defaults.map { "^" + $0 }
      // The local one is listed first. The other is merged when it has something more. That Git can’t try it is no reason to show nothing.
      let newest = try defaults.count == 1 || count([defaults[1], "^" + defaults[0]], at: directory) == 0 ? defaults[0] : defaults[1]
      let merge = try? preview(merging: newest, into: head, at: directory)
      return Comparison(
        base: base, files: try RepositoryContentsParser.files(files), commits: try commits(onlyHere, limit: limit, at: directory),
        ahead: try count(onlyHere, at: directory), behind: try count(defaults + ["^" + head], at: directory),
        conflicts: Set(merge?.conflicts.map(\.path) ?? []), contents: try RepositoryContentsParser.contents(files))
    }
  }

  /// The paths that `git diff` finds changes at, with both names of a file that was renamed. They are bytes, because that is how Git compares.
  func changedPaths(_ arguments: [String], at directory: OwnedDirectory, storage: ObjectStorage? = nil) throws -> Set<Data> {
    let output = try git(
      ["diff", "-z", "--name-only", "--no-renames", "--no-ext-diff"] + arguments + ["--"], at: directory, storage: storage)
    return RepositoryContentsParser.exactPaths(output)
  }

  func count(_ revisions: [String], at directory: OwnedDirectory) throws -> Int {
    let output = try git(["rev-list", "--count", "--end-of-options"] + revisions + ["--"], at: directory)
    guard let count = GitOutput.line(from: output).flatMap({ Int($0) }) else { throw RepositoryContentsParser.unreadable("commits") }
    return count
  }

  public func difference(of file: ChangedFile, from base: String, to head: String, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> FileDifference
  {
    try validate(base)
    try validate(head)
    return try read(path, in: workspaces) { directory in
      try difference(["diff"] + Self.comparisonOptions + Self.patchOptions + [base, head, "--"] + paths(of: file), at: directory)
    }
  }

  /// With a default branch, each local branch also says how it compares with that.
  public func branches(at path: String, in workspaces: [WorkspaceRoot], defaultBranch: String? = nil) throws -> [Branch] {
    try read(path, in: workspaces) { directory in
      let branches = try RepositoryContentsParser.branches(
        git(["for-each-ref", "--format=" + RepositoryContentsParser.branchFormat, "refs/heads", "refs/remotes"], at: directory))
      guard let defaultBranch else { return branches }
      return try compare(branches, with: defaultBranch, at: directory)
    }
  }

  private func compare(_ branches: [Branch], with defaultBranch: String, at directory: OwnedDirectory) throws -> [Branch] {
    // The remote’s copy first, as in the scan: finished work ends up there.
    let bases = [Branch.id("origin/" + defaultBranch, isRemote: true), Branch.id(defaultBranch)].compactMap { id in
      branches.first { $0.id == id }?.head
    }
    guard !bases.isEmpty else { return branches }
    let format = (["%(refname)"] + bases.map { "%(ahead-behind:\($0))" }).joined(separator: "%00")
    let counts = try capture(GitDiscoveryQuery(directory: directory, arguments: ["for-each-ref", "--format=" + format, "refs/heads"]))
    // Git before 2.41 can’t count this way, and the branches are worth showing without it.
    guard counts.status == 0 else { return branches }
    let ahead = try RepositoryContentsParser.commitsAhead(counts.standardOutput, baseCount: bases.count)
    return branches.map { branch in
      guard !branch.isRemote, !ActivityReconciler.sameIdentity(branch.name, as: defaultBranch), let counts = ahead[Data(branch.name.utf8)],
        let commits = counts.first
      else { return branch }
      let hasOwnUpstream = RepositoryStatus.hasOwnUpstream(branch.name, following: branch.upstream?.name)
      let isMerged = CheckoutStatusReader.isMerged(branch.name, isOnDefault: counts.contains(0), hasOwnUpstream: hasOwnUpstream) {
        (try? git($0, at: directory)).map { String(decoding: $0, as: UTF8.self) }
      }
      return Branch(
        name: branch.name, head: branch.head, upstream: branch.upstream, lastCommitSubject: branch.lastCommitSubject,
        lastCommitAt: branch.lastCommitAt, aheadOfDefault: hasOwnUpstream ? nil : commits, isMerged: isMerged)
    }
  }

  /// The newest first.
  public func stashes(at path: String, in workspaces: [WorkspaceRoot]) throws -> [Stash] {
    try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.stashes(
        git(["stash", "list", "-z", "--no-show-signature", "--format=" + RepositoryContentsParser.stashFormat], at: directory))
    }
  }

  /// The files that weren’t tracked yet are in it as `untracked`, after the others.
  public func files(of stash: Stash, at path: String, in workspaces: [WorkspaceRoot]) throws -> [ChangedFile] {
    let tracked = try details(of: stash.id, at: path, in: workspaces).files
    guard let commit = stash.untrackedCommit else { return tracked }
    let untracked = try details(of: commit, at: path, in: workspaces).files.map {
      ChangedFile(path: $0.path, kind: .untracked, lines: $0.lines)
    }
    // A file that was changed after Git was told to forget it is in both.
    let paths = Set(untracked.map(\.path))
    return tracked.filter { !paths.contains($0.path) } + untracked
  }

  public func difference(of file: ChangedFile, fromStash stash: Stash, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> FileDifference
  {
    let commit = file.kind == .untracked ? stash.untrackedCommit ?? stash.id : stash.id
    return try difference(of: file, fromCommit: commit, at: path, in: workspaces)
  }

  /// The newest first.
  public func tags(at path: String, in workspaces: [WorkspaceRoot]) throws -> [Tag] {
    try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.tags(
        git(["for-each-ref", "--sort=-creatordate", "--format=" + RepositoryContentsParser.tagFormat, "refs/tags"], at: directory))
    }
  }

  // A repository’s own settings could otherwise change the shape of the output or have Git start another program to produce it.
  // `diff.autoRefreshIndex=false` keeps `git diff` from writing the index, which an agent may be using.
  private static let fixedArguments =
    ["--literal-pathspecs", "-C", "."]
    + ["i18n.logOutputEncoding=UTF-8", "core.fsmonitor=false", "diff.suppressBlankEmpty=false", "diff.autoRefreshIndex=false"].flatMap {
      ["-c", $0]
    }
  static let commitOptions = ["--no-show-signature", "--root", "--diff-merges=first-parent"]
  private static let comparisonOptions = ["--find-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short"]
  // Separate because asking for a number of lines also asks for the whole patch.
  private static let patchOptions = ["--unified=3", "--inter-hunk-context=0"]

  private func paths(of file: ChangedFile) -> [String] { [file.previousPath, file.path].compactMap { $0 } }

  func validate(_ commit: String) throws {
    guard RepositoryContentsParser.isHash(commit) else { throw LogbookError.invalid("“\(commit)” isn’t a commit.") }
  }

  private func difference(_ arguments: [String], at directory: OwnedDirectory) throws -> FileDifference {
    do { return try GitPatch(git(arguments, at: directory)).difference } catch SubprocessError.outputLimit { return .tooLarge }
  }

  /// A checkout that a configured workspace grants, and the directories that lead to it.
  static func open(_ path: String, in workspaces: [WorkspaceRoot]) throws -> (checkout: OwnedDirectory, ancestry: [OwnedDirectory]) {
    let resolution = workspacePathResolution(path, grants: stableGrants(workspaces))
    guard let root = resolution.authorizedRoot else {
      throw LogbookError.invalid("\(path) isn’t in a configured workspace, or isn’t there.")
    }
    let ancestry = try OwnedDirectory.open(path: root).descendantAncestry(to: resolution.path)
    guard let checkout = ancestry.last, let marker = try checkout.information(named: ".git"), marker.st_mode & S_IFMT != S_IFLNK else {
      throw LogbookError.invalid("\(path) isn’t a Git repository.")
    }
    return (checkout, ancestry)
  }

  func read<Value>(_ path: String, in workspaces: [WorkspaceRoot], _ body: (_ directory: OwnedDirectory) throws -> Value) throws -> Value {
    let (checkout, ancestry) = try Self.open(path, in: workspaces)
    let value = try body(checkout)
    guard ancestry.allSatisfy({ $0.matchesCurrentPath }) else { throw LogbookError.invalid("\(path) changed while it was being read.") }
    return value
  }

  func git(_ arguments: [String], at directory: OwnedDirectory, acceptedStatus: Int32 = 0, storage: ObjectStorage? = nil) throws -> Data {
    let result = try capture(GitDiscoveryQuery(directory: directory, arguments: arguments, storage: storage))
    // Git also ends with the accepted status when it couldn’t read something, and then prints nothing but a message.
    let hasFailed = result.standardOutput.isEmpty && !result.standardError.isEmpty
    guard result.status == 0 || (result.status == acceptedStatus && !hasFailed) else {
      let reason = String(decoding: result.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw LogbookError.invalid(reason.isEmpty ? "Git couldn’t read \(directory.url.path)." : reason)
    }
    return result.standardOutput
  }
}
