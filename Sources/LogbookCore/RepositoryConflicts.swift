import Darwin
import Foundation

/// A merge, or something like it, that waits for conflicts to be solved or for its commit.
public struct UnfinishedMerge: Equatable, Sendable {
  public enum Kind: Sendable { case merge, cherryPick, revert, rebase, squash }

  public let kind: Kind
  /// The branch or commit that is being merged, when Git says so.
  public let source: String?
  /// What Git suggests for the commit.
  public let message: String
  /// The commit that is being merged, or that a rebase began from. It tells one from another of the same kind and name.
  public let commit: String?
  /// How many commits Git still has to apply or revert once this one is made. Only a command of Git goes on with them.
  public let remaining: Int
  /// Nothing waits for a commit, only the remaining ones are still to be done.
  public var isBetweenCommits: Bool { remaining > 0 && source == nil }

  public init(kind: Kind, source: String?, message: String, commit: String? = nil, remaining: Int = 0) {
    self.kind = kind
    self.source = source
    self.message = message
    self.commit = commit
    self.remaining = remaining
  }
}

/// What keeps Git from merging a file by itself.
public enum FileConflict: Equatable, Sendable {
  public enum Side: Sendable { case ours, theirs }

  /// The same lines were changed on both sides.
  public struct Part: Equatable, Sendable {
    /// Where it starts in the file, counted from 1.
    public let line: Int
    public let ours: [String]
    public let theirs: [String]

    public init(line: Int, ours: [String], theirs: [String]) {
      self.line = line
      self.ours = ours
      self.theirs = theirs
    }
  }

  case parts([Part])
  /// A line of the file looks like one of Git’s marks, so that nothing says where one side ends. It stays like that when the line belongs to
  /// the file, so only the user can tell that it is solved.
  case unclear
  /// It has no marks of Git in it any more.
  case edited
  /// Only one of the two files can be used. A side that deleted it has none.
  case whole(hasOurs: Bool, hasTheirs: Bool)
}

public enum ConflictChoice: Sendable { case ours, theirs, both }

/// A file with the marks that Git leaves around what it couldn’t merge. It keeps every byte.
struct ConflictedText {
  struct Part {
    /// All of its lines, with the marks.
    let range: Range<Int>
    let ours: Range<Int>
    let theirs: Range<Int>
  }

  static let usualMarkLength = 7

  let lines: [Data]
  private(set) var parts: [Part] = []
  /// Lines look like marks that don’t belong together. Text in the file can look like that, and so can what is left of a conflict that was
  /// only solved in part.
  private(set) var isUnclear = false
  /// What both sides had before is in it as well. Git only adds that when it is set up to.
  private(set) var hasBase = false

  /// Git makes its marks longer for some files when the repository says so.
  init(_ contents: Data, markLength: Int = usualMarkLength) {
    lines = contents.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Data($0) }
    var (start, base, middle): (Int?, Int?, Int?) = (nil, nil, nil)
    for (index, line) in lines.enumerated() {
      switch Self.mark(line, length: markLength) {
      case UInt8(ascii: "<"):
        isUnclear = isUnclear || start != nil
        (start, base, middle) = (index, nil, nil)
      case UInt8(ascii: "|"):
        isUnclear = isUnclear || start == nil || base != nil || middle != nil
        (base, hasBase) = (index, true)
      // Outside of a conflict, it is how a heading is underlined.
      case UInt8(ascii: "=") where start != nil:
        isUnclear = isUnclear || middle != nil
        middle = index
      case UInt8(ascii: ">"):
        if let start, let middle, middle > base ?? start {
          parts.append(Part(range: start..<(index + 1), ours: (start + 1)..<(base ?? middle), theirs: (middle + 1)..<index))
        } else {
          isUnclear = true
        }
        (start, base, middle) = (nil, nil, nil)
      default: break
      }
    }
    isUnclear = isUnclear || start != nil
  }

  private static func mark(_ line: Data, length: Int) -> UInt8? {
    let mark = line.prefix(length)
    guard let first = mark.first, "<|=>".utf8.contains(first), mark.count == length, mark.allSatisfy({ $0 == first }) else { return nil }
    let next = line.dropFirst(length).first
    return next == nil || next == UInt8(ascii: " ") || next == UInt8(ascii: "\r") ? first : nil
  }

  /// Whether one of these lines looks like the mark that Git puts before what both sides had.
  static func hasBaseMark(_ contents: Data, markLength: Int) -> Bool {
    contents.split(separator: UInt8(ascii: "\n")).contains { mark($0, length: markLength) == UInt8(ascii: "|") }
  }

  var shown: [FileConflict.Part] {
    parts.map { part in
      let text = { (range: Range<Int>) in lines[range].map { String(decoding: $0, as: UTF8.self) } }
      return .init(line: part.range.lowerBound + 1, ours: text(part.ours), theirs: text(part.theirs))
    }
  }

  func solving(_ index: Int, with choice: ConflictChoice) -> Data {
    let part = parts[index]
    let chosen =
      switch choice {
      case .ours: Array(lines[part.ours])
      case .theirs: Array(lines[part.theirs])
      case .both: Array(lines[part.ours]) + lines[part.theirs]
      }
    return Data((lines[..<part.range.lowerBound] + chosen + lines[part.range.upperBound...]).joined(separator: Data("\n".utf8)))
  }
}

