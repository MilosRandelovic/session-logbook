import Foundation
import LogbookCore

extension LogbookConfiguration.Workspace {
  /// Compares the paths as they are written. Another way to write a folder that is in use is refused when the change is saved.
  func usesFolder(_ folder: URL) -> Bool { LogbookConfiguration.expandedPath(root) == folder.standardizedFileURL.path }

  init(folder: URL, besides others: [LogbookConfiguration.Workspace], repositories: [String]) {
    let base = folder.lastPathComponent
    let taken = Set(others.map(\.name))
    let name = taken.contains(base) ? (2...).lazy.map { "\(base) \($0)" }.first { !taken.contains($0) } ?? base : base
    self.init(name: name, root: folder.standardizedFileURL.path.abbreviatedPath, repositories: repositories.map { .init(name: $0) })
  }
}
