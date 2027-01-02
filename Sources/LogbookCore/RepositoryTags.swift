import Foundation

/// A tag on a commit.
public struct Tag: Identifiable, Equatable, Sendable {
  /// A tag as it is at one moment. Another one can get the same name later.
  public struct Reference: Hashable, Sendable {
    public let name: String
    /// What the name stands for in Git: the commit, or an object of its own when the tag has a message.
    public let object: String

    public init(name: String, object: String) {
      self.name = name
      self.object = object
    }

    var fullName: String { "refs/tags/" + name }
  }

  /// How it is unlike the tag of the same name on the main remote, as of the last fetch.
  public enum Difference: Hashable, Sendable {
    /// The remote has none.
    case onlyHere
    /// The name stands for this object there.
    case moved(to: String)
    /// The remote had it at an earlier fetch.
    case deleted
  }

  public let name: String
  public let commit: String
  /// The message of the tag, or of the commit when the tag has none.
  public let subject: String
  public let createdAt: Date?
  public let object: String
  /// Nil when both are the same, and before the first fetch.
  public let difference: Difference?

  public var id: String { name }
  public var reference: Reference { Reference(name: name, object: object) }

  /// Without an `object` of its own it stands for the commit.
  public init(name: String, commit: String, subject: String, createdAt: Date? = nil, object: String? = nil, difference: Difference? = nil) {
    self.name = name
    self.commit = commit
    self.subject = subject
    self.createdAt = createdAt
    self.object = object ?? commit
    self.difference = difference
  }

  func comparing(with remote: RemoteTags) -> Tag {
    Tag(name: name, commit: commit, subject: subject, createdAt: createdAt, object: object, difference: remote.difference(of: reference))
  }
}

/// The tags of a repository, compared with those on its main remote.
public struct TagList: Equatable, Sendable {
  /// The newest first.
  public let tags: [Tag]
  /// The name of the main remote.
  public let remote: String?
  /// When that was last asked for its tags.
  public let checkedAt: Date?

  public init(tags: [Tag], remote: String? = nil, checkedAt: Date? = nil) {
    self.tags = tags
    self.remote = remote
    self.checkedAt = checkedAt
  }
}

/// The commits that a tag is on here and on the main remote. Nil for one that isn’t in this repository.
public struct TagComparison: Equatable, Sendable {
  public let here: Commit?
  public let there: Commit?

  public init(here: Commit?, there: Commit?) {
    self.here = here
    self.there = there
  }
}

/// What the main remote was last found to have. Git keeps nothing of that, so by itself it can’t tell a tag that was never pushed from one
/// that was deleted there.
struct RemoteTags: Codable, Equatable {
  private static let fileName = "logbook-tags.json"
  private static let largestFile = 64 * 1_024 * 1_024

  /// The tags that another remote had say nothing about this one.
  let address: String
  /// Nil while only tags that were pushed since are known.
  private(set) var checkedAt: Date?
  /// The object of each tag, by its name as Git has it.
  private var present: [Data: String] = [:]
  /// Those that are still here, but not there any more.
  private var gone: [Data: String] = [:]

  init(address: String) { self.address = address }

  func has(_ name: String) -> Bool { present[Data(name.utf8)] != nil }
  func objects(among here: [Data: String]) -> [String] { here.filter { present[$0.key] == $0.value }.map(\.value) }

  func difference(of tag: Tag.Reference) -> Tag.Difference? {
    let name = Data(tag.name.utf8)
    if let object = present[name] { return object == tag.object ? nil : .moved(to: object) }
    guard checkedAt != nil else { return nil }
    return gone[name] == tag.object ? .deleted : .onlyHere
  }

  mutating func add(_ tag: Tag.Reference) { present[Data(tag.name.utf8)] = tag.object }

  mutating func replace(with tags: [Data: String], besides here: [Data: String], at date: Date) {
    gone = gone.merging(present) { $1 }.filter { tags[$0.key] == nil && here[$0.key] == $0.value }
    (present, checkedAt) = (tags, date)
  }

  /// Nil when nothing is known of the remote at this address.
  static func stored(in folder: OwnedDirectory, for address: String) -> RemoteTags? {
    guard let data = try? folder.contents(at: fileName, limit: largestFile), let tags = try? JSONDecoder().decode(Self.self, from: data),
      RemoteAddress.areSame(tags.address, address)
    else { return nil }
    return tags
  }

  func store(in folder: OwnedDirectory) throws {
    try JSONEncoder().encode(self).write(to: folder.url.appendingPathComponent(Self.fileName), options: .atomic)
  }
}

extension RepositoryReader {
  public func tags(at path: String, in workspaces: [WorkspaceRoot]) throws -> TagList {
    try read(path, in: workspaces) { try tags(at: $0) }
  }