/// What solving a part of a conflict did to the file, and to what is staged once it was the last part.
struct SolvedConflict: Equatable, Sendable {
  let path: String
  let before: Data
  let after: Data
  let index: [IndexEntries.Change]
}

private let largestConflict = 4 * 1_024 * 1_024

extension RepositoryReader {
  func hasUnmergedFiles(at directory: OwnedDirectory) throws -> Bool { try !git(["ls-files", "--unmerged", "-z"], at: directory).isEmpty }

  func isRebasing(at directory: OwnedDirectory) throws -> Bool { try isRebasing(in: gitDirectory(of: directory)) }

  private func isRebasing(in folder: OwnedDirectory) throws -> Bool {
    try ["rebase-merge", "rebase-apply"].contains { try folder.information(named: $0) != nil }
  }

  /// The folder that Git keeps for this checkout.
  func gitDirectory(of directory: OwnedDirectory) throws -> OwnedDirectory {
    guard let path = GitOutput.line(from: try git(["rev-parse", "--absolute-git-dir"], at: directory)) else {
      throw RepositoryContentsParser.unreadable("folder")
    }
    return try OwnedDirectory.open(path: path)
  }

  /// Nil when nothing is unfinished.
  public func unfinishedMerge(at path: String, in workspaces: [WorkspaceRoot]) throws -> UnfinishedMerge? {
    try read(path, in: workspaces) { try unfinishedMerge(at: $0) }
  }

  func unfinishedMerge(at directory: OwnedDirectory) throws -> UnfinishedMerge? {
    let folder = try gitDirectory(of: directory)
    let text = { (name: String) in try folder.contents(at: name, limit: largestConflict).map { String(decoding: $0, as: UTF8.self) } }
    // Git’s own remarks come last. They would be part of the message when it isn’t edited by an editor that Git started.
    let message = try text("MERGE_MSG")?.split(separator: "\n", omittingEmptySubsequences: false).prefix { !$0.hasPrefix("# Conflicts:") }
      .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if try isRebasing(in: folder) {
      let start = try commit(in: "rebase-merge/orig-head", of: folder) ?? commit(in: "rebase-apply/orig-head", of: folder)
      return UnfinishedMerge(kind: .rebase, source: nil, message: message ?? "", commit: start)
    }
    let sequence = try sequence(in: folder)
    for (name, kind) in [("MERGE_HEAD", UnfinishedMerge.Kind.merge), ("CHERRY_PICK_HEAD", .cherryPick), ("REVERT_HEAD", .revert)] {
      guard let commit = try commit(in: name, of: folder) else { continue }
      let quoted = kind == .merge ? message?.split(separator: "\n").first?.split(separator: "'", omittingEmptySubsequences: false) : nil
      let source = quoted.flatMap { $0.count > 2 ? String($0[1]) : nil }
      return UnfinishedMerge(
        kind: kind, source: source ?? String(commit.prefix(7)), message: message ?? "", commit: commit,
        remaining: sequence?.kind == kind ? sequence?.remaining ?? 0 : 0)
    }
    if let sequence {
      return UnfinishedMerge(kind: sequence.kind, source: nil, message: "", commit: sequence.next, remaining: sequence.remaining)
    }
    // Git only forgets it with the next commit, also when nothing of it is staged any more.
    guard let tip = try squashedCommit(in: folder) else { return nil }
    let changed = try changedPaths(["HEAD...\(tip)"], at: directory)
    guard try !changed.isDisjoint(with: changedPaths(["--cached"], at: directory)) else { return nil }
    return UnfinishedMerge(kind: .squash, source: nil, message: "", commit: tip)
  }

