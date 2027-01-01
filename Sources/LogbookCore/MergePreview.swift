import Foundation

/// What merging another branch into a commit would do.
public struct MergePreview: Equatable, Sendable {
  public struct Conflict: Equatable, Sendable {
    public let path: String
    /// Nil when only one of the two files can be used as a whole.
    public let placeCount: Int?

    public init(path: String, placeCount: Int?) {
      self.path = path
      self.placeCount = placeCount
    }
  }

  /// The commits that would be new.
  public let commitCount: Int
  /// The files that the other branch changed since both were the same.
  public let fileCount: Int
  public let conflicts: [Conflict]
  /// The branch has no commits of its own, so it can simply move on.
  public let isFastForward: Bool

  public init(commitCount: Int, fileCount: Int, conflicts: [Conflict] = [], isFastForward: Bool = false) {
    self.commitCount = commitCount
    self.fileCount = fileCount
    self.conflicts = conflicts
    self.isFastForward = isFastForward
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
      return MergePreview(commitCount: commits, fileCount: changed.count, isFastForward: true)
    }
    let conflicts = try trying(toMerge: tip, into: head, at: directory) { tree, conflicts, storage in
      conflicts.map { path in
        let text = (try? git(["cat-file", "blob", "\(tree):\(path)"], at: directory, storage: storage)).map(ConflictedText.init)
        return MergePreview.Conflict(path: path, placeCount: text.flatMap { $0.places.isEmpty ? nil : $0.places.count })
      }
    }
    return MergePreview(commitCount: commits, fileCount: max(changed.count, conflicts.count), conflicts: conflicts)
  }

  /// The files that are not what `head` has once `tip` is merged into it, those with conflicts included.
  func paths(ofMerging tip: String, into head: String, at directory: OwnedDirectory) throws -> Set<Data> {
    try trying(toMerge: tip, into: head, at: directory) { tree, conflicts, storage in
      try changedPaths([head, tree], at: directory, storage: storage).union(conflicts.map { Data($0.utf8) })
    }
  }

  /// `body` gets what the merge comes to and the files that conflict.
  private func trying<Value>(
    toMerge tip: String, into head: String, at directory: OwnedDirectory,
    _ body: (_ tree: String, _ conflicts: [String], _ storage: ObjectStorage) throws -> Value
  ) throws -> Value {
    let objects = try git(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: directory)
    guard let existing = GitOutput.line(from: objects) else { throw RepositoryContentsParser.unreadable("folder") }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("logbook-merge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let storage = ObjectStorage(folder: folder, existing: existing)
    let output = try git(
      ["merge-tree", "--write-tree", "-z", "--name-only", "--no-messages", head, tip], at: directory, acceptedStatus: 1, storage: storage)
    let records = RepositoryContentsParser.paths(output)
    guard let tree = records.first, RepositoryContentsParser.isHash(tree) else { throw RepositoryContentsParser.unreadable("merge") }
    return try body(tree, Array(records.dropFirst()), storage)
  }
}