  func tags(at directory: OwnedDirectory) throws -> TagList {
    let tags = try RepositoryContentsParser.tags(
      git(["for-each-ref", "--sort=-creatordate", "--format=" + RepositoryContentsParser.tagFormat, "refs/tags"], at: directory))
    guard let (remote, known) = try remoteTags(at: directory) else { return TagList(tags: tags) }
    return TagList(tags: tags.map { $0.comparing(with: known) }, remote: remote, checkedAt: known.checkedAt)
  }

  /// `object` is what the main remote has under the name of this tag.
  public func compare(_ tag: Tag, with object: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> TagComparison {
    try validate(object)
    return try read(path, in: workspaces) { directory in
      let commit = { (object: String) in
        try resolve(object + "^{commit}", at: directory).flatMap { try commits([$0], limit: 1, at: directory).first }
      }
      return TagComparison(here: try commit(tag.object), there: try commit(object))
    }
  }

  func mainRemote(at directory: OwnedDirectory) throws -> (name: String, address: String)? {
    let remotes = RemoteAddress.remotes(from: try git(RemoteAddress.listingArguments, at: directory))
    return RemoteAddress.main(of: remotes.map(\.name)).flatMap { name in remotes.first { $0.name == name } }
  }

  /// The main remote, and what is known of its tags.
  func remoteTags(at directory: OwnedDirectory) throws -> (remote: String, known: RemoteTags)? {
    guard let remote = try mainRemote(at: directory) else { return nil }
    return (remote.name, RemoteTags.stored(in: try commonDirectory(of: directory), for: remote.address) ?? .init(address: remote.address))
  }

  func tagObjects(at directory: OwnedDirectory) throws -> [Data: String] {
    RepositoryContentsParser.objects(
      try git(["for-each-ref", "--format=%(objectname) %(refname)", "refs/tags"], at: directory), separator: " ")
  }

  /// What all worktrees of a repository share.
  func commonDirectory(of directory: OwnedDirectory) throws -> OwnedDirectory {
    guard let path = GitOutput.line(from: try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: directory)) else {
      throw RepositoryContentsParser.unreadable("folder")
    }
    return try OwnedDirectory.open(path: path)
  }
}

/// What was done to a tag.
struct TagChange: Equatable, Sendable {
  let name: String
  /// Nil when there was none.
  let from: String?
  /// Nil when it was deleted.
  let to: String?
}

extension RepositoryWriter {
  /// Gets the tags of the main remote that aren’t here, and notes which it has.
  ///
  /// A tag that is here stays as it is. Git’s own `--tags` ends with an error when one of them was moved on the remote.
  func fetchTags(at directory: OwnedDirectory) throws {
    guard let (remote, stored) = try reader.remoteTags(at: directory) else { return }
    let option = try git(["config", "--get", "remote.\(remote).tagOpt"], at: directory, acceptedStatus: 1)
    guard GitOutput.line(from: option) != "--no-tags" else { return }
    let there = RepositoryContentsParser.objects(
      try git(["ls-remote", "--quiet", "--refs", "--tags", remote], at: directory), separator: "\t")
    let here = try reader.tagObjects(at: directory)
    // The history before a shallow clone begins would come along with an older tag.
    if GitOutput.line(from: try git(["rev-parse", "--is-shallow-repository"], at: directory)) != "true" {
      let missing = there.keys.filter { here[$0] == nil }.map { $0 + Data(":refs/tags/".utf8) + $0 }
      let moved = there.filter { here[$0.key] != nil && here[$0.key] != $0.value }
      let unknown = try missingObjects(among: Set(moved.values), at: directory)
      try fetchTags(missing + moved.filter { unknown.contains($0.value) }.map(\.key), from: remote, at: directory)
    }
    var known = stored
    known.replace(with: there, besides: here, at: now())
    try known.store(in: reader.commonDirectory(of: directory))
  }

  /// Each is the name of a tag, after which a colon and a whole reference can say where to put it.
  private func fetchTags(_ names: [Data], from remote: String, at directory: OwnedDirectory) throws {
    guard !names.isEmpty else { return }
    let list = Data(names.map { Data("refs/tags/".utf8) + $0 + Data("\n".utf8) }.joined())
    // Git ends with this status when there is no room for one of them, as for `a/b` beside `a`. It has stored the others then.
    try git(
      ["fetch", "--quiet", "--no-tags", "--no-prune", "--no-write-fetch-head", "--no-recurse-submodules", "--stdin", remote], input: list,
      at: directory, acceptedStatus: 1)
  }

  private func missingObjects(among objects: Set<String>, at directory: OwnedDirectory) throws -> Set<String> {
    guard !objects.isEmpty else { return [] }
    let list = Data(objects.map { $0 + "\n" }.joined().utf8)
    let output = String(decoding: try git(["cat-file", "--batch-check"], input: list, at: directory), as: UTF8.self)
    return Set(output.split(separator: "\n").filter { $0.hasSuffix(" missing") }.map { String($0.dropLast(" missing".count)) })
  }

