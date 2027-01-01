import Darwin
import Foundation

/// What another commit puts into the folder.
struct IncomingFiles {
  private(set) var paths = Set<Data>()
  /// Git leaves the folder of one where it is, but replaces a file or a link.
  private(set) var submodules = Set<Data>()

  /// `list` has Git name them, with the option that it gets for the submodules.
  init(_ list: (_ option: String) throws -> Set<Data>) rethrows {
    paths = try list("--ignore-submodules=none")
    if !paths.isEmpty { submodules = paths.subtracting(try list("--ignore-submodules=all")) }
  }

  /// From what `git ls-tree -z` lists.
  init(tree: Data) {
    for entry in tree.split(separator: 0) {
      guard let path = entry.split(separator: UInt8(ascii: "\t"), maxSplits: 1).last.map({ Data($0) }) else { continue }
      paths.insert(path)
      if entry.starts(with: "160000 ".utf8) { submodules.insert(path) }
    }
  }
}

/// When Git puts a file of another commit into the folder, it replaces one there that it ignores without a word, because it takes that for
/// something that can be made again. A `.env` can’t. So Logbook looks for such files before it has Git do that. Git’s own
/// `--no-overwrite-ignore` isn’t enough, because only switching branches and a merge that just moves the branch forward heed it. They get it as
/// well, for a file that appears in between.
extension RepositoryWriter {
  /// For when the folder goes from what is checked out to another commit. That it doesn’t exist is for Git to say.
  func refuseFilesInTheWay(ofMovingTo revision: String, at directory: OwnedDirectory) throws {
    guard let tip = try resolve(revision, at: directory) else { return }
    guard let head = try head(of: directory) else { return try refuseFilesInTheWay(of: files(of: tip, at: directory), at: directory) }
    try refuseFilesInTheWay(ofChangesIn: [head, tip], at: directory)
  }

  /// For when the folder gets these changes, as `git diff` takes them.
  func refuseFilesInTheWay(ofChangesIn range: [String], at directory: OwnedDirectory) throws {
    try refuseFilesInTheWay(of: IncomingFiles { try reader.changedPaths(["--diff-filter=d", $0] + range, at: directory) }, at: directory)
  }

  /// Git itself takes care of the files it knows.
  func refuseFilesInTheWay(of files: IncomingFiles, at directory: OwnedDirectory) throws {
    guard !files.paths.isEmpty else { return }
    let known = RepositoryContentsParser.exactPaths(try git(["ls-files", "-z"], at: directory))
    let spellings = Dictionary(known.map { (Self.folded($0), $0) }, uniquingKeysWith: { first, _ in first })
    for path in files.paths.subtracting(known).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      guard let found = try directory.first(onTheWayTo: String(decoding: path, as: UTF8.self)) else { continue }
      // Most volumes don’t tell apart names that differ only in case, such as the old and the new one of a file.
      if let other = spellings[Self.folded(Data(found.path.utf8))],
        let same = try? directory.information(at: String(decoding: other, as: UTF8.self)), same.st_ino == found.information.st_ino,
        same.st_dev == found.information.st_dev
      {
        continue
      }
      if found.information.st_mode & S_IFMT == S_IFDIR,
        try files.submodules.contains(path) || git(["ls-files", "-z", "--others", "--", found.path], at: directory).isEmpty
      {
        continue
      }
      throw LogbookError.invalid("\(found.path) isn’t in Git here and would be replaced. Move it away first.")
    }
  }

  func files(of commit: String, at directory: OwnedDirectory) throws -> IncomingFiles {
    IncomingFiles(tree: try git(["ls-tree", "-r", "-z", commit], at: directory))
  }

  private static func folded(_ path: Data) -> String {
    String(decoding: path, as: UTF8.self).precomposedStringWithCanonicalMapping.lowercased()
  }
}

private extension OwnedDirectory {
  /// What is at a path below this directory, or the first thing on the way to it that isn’t a directory.
  func first(onTheWayTo relativePath: String) throws -> (path: String, information: stat)? {
    let names = relativePath.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    var folder = self
    for (index, name) in names.enumerated() {
      guard let information = try folder.information(named: name) else { return nil }
      guard index < names.count - 1, information.st_mode & S_IFMT == S_IFDIR else {
        return (names[...index].joined(separator: "/"), information)
      }
      folder = try folder.child(named: name)
    }
    return nil
  }
}
