import Foundation
import LogbookCore

extension LogbookConfiguration.Workspace {
  func usesFolder(_ folder: URL) -> Bool {
    let folders = [URL(fileURLWithPath: NSString(string: root).expandingTildeInPath), folder]
    let paths = folders.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
    return paths[0] == paths[1]
  }

  init(folder: URL, besides others: [LogbookConfiguration.Workspace], findRepositories: (_ folder: URL) throws -> [String]) throws {
    let base = folder.lastPathComponent
    let taken = Set(others.map(\.name))
    let name = taken.contains(base) ? (2...).lazy.map { "\(base) \($0)" }.first { !taken.contains($0) } ?? base : base
    self.init(
      name: name, root: folder.standardizedFileURL.path.abbreviatedPath, repositories: try findRepositories(folder).map { .init(name: $0) })
  }
}
