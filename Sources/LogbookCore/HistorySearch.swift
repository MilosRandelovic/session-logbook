import Foundation

/// What is looked for in a history, as literal text in upper or lower case.
public struct HistoryQuery: Hashable, Sendable {
  public enum Scope: String, CaseIterable, Sendable { case everything, messages, authors, paths, contents }

  public let text: String
  public let scope: Scope

  public init(_ text: String, in scope: Scope = .everything) {
    self.text = text
    self.scope = scope
  }
}

/// A commit and some of the files it changed.
public struct CommitWithFiles: Identifiable, Equatable, Sendable {
  public let commit: Commit
  public let files: [ChangedFile]
  public var id: String { commit.id }

  public init(commit: Commit, files: [ChangedFile]) {
    self.commit = commit
    self.files = files
  }
}

public struct HistoryMatches: Equatable, Sendable {
  public struct Match: Identifiable, Equatable, Sendable {
    public let commit: Commit
    /// The files it changed whose path has the text.
    public let paths: Set<String>
    /// The files in which the commit added or removed the text.
    public let contents: Set<String>
    public var id: String { commit.id }

    public init(commit: Commit, paths: Set<String> = [], contents: Set<String> = []) {
      self.commit = commit
      self.paths = paths
      self.contents = contents
    }
  }

  /// The newest first.
  public let matches: [Match]
  /// There are older ones than the last one here.
  public let hasMore: Bool
  /// Looking through the contents of every change took too long, so that only the rest was searched.
  public let missesContents: Bool

  public init(matches: [Match], hasMore: Bool = false, missesContents: Bool = false) {
    self.matches = matches
    self.hasMore = hasMore
    self.missesContents = missesContents
  }
}

extension RepositoryReader {
  /// The newest commits that can be reached from `tips` and have something to do with the text. With everything as the scope, that includes
  /// the commit whose hash begins with it.
  public func search(_ query: HistoryQuery, tips: [String], at path: String, in workspaces: [WorkspaceRoot], limit: Int) throws
    -> HistoryMatches
  {
    guard !tips.isEmpty, !query.text.isEmpty else { return HistoryMatches(matches: []) }
    let scopes = query.scope == .everything ? [.messages, .authors, .paths, .contents] : [query.scope]
    return try read(path, in: workspaces) { directory in
      var found: [HistoryQuery.Scope: [CommitWithFiles]] = [:]
      var missesContents = false
      for scope in scopes {
        do {
          found[scope] = try commits(matching: query.text, in: scope, tips: tips, limit: limit + 1, at: directory)
        } catch SubprocessError.timedOut where query.scope == .everything && scope == .contents { missesContents = true }
      }
      var commits = found.values.flatMap { $0 }.map(\.commit)
      if scopes.count > 1 {
        // Each scope has its own list, and only Git knows the order of commits from different ones.
        let named = query.scope == .everything ? try? commit(beginningWith: query.text, at: directory) : nil
        let hashes = Set(commits.map(\.id) + [named].compactMap { $0 })
        commits = hashes.isEmpty ? [] : try self.commits(hashes.sorted(), limit: limit + 1, at: directory, options: ["--no-walk=sorted"])
      }
      let files = { (scope: HistoryQuery.Scope, commit: Commit) in Set(found[scope]?.first { $0.id == commit.id }?.files.map(\.path) ?? [])
      }
      return HistoryMatches(
        matches: commits.prefix(limit).map { .init(commit: $0, paths: files(.paths, $0), contents: files(.contents, $0)) },
        hasMore: commits.count > limit, missesContents: missesContents)
    }
  }

  /// The commits that changed one file, the newest first, each with the file as it was called then.
  public func history(ofFile file: String, from commit: String, at path: String, in workspaces: [WorkspaceRoot], limit: Int) throws
    -> [CommitWithFiles]
  {
    try validate(commit)
    return try read(path, in: workspaces) { directory in
      try RepositoryContentsParser.historyWithFiles(
        git(["log", "--follow", "--raw"] + Self.searchOptions(limit: limit) + ["--end-of-options", commit, "--", file], at: directory))
    }
  }

  private func commits(matching text: String, in scope: HistoryQuery.Scope, tips: [String], limit: Int, at directory: OwnedDirectory) throws
    -> [CommitWithFiles]
  {
    let (options, paths): ([String], [String]) =
      switch scope {
      case .everything: ([], [])
      case .messages: (["--regexp-ignore-case", "--fixed-strings", "--grep=" + text], [])
      case .authors: (["--regexp-ignore-case", "--fixed-strings", "--author=" + text], [])
      case .paths: (["--raw", "--full-history", "--no-follow"], [Self.pathspec(containing: text)])
      case .contents: (["--raw", "--regexp-ignore-case", "-S" + text], [])
      }
    return try RepositoryContentsParser.historyWithFiles(
      git(
        ["--no-literal-pathspecs", "log"] + options + Self.searchOptions(limit: limit) + ["--end-of-options"] + tips + ["--"] + paths,
        at: directory))
  }

  private static func searchOptions(limit: Int) -> [String] {
    [
      "-z", "--date-order", "--decorate=full", "--no-show-signature", "--ignore-missing", "--no-ext-diff", "--no-textconv",
      "--max-count=\(limit)", "--format=" + RepositoryContentsParser.historyFormat,
    ]
  }

  private static func pathspec(containing text: String) -> String {
    ":(icase)*" + text.map { #"\*?["#.contains($0) ? "\\\($0)" : String($0) }.joined() + "*"
  }

  private func commit(beginningWith text: String, at directory: OwnedDirectory) throws -> String? {
    guard (4...64).contains(text.utf8.count), text.utf8.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return nil }
    let output = try git(["rev-parse", "--verify", "--quiet", "--end-of-options", text + "^{commit}"], at: directory)
    return GitOutput.line(from: output).flatMap { $0.hasPrefix(text.lowercased()) ? $0 : nil }
  }
}
