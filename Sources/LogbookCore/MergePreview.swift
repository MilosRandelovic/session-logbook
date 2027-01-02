import Foundation

/// What merging another branch into a commit would do.
public struct MergePreview: Equatable, Sendable {
  public struct Conflict: Equatable, Sendable {
    public let path: String
    /// Nil when only one of the two files can be used as a whole.
    public let partCount: Int?

    public init(path: String, partCount: Int?) {
      self.path = path
      self.partCount = partCount
    }
  }

  /// The commits that would be new.
  public let commitCount: Int
  /// The files that the other branch changed since both were the same.
  public let fileCount: Int
  /// Nil when nobody knows, because Git would start a program of the repository’s own to find out.
  public let conflicts: [Conflict]?

  public init(commitCount: Int, fileCount: Int, conflicts: [Conflict]? = []) {
    self.commitCount = commitCount
    self.fileCount = fileCount
    self.conflicts = conflicts
  }
}

extension RepositoryReader {
  /// Git tries the merge without a checkout. What it has to store for that goes to a temporary folder and not into the repository.
  public func preview(merging tip: String, into head: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> MergePreview {
    try validate(tip)
    try validate(head)
    return try read(path, in: workspaces) { try preview(merging: tip, into: head, at: $0) }
  }

  func preview(merging tip: String, into head: String, at directory: OwnedDirectory) throws -> MergePreview {
    let commits = try count([tip, "^" + head], at: directory)
    let changed = try changedPaths(["\(head)...\(tip)"], at: directory)
    guard commits > 0, try count([head, "^" + tip], at: directory) > 0 else {
      return MergePreview(commitCount: commits, fileCount: changed.count)
    }
    // A repository can name a program that merges some of its files. Looking at a branch doesn’t start it.
    guard try git(["config", "--get-regexp", #"^merge\..*\.driver$"#], at: directory, acceptedStatus: 1).isEmpty else {
      return MergePreview(commitCount: commits, fileCount: changed.count, conflicts: nil)
    }
    let merge = { try git($0, at: directory, acceptedStatus: 1, storage: $1) }
    let conflicts = try trying(toMerge: tip, into: head, at: directory, by: merge) { tree, conflicts, storage in
      conflicts.map { path in
        let text = try? ConflictedText(
          git(["cat-file", "blob", "\(tree):\(path)"], at: directory, storage: storage), markLength: markLength(in: path, at: directory))
        return MergePreview.Conflict(path: path, partCount: text.flatMap { $0.parts.isEmpty ? nil : $0.parts.count })
      }
    }
    return MergePreview(commitCount: commits, fileCount: max(changed.count, conflicts.count), conflicts: conflicts)
  }

  /// `merge` runs Git. `body` gets what the merge comes to and the files that conflict.
  fileprivate func trying<Value>(
    toMerge tip: String, into head: String, since base: String? = nil, at directory: OwnedDirectory,
    by merge: (_ arguments: [String], _ storage: ObjectStorage) throws -> Data,
    _ body: (_ tree: String, _ conflicts: [String], _ storage: ObjectStorage) throws -> Value
  ) throws -> Value {
    let objects = try git(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: directory)
    guard let existing = GitOutput.line(from: objects) else { throw RepositoryContentsParser.unreadable("folder") }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("logbook-merge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let storage = ObjectStorage(folder: folder, existing: existing)
    let options = ["--write-tree", "-z", "--name-only", "--no-messages"] + (base.map { ["--merge-base=" + $0] } ?? [])
    let records = RepositoryContentsParser.paths(try merge(["merge-tree"] + options + [head, tip], storage))
    guard let tree = records.first, RepositoryContentsParser.isHash(tree) else { throw RepositoryContentsParser.unreadable("merge") }
    return try body(tree, Array(records.dropFirst()), storage)
  }
}

/// Git before 2.40 can’t try a merge since a given commit.
struct CannotTryMerge: Error {}

extension RepositoryWriter {
  /// The files that are not what `head` has once `tip` is merged into it, which is what cancelling the merge takes back. One that conflicts can
  /// look as it does in `head`, so these are added by their names.
  /// `base` is what both are compared with, when it isn’t their last common commit.
  func paths(ofMerging tip: String, into head: String, since base: String? = nil, at directory: OwnedDirectory) throws -> Set<Data> {
    try trying(toMerge: tip, into: head, since: base, at: directory) { tree, conflicts, storage in
      try reader.changedPaths([head, tree], at: directory, storage: storage).union(conflicts.map { Data($0.utf8) })
    }
  }

  /// The files that Git writes when it merges `tip` into `head`. One that is new in a folder which the other side renamed goes to the folder’s
  /// new name, which no comparison of two commits shows. `base` is what both are compared with, when it isn’t their last common commit.
  func pathsWritten(merging tip: String, into head: String, since base: String? = nil, at directory: OwnedDirectory) throws -> IncomingFiles
  {
    try trying(toMerge: tip, into: head, since: base, at: directory) { tree, _, storage in
      try IncomingFiles { try reader.changedPaths(["--diff-filter=d", $0, head, tree], at: directory, storage: storage) }
    }
  }

  /// The user’s own Git tries it, because their configuration decides what counts as renamed, and with that which files are written.
  private func trying<Value>(
    toMerge tip: String, into head: String, since base: String? = nil, at directory: OwnedDirectory,
    _ body: (_ tree: String, _ conflicts: [String], _ storage: ObjectStorage) throws -> Value
  ) throws -> Value {
    let merge = { (arguments: [String], storage: ObjectStorage) in
      let result = try run(arguments, at: directory, storage: storage)
      // This is how Git ends for an option that it doesn’t know.
      if base != nil, result.status == 129 { throw CannotTryMerge() }
      guard result.status == 0 || result.status == 1 && !result.standardOutput.isEmpty else { throw failure(result, at: directory) }
      return result.standardOutput
    }
    return try reader.trying(toMerge: tip, into: head, since: base, at: directory, by: merge, body)
  }
}