  /// What `git cherry-pick` or `git revert` still has to do of several commits. Git lists the one that it stopped at as well, and forgets the
  /// list with the commit for the last one.
  private func sequence(in folder: OwnedDirectory) throws -> (kind: UnfinishedMerge.Kind, next: String, remaining: Int)? {
    guard try folder.information(named: "sequencer") != nil, let list = try folder.contents(at: "sequencer/todo", limit: largestConflict)
    else { return nil }
    let steps = String(decoding: list, as: UTF8.self).split(separator: "\n").map { $0.split(separator: " ", maxSplits: 2) }.filter {
      $0.count > 1 && $0[0] != "#"
    }
    guard steps.count > 1 else { return nil }
    return (steps[1][0] == "revert" ? .revert : .cherryPick, String(steps[1][1]), steps.count - 1)
  }

  /// What the first line of a file in Git’s folder names.
  func commit(in name: String, of folder: OwnedDirectory) throws -> String? {
    guard try folder.information(at: name) != nil else { return nil }
    return try folder.contents(at: name, limit: largestConflict).flatMap {
      String(decoding: $0, as: UTF8.self).split(separator: "\n").first.map(String.init)
    }
  }

  /// Git lists the commits that it staged as one change, the newest first.
  fileprivate func squashedCommit(in folder: OwnedDirectory) throws -> String? {
    guard let list = try folder.contents(at: "SQUASH_MSG", limit: largestConflict) else { return nil }
    let commit = String(decoding: list, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("commit ") }?.dropFirst("commit ".count)
    return commit.map(String.init).flatMap { RepositoryContentsParser.isHash($0) ? $0 : nil }
  }

  /// The files of an unfinished merge whose conflicts are solved.
  public func solvedConflicts(at path: String, in workspaces: [WorkspaceRoot]) throws -> Set<String> {
    try read(path, in: workspaces) { directory in
      let output = try git(["ls-files", "--resolve-undo", "-z"], at: directory)
      return Set(RepositoryContentsParser.paths(output).compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) })
    }
  }

  public func conflict(in file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]) throws -> FileConflict {
    try read(path, in: workspaces) { directory in try conflict(in: file, at: directory).shown }
  }

  func conflict(in file: ChangedFile, at directory: OwnedDirectory) throws -> (shown: FileConflict, text: ConflictedText?) {
    let (hasOurs, hasTheirs) = try sides(of: file, at: directory)
    let whole = FileConflict.whole(hasOurs: hasOurs, hasTheirs: hasTheirs)
    guard hasOurs, hasTheirs, let contents = try directory.contents(at: file.path, limit: largestConflict),
      !contents.prefix(8_000).contains(0)
    else { return (whole, nil) }
    let length = try markLength(in: file.path, at: directory)
    let text = ConflictedText(contents, markLength: length)
    // What looks like the mark of Git can also be a line of this side. What comes after it would then be taken for what both sides had.
    let isFromHere = { ConflictedText.hasBaseMark(try git(["cat-file", "blob", ":2:" + file.path], at: directory), markLength: length) }
    guard !text.isUnclear, try !text.hasBase || !isFromHere() else { return (.unclear, nil) }
    return (text.parts.isEmpty ? .edited : .parts(text.shown), text)
  }

  /// How many characters the marks have that Git puts into this file.
  func markLength(in path: String, at directory: OwnedDirectory) throws -> Int {
    let attribute = RepositoryContentsParser.paths(try git(["check-attr", "-z", "conflict-marker-size", "--", path], at: directory)).last
    return attribute.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? ConflictedText.usualMarkLength
  }

  /// Which sides of a conflict still have the file.
  func sides(of file: ChangedFile, at directory: OwnedDirectory) throws -> (hasOurs: Bool, hasTheirs: Bool) {
    let entries = RepositoryContentsParser.paths(try git(["ls-files", "--unmerged", "-z", "--", file.path], at: directory))
    let stages = Set(entries.compactMap { $0.split(separator: "\t").first?.last })
    guard !stages.isEmpty else { throw LogbookError.invalid("The conflict in \(file.path) is solved already.") }
    return (stages.contains("2"), stages.contains("3"))
  }
}

