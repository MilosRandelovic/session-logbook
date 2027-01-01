import Foundation

/// What Git has staged for each path: one entry, or up to three while it is in a conflict.
struct IndexEntries: Equatable {
  struct Change: Equatable, Sendable {
    let path: Data
    /// Each with its mode, its contents and its stage, the way Git prints and reads them.
    let before: [Data]
    let after: [Data]
  }

  /// Git lists a file that it was only told about, with `git add --intent-to-add`, as an empty one. This tells the two apart.
  private static let onlyNamed = Data(" only named".utf8)

  private var entries: [Data: [Data]] = [:]

  /// The output of `git ls-files --stage -z`, and the files in it that Git was only told about.
  init(_ output: Data, onlyNamed: Set<Data> = []) throws {
    for record in output.split(separator: 0) {
      let parts = record.split(separator: UInt8(ascii: "\t"), maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { throw RepositoryContentsParser.unreadable("list of files") }
      let path = Data(parts[1])
      entries[path, default: []].append(Data(parts[0]) + (onlyNamed.contains(path) ? Self.onlyNamed : Data()))
    }
  }

  subscript(_ path: String) -> [Data] { entries[Data(path.utf8)] ?? [] }

  func changes(to later: IndexEntries) -> [Change] {
    Set(entries.keys).union(later.entries.keys).sorted { $0.lexicographicallyPrecedes($1) }.compactMap { path in
      let change = Change(path: path, before: entries[path] ?? [], after: later.entries[path] ?? [])
      return change.before == change.after ? nil : change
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
        let digits = entry.split(separator: UInt8(ascii: " ")).dropFirst().first?.count ?? 40
        return Data("0 \(String(repeating: "0", count: digits))\t".utf8) + change.path
      }
    }
    let isOnlyNamed = { (change: Change) in change.before.contains { $0.suffix(onlyNamed.count) == onlyNamed } }
    let added = changes.filter { !isOnlyNamed($0) }.flatMap { change in change.before.map { $0 + Data("\t".utf8) + change.path } }
    return (Data((removed + added).map { $0 + Data([0]) }.joined()), Set(changes.filter(isOnlyNamed).map(\.path)))
  }
}
