import Foundation

/// What Git has staged for each path: one entry, or up to three while it is in a conflict.
struct IndexEntries: Equatable {
  struct Entry: Equatable, Sendable {
    /// Its mode, its contents and its stage, the way Git prints and reads them.
    let text: Data
    /// Git lists a file that it was only told about, with `git add --intent-to-add`, as an empty one.
    let isOnlyNamed: Bool

    /// It stands for a commit of a repository inside this one.
    var isRepository: Bool { text.starts(with: Data("160000 ".utf8)) }
  }

  struct Change: Equatable, Sendable {
    let path: Data
    let before: [Entry]
    let after: [Entry]
  }

  private var entries: [Data: [Entry]] = [:]

  /// The output of `git ls-files --stage -z`, and the files in it that Git was only told about.
  init(_ output: Data, onlyNamed: Set<Data> = []) throws {
    for record in output.split(separator: 0) {
      let parts = record.split(separator: UInt8(ascii: "\t"), maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { throw RepositoryContentsParser.unreadable("list of files") }
      let path = Data(parts[1])
      entries[path, default: []].append(Entry(text: Data(parts[0]), isOnlyNamed: onlyNamed.contains(path)))
    }
  }

  subscript(_ path: String) -> [Entry] { entries[Data(path.utf8)] ?? [] }

  func changes(to later: IndexEntries) -> [Change] {
    Set(entries.keys).union(later.entries.keys).sorted { $0.lexicographicallyPrecedes($1) }.compactMap { path in
      let change = Change(path: path, before: entries[path] ?? [], after: later.entries[path] ?? [])
      return change.before == change.after ? nil : change
    }
  }

  /// Those of these files. One can also have taken the place of a folder, or the other way round.
  func changes(to later: IndexEntries, in paths: [String]) -> [Change] {
    let paths = paths.map { Data(($0.utf8.last == UInt8(ascii: "/") ? $0.dropLast() : $0[...]).utf8) }
    let isInside = { (path: Data, folder: Data) in path.starts(with: folder) && path.dropFirst(folder.count).first == UInt8(ascii: "/") }
    return changes(to: later).filter { change in
      paths.contains { $0 == change.path || isInside(change.path, $0) || isInside($0, change.path) }
    }
  }

  /// A path that is no longer as the changes left it.
  func firstDifference(from changes: [Change]) -> String? {
    changes.first { entries[$0.path] ?? [] != $0.after }.map { String(decoding: $0.path, as: UTF8.self) }
  }

  /// What `git update-index -z --index-info` has to read to take the changes back, and the files that Git then has to be told about again.
  /// Everything is removed before anything is added, because a file can be in the place of a folder.
  static func reverting(_ changes: [Change]) -> (entries: Data, onlyNamed: Set<Data>) {
    let removed = changes.flatMap { change in
      change.after.prefix(1).map { entry in
        // No contents are as many zeros as Git’s names for contents have digits.
        let digits = entry.text.split(separator: UInt8(ascii: " ")).dropFirst().first?.count ?? 40
        return Data("0 \(String(repeating: "0", count: digits))\t".utf8) + change.path
      }
    }
    let isOnlyNamed = { (change: Change) in change.before.contains(where: \.isOnlyNamed) }
    let added = changes.filter { !isOnlyNamed($0) }.flatMap { change in change.before.map { $0.text + Data("\t".utf8) + change.path } }
    return (Data((removed + added).map { $0 + Data([0]) }.joined()), Set(changes.filter(isOnlyNamed).map(\.path)))
  }
}
