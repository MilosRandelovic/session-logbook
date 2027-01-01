import Darwin
import Foundation

/// Reads the history and changes of one checkout for the window. It never changes a repository, and reads only a folder that a configured
/// workspace grants.
public struct RepositoryReader: Sendable {
  var capture: @Sendable (_ query: GitDiscoveryQuery) throws -> SubprocessOutput

  public init(runtime: LogbookRuntime) {
    capture = { query in
      var environment = GitDiscoveryEnvironment.restricted(inherited: runtime.environment)
      // In a folder whose own .git is broken, Git would otherwise answer for a repository further up.
      environment["GIT_CEILING_DIRECTORIES"] = query.directory.url.deletingLastPathComponent().path
      return try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["--literal-pathspecs", "-C", "."] + query.arguments, timeout: 20,
        maximumOutputBytes: 4 * 1_024 * 1_024, workingDirectoryDescriptor: query.directory.descriptor, environment: environment,
        afterLaunch: nil)
    }
  }

  /// The newest commits that can be reached from `tips`, each a commit or a branch. A tip that no longer exists is left out.
  public func history(of path: String, in workspaces: [WorkspaceRoot], tips: [String], limit: Int) throws -> History {
    guard !tips.isEmpty else { return History(commits: []) }
    return try read(path, in: workspaces) { directory in
      let output = try git(
        [
          "log", "-z", "--date-order", "--decorate=full", "--no-show-signature", "--ignore-missing", "--max-count=\(limit + 1)",
          "--format=" + RepositoryContentsParser.historyFormat, "--end-of-options",
        ] + tips + ["--"], at: directory)
      let commits = try RepositoryContentsParser.history(output)
      return History(commits: Array(commits.prefix(limit)), hasMore: commits.count > limit)
    }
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

  public func difference(of file: ChangedFile, in commit: String, at path: String, workspaces: [WorkspaceRoot]) throws -> FileDifference {
    try validate(commit)
    return try read(path, in: workspaces) { directory in
      try difference(
        ["show", "--format="] + Self.commitOptions + Self.comparisonOptions + Self.patchOptions + ["--end-of-options", commit, "--"]
          + paths(of: file), at: directory)
    }
  }

  /// The files that differ from the last commit, staged or not.
  public func changes(at path: String, in workspaces: [WorkspaceRoot]) throws -> [ChangedFile] {
    try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.changes(git(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], at: directory))
    }
  }

  /// What is different from the last commit in a file `changes` named.
  public func difference(of file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]) throws -> FileDifference {
    try read(path, in: workspaces) { directory in
      if file.isFolder {
        let files = try git(["ls-files", "-z", "--others", "--exclude-standard", "--", file.path], at: directory)
        return .folder(RepositoryContentsParser.paths(files))
      }
      if file.kind == .untracked {
        return try difference(
          ["diff", "--no-index"] + Self.comparisonOptions + Self.patchOptions + ["--", "/dev/null", "./" + file.path], at: directory,
          differenceStatus: 1)
      }
      let hasCommit =
        try capture(GitDiscoveryQuery(directory: directory, arguments: ["rev-parse", "--verify", "--quiet", "HEAD"])).status == 0
      return try difference(
        ["diff"] + Self.comparisonOptions + Self.patchOptions + [hasCommit ? "HEAD" : "--cached", "--"] + paths(of: file), at: directory)
    }
  }

  public func branches(at path: String, in workspaces: [WorkspaceRoot]) throws -> [Branch] {
    try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.branches(
        git(["for-each-ref", "--format=" + RepositoryContentsParser.branchFormat, "refs/heads", "refs/remotes"], at: directory))
    }
  }

  // A repository’s own settings could otherwise change the shape of the output or have Git start another program to produce it.
  private static let commitOptions = ["--no-show-signature", "--diff-merges=first-parent"]
  private static let comparisonOptions = ["--find-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short"]
  // Separate because asking for a number of lines also asks for the whole patch.
  private static let patchOptions = ["--unified=3", "--inter-hunk-context=0"]

  private func paths(of file: ChangedFile) -> [String] { [file.previousPath, file.path].compactMap { $0 } }

  private func validate(_ commit: String) throws {
    guard RepositoryContentsParser.isHash(commit) else { throw LogbookError.invalid("“\(commit)” isn’t a commit.") }
  }

  private func difference(_ arguments: [String], at directory: OwnedDirectory, differenceStatus: Int32 = 0) throws -> FileDifference {
    do {
      return try RepositoryContentsParser.difference(git(arguments, at: directory, acceptedStatus: differenceStatus))
    } catch SubprocessError.outputLimit { return .tooLarge }
  }

  private func read<Value>(_ path: String, in workspaces: [WorkspaceRoot], _ body: (_ directory: OwnedDirectory) throws -> Value) throws
    -> Value
  {
    let grants = workspaces.filter(\.hasStablePath).flatMap { workspace in
      ([workspace.path] + workspace.aliases).map { WorkspacePathGrant(lexicalPath: $0, canonicalRoot: workspace.path) }
    }
    let resolution = workspacePathResolution(path, grants: grants)
    guard let root = resolution.authorizedRoot else {
      throw LogbookError.invalid("\(path) isn’t in a configured workspace, or isn’t there.")
    }
    let ancestry = try OwnedDirectory.open(path: root).descendantAncestry(to: resolution.path)
    guard let directory = ancestry.last, let marker = try directory.information(named: ".git"), marker.st_mode & S_IFMT != S_IFLNK else {
      throw LogbookError.invalid("\(path) isn’t a Git repository.")
    }
    let value = try body(directory)
    guard ancestry.allSatisfy({ $0.matchesCurrentPath }) else { throw LogbookError.invalid("\(path) changed while it was being read.") }
    return value
  }

  private func git(_ arguments: [String], at directory: OwnedDirectory, acceptedStatus: Int32 = 0) throws -> Data {
    let result = try capture(GitDiscoveryQuery(directory: directory, arguments: arguments))
    guard result.status == 0 || result.status == acceptedStatus else {
      let reason = String(decoding: result.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw LogbookError.invalid(reason.isEmpty ? "Git couldn’t read \(directory.url.path)." : reason)
    }
    return result.standardOutput
  }
}
