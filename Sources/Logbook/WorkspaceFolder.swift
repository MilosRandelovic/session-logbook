import Foundation
import LogbookCore

extension LogbookConfiguration.Workspace {
  /// Compares the paths without following links. A link to a folder that is in use is refused when the change is saved.
  func usesFolder(_ folder: URL) -> Bool { LogbookConfiguration.expandedPath(root) == folder.standardizedFileURL.path }

  init(folder: URL, besides others: [LogbookConfiguration.Workspace], repositories: [String]) {
    let base = folder.lastPathComponent
    let taken = Set(others.map(\.name))
    let name = taken.contains(base) ? (2...).lazy.map { "\(base) \($0)" }.first { !taken.contains($0) } ?? base : base
    self.init(name: name, root: folder.standardizedFileURL.path.abbreviatedPath, repositories: repositories.map { .init(name: $0) })
  }
}

/// Paths and names of references are cut at bytes. A combining mark at the start of a name makes one character with the slash before it, which
/// is then no slash to look for.
extension String {
  /// The rest of a path that is inside a folder.
  func path(below folder: String) -> String? {
    let prefix = folder + "/"
    guard utf8.starts(with: prefix.utf8) else { return nil }
    return String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
  }

  var pathComponents: [String] { utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) } }
}