extension RepositoryWriter {
  /// Puts the chosen lines in the place of a conflict. Once no other is left in the file, it is staged as solved.
  public func solve(
    _ part: FileConflict.Part, with choice: ConflictChoice, in file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]
  ) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      guard let text = try reader.conflict(in: file, at: directory).text, let index = text.shown.firstIndex(of: part) else {
        throw LogbookError.invalid("\(file.path) has changed in the meantime. Look at it again first.")
      }
      let (before, after) = (Data(text.lines.joined(separator: Data("\n".utf8))), text.solving(index, with: choice))
      try directory.replaceContents(at: file.path, with: after)
      guard text.parts.count == 1 else { return UndoableChange(.solved(.init(path: file.path, before: before, after: after, index: []))) }
      let entries = try self.index(at: directory)
      do { try git(["add", "--", file.path], at: directory) } catch {
        try directory.replaceContents(at: file.path, with: before)
        throw error
      }
      let changes = entries.changes(to: try self.index(at: directory))
      return UndoableChange(.solved(.init(path: file.path, before: before, after: after, index: changes)))
    }
  }

  /// Something that cancelling would clear away although it isn’t part of what is unfinished.
  func otherWork(besides unfinished: UnfinishedMerge.Kind, at directory: OwnedDirectory) throws -> String? {
    var changed = try reader.changedPaths(["--cached"], at: directory)
    let merged = { (tip: String) in try paths(ofMerging: tip, into: "HEAD", at: directory) }
    switch unfinished {
    case .merge: changed.subtract(try merged("MERGE_HEAD"))
    case .squash: if let tip = try reader.squashedCommit(in: reader.gitDirectory(of: directory)) { changed.subtract(try merged(tip)) }
    case .cherryPick: changed = try without("CHERRY_PICK_HEAD", isReverted: false, in: changed, at: directory)
    case .revert: changed = try without("REVERT_HEAD", isReverted: true, in: changed, at: directory)
    case .rebase:
      // This is the only one for which Git also takes back what isn’t staged.
      changed.formUnion(try changedFiles(at: directory))
      // It can also wait between two commits.
      if try resolve("REBASE_HEAD", at: directory) != nil {
        changed = try without("REBASE_HEAD", isReverted: false, in: changed, at: directory)
      }
    }
    return changed.firstPath
  }

  /// The files that aren’t from applying this commit, or from reverting it. Git also finds them under the name that they have here by now, so
  /// it tries it again with what the commit came after.
  private func without(_ name: String, isReverted: Bool, in files: Set<Data>, at directory: OwnedDirectory) throws -> Set<Data> {
    let show = ["show", "-z", "--format=", "--name-only", "--no-renames", "--no-ext-diff"] + RepositoryReader.commitOptions
    let named = { files.subtracting(RepositoryContentsParser.exactPaths(try reader.git(show + [name, "--"], at: directory))) }
    guard let commit = try resolve(name, at: directory) else { return files }
    // Git doesn’t note which one the commit was compared with when it has several. Only the right one explains everything.
    let others = try parents(of: commit, at: directory).map { parent in
      let (tip, base) = isReverted ? (parent, commit) : (commit, parent)
      do { return files.subtracting(try paths(ofMerging: tip, into: "HEAD", since: base, at: directory)) } catch is CannotTryMerge {
        return try named()
      }
    }
    return try others.min { $0.count < $1.count } ?? named()
  }

  /// Uses the whole file of one side, or deletes it when that side did.
  public func choose(_ side: FileConflict.Side, for file: ChangedFile, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> UndoableChange
  {
    try write(path, in: workspaces) { directory in
      let (hasOurs, hasTheirs) = try reader.sides(of: file, at: directory)
      guard try !index(at: directory)[file.path].contains(where: \.isRepository) else {
        throw LogbookError.invalid("\(file.path) is a repository of its own. Check out the commit you want there, and stage it with Git.")
      }
      // It can also be a folder by now, or have been edited into something that is neither side.
      let before = try index(at: directory)
      let wasThere = try directory.information(at: file.path) != nil
      let store = DiscardedFiles(checkout: directory, gitDirectory: try reader.gitDirectory(of: directory), startingAt: now())
      if wasThere { try store.take(file.path) }
      do {
        if side == .ours ? hasOurs : hasTheirs {
          try git(["checkout", "--quiet", side == .ours ? "--ours" : "--theirs", "--", file.path], at: directory)
          try git(["add", "--", file.path], at: directory)
        } else {
          try git(["update-index", "--force-remove", "--", file.path], at: directory)
        }
      } catch { throw store.putBack(wasThere ? [(file.path, true)] : [], after: error) }
      let after = try index(at: directory)
      let held = HeldFile(path: file.path, wasThere: wasThere, staged: after[file.path])
      return UndoableChange(.chosen(held, folder: store.name, before.changes(to: after)))
    }
  }

  func unsolve(_ change: SolvedConflict, in directory: OwnedDirectory) throws {
    try refuseChanges(since: change.index, in: directory)
    guard try directory.contents(at: change.path, limit: change.after.count) == change.after else {
      throw LogbookError.invalid("\(change.path) has changed since, so this can’t be undone.")
    }
    // Another program can have the index right now, so the file only changes once Git is done.
    try revert(change.index, in: directory)
    try directory.replaceContents(at: change.path, with: change.before)
  }

  func unchoose(_ file: HeldFile, from folder: String, _ changes: [IndexEntries.Change], in directory: OwnedDirectory) throws {
    try refuseChanges(since: changes, in: directory)
    try putBack([file], from: folder, reverting: changes, in: directory)
  }
}