  /// Puts a tag on a commit. With a message it also says who made it and when.
  public func createTag(_ name: String, message: String, on commit: String, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> UndoableChange
  {
    try reader.validate(commit)
    return try write(path, in: workspaces) { directory in
      // Git would take `-f` for an option.
      guard !name.hasPrefix("-"), try run(["check-ref-format", "refs/tags/" + name], at: directory).status == 0 else {
        throw LogbookError.invalid("“\(name)” can’t be the name of a tag.")
      }
      if message.isEmpty {
        // A signature needs a message, for which Git would open an editor.
        try git(["tag", "--no-sign", name, commit], at: directory)
      } else {
        try git(["tag", "--annotate", "--cleanup=whitespace", "--file=-", name, commit], input: Data(message.utf8), at: directory)
      }
      guard let object = try resolve("refs/tags/" + name, at: directory) else { throw LogbookError.invalid("\(name) no longer exists.") }
      return UndoableChange(.tag(TagChange(name: name, from: nil, to: object)))
    }
  }

  /// Sends one tag to a remote, which can’t be undone.
  public func push(_ tag: Tag.Reference, to remote: String, at path: String, in workspaces: [WorkspaceRoot]) throws {
    try write(path, in: workspaces) { directory in
      try refuseChange(of: tag, at: directory)
      // The user can have Git send other tags along.
      let arguments = ["push", "--porcelain", "--no-follow-tags", remote, "\(tag.object):\(tag.fullName)"]
      let result = try run(arguments, at: directory)
      guard result.status == 0 else {
        guard !Self.isRejected(result) else {
          throw LogbookError.invalid("\(remote) has another \(tag.name) already. Fetch to compare the two.")
        }
        throw failure(result, at: directory)
      }
      guard let (main, stored) = try reader.remoteTags(at: directory), main == remote else { return }
      var known = stored
      known.add(tag)
      try known.store(in: reader.commonDirectory(of: directory))
    }
  }

  /// Deletes a tag here, and nowhere else.
  public func delete(_ tag: Tag.Reference, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      try refuseChange(of: tag, at: directory)
      return try change(TagChange(name: tag.name, from: tag.object, to: nil), at: directory)
    }
  }

  /// Has a tag stand for what it does on the main remote.
  public func replace(_ tag: Tag.Reference, with object: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try reader.validate(object)
    return try write(path, in: workspaces) { directory in
      try refuseChange(of: tag, at: directory)
      if try !missingObjects(among: [object], at: directory).isEmpty, let remote = try reader.mainRemote(at: directory) {
        try fetchTags([Data(tag.name.utf8)], from: remote.name, at: directory)
      }
      guard try missingObjects(among: [object], at: directory).isEmpty else {
        throw LogbookError.invalid("\(tag.name) was moved again on the remote. Fetch to see where it is now.")
      }
      return try change(TagChange(name: tag.name, from: tag.object, to: object), at: directory)
    }
  }

  func undo(_ change: TagChange, at directory: OwnedDirectory) throws {
    guard try resolve("refs/tags/" + change.name, at: directory) == change.to else {
      throw LogbookError.invalid("\(change.name) has changed since, so this can’t be undone.")
    }
    if change.from == nil, let (remote, known) = try reader.remoteTags(at: directory), known.has(change.name) {
      throw LogbookError.invalid("\(change.name) is on \(remote) already, so others can have it.")
    }
    try self.change(TagChange(name: change.name, from: change.to, to: change.from), at: directory)
  }

  /// The tags that are on the main remote, as `git rev-list --stdin` takes what is to be left out. A commit can be there only through one.
  func pushedTags(at directory: OwnedDirectory) throws -> Data {
    guard let known = try reader.remoteTags(at: directory)?.known else { return Data() }
    return Data(try known.objects(among: reader.tagObjects(at: directory)).map { "^\($0)\n" }.joined().utf8)
  }

  private func refuseChange(of tag: Tag.Reference, at directory: OwnedDirectory) throws {
    guard try resolve(tag.fullName, at: directory) == tag.object else {
      throw LogbookError.invalid("\(tag.name) has changed in the meantime. Look at it again first.")
    }
  }

  /// Names what Git should find, so that a tag that somebody else makes or moves in the same moment stays.
  @discardableResult private func change(_ change: TagChange, at directory: OwnedDirectory) throws -> UndoableChange {
    let name = "refs/tags/" + change.name
    let arguments = change.to.map { [name, $0, change.from ?? ""] } ?? ["-d", name, change.from ?? ""]
    try git(["update-ref"] + arguments, at: directory)
    return UndoableChange(.tag(change))
  }
}
