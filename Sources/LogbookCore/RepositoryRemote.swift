import Darwin
import Foundation

/// Where a repository is kept, as Git writes it down.
public enum RemoteAddress {
  /// Without the name and the password for a web server, which are neither to be shown nor to be written into another file.
  public static func withoutCredentials(_ address: String) -> String {
    guard let scheme = address.range(of: "://") else { return address }
    let rest = address[scheme.upperBound...]
    let host = rest.prefix { $0 != "/" }
    guard let at = host.lastIndex(of: "@") else { return address }
    let isWeb = ["http", "https"].contains(address[..<scheme.lowerBound].lowercased())
    // Elsewhere the name says which account to use, as in `ssh://git@host`.
    let name = isWeb ? "" : host[..<at].prefix { $0 != ":" } + "@"
    return address[..<scheme.upperBound] + name + rest[host.index(after: at)...]
  }

  public static func areSame(_ left: String, _ right: String) -> Bool { essence(left) == essence(right) }

  /// Servers take an address with and without these endings.
  private static func essence(_ address: String) -> Substring {
    var address = withoutCredentials(address)[...]
    while address.hasSuffix("/") { address.removeLast() }
    return address.hasSuffix(".git") ? address.dropLast(4) : address
  }

  /// The parts of two addresses that aren’t the same, as whole words.
  public static func differences(_ left: String, _ right: String) -> (left: Range<String.Index>, right: Range<String.Index>) {
    let (a, b) = (Array(left), Array(right))
    let isEnd = { (character: Character) in "@:/".contains(character) }
    var start = zip(a, b).prefix { $0 == $1 }.count
    let tail = zip(a.dropFirst(start).reversed(), b.dropFirst(start).reversed()).prefix { $0 == $1 }.count
    guard a != b else { return (left.endIndex..<left.endIndex, right.endIndex..<right.endIndex) }
    while start > 0, !isEnd(a[start - 1]) { start -= 1 }
    let range = { (characters: [Character], text: String) in
      var end = characters.count - tail
      while end < characters.count, end == 0 || !isEnd(characters[end - 1]) { end += 1 }
      return text.index(text.startIndex, offsetBy: start)..<text.index(text.startIndex, offsetBy: max(start, end))
    }
    return (range(a, left), range(b, right))
  }

  /// The one that counts when a repository has several.
  static func main(of names: [String]) -> String? { names.first { $0 == "origin" } ?? names.first }

  /// Prints the whole configuration, from which `remotes(from:)` takes what is written down. What `git remote` says is different when the
  /// repository has Git replace a part of each address.
  static let listingArguments = ["config", "--null", "--list"]

  /// The first address of each remote, in the order in which Git lists them.
  static func remotes(from output: Data) -> [(name: String, address: String)] {
    var addresses: [String: String] = [:]
    for entry in output.split(separator: 0) {
      let parts = entry.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
      let key = String(decoding: parts[0], as: UTF8.self)
      guard parts.count == 2, key.hasPrefix("remote."), key.hasSuffix(".url"), key.utf8.count > "remote..url".utf8.count else { continue }
      let name = String(key.dropFirst("remote.".count).dropLast(".url".count))
      if addresses[name] == nil { addresses[name] = withoutCredentials(String(decoding: parts[1], as: UTF8.self)) }
    }
    return addresses.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { ($0.key, $0.value) }
  }
}

/// The remote that a repository had.
struct RemoteChange: Equatable, Sendable {
  let name: String
  /// Nil when it was added.
  let previous: String?
  let address: String
}

// A big repository over a slow connection.
private let cloneTimeout: TimeInterval = 4 * 60 * 60

extension RepositoryWriter {
  /// Gives the repository another remote in place of the one it has, or its first one. Nothing is fetched.
  public func setRemote(_ address: String, at path: String, in workspaces: [WorkspaceRoot]) throws -> UndoableChange {
    try write(path, in: workspaces) { directory in
      guard let name = try mainRemote(at: directory) else {
        try git(["remote", "add", "--", "origin", address], at: directory)
        return UndoableChange(.remote(RemoteChange(name: "origin", previous: nil, address: address)))
      }
      let addresses = try addresses(of: name, at: directory)
      // Commits would still be pushed to the other ones.
      guard addresses.count == 1, try self.addresses(of: name, for: "pushurl", at: directory).isEmpty else {
        throw LogbookError.invalid("\(name) has several addresses. Change them in the terminal.")
      }
      try git(["remote", "set-url", "--", name, address], at: directory)
      return UndoableChange(.remote(RemoteChange(name: name, previous: addresses[0], address: address)))
    }
  }

  func setBack(_ change: RemoteChange, in directory: OwnedDirectory) throws {
    guard try addresses(of: change.name, at: directory) == [change.address] else {
      throw LogbookError.invalid("\(change.name) was changed again by now, so this can’t be undone.")
    }
    // Git would forget the branches there with it, and with them that these commits are where others can have them.
    guard try change.previous != nil || git(["for-each-ref", "--count=1", "refs/remotes/\(change.name)/"], at: directory).isEmpty else {
      throw LogbookError.invalid("\(change.name) has branches by now, so this can’t be undone.")
    }
    try git(["remote"] + (change.previous.map { ["set-url", "--", change.name, $0] } ?? ["remove", "--", change.name]), at: directory)
  }

  func mainRemote(at directory: OwnedDirectory) throws -> String? {
    RemoteAddress.main(of: String(decoding: try git(["remote"], at: directory), as: UTF8.self).split(separator: "\n").map(String.init))
  }

  /// As they are written down, which is also how the scan reads them.
  private func addresses(of remote: String, for key: String = "url", at directory: OwnedDirectory) throws -> [String] {
    let output = try git(["config", "--null", "--get-all", "remote.\(remote).\(key)"], at: directory, acceptedStatus: 1)
    return output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Gets a repository that isn’t on this Mac yet. It appears in its place when it is complete.
  public func clone(_ address: String, to path: String, in workspaces: [WorkspaceRoot]) throws {
    let root = workspaces.filter { $0.hasStablePath && path.utf8.starts(with: ($0.path + "/").utf8) }.max {
      $0.path.utf8.count < $1.path.utf8.count
    }
    // Not by character, because a letter with a mark of its own can take in the slash before it.
    let components = path.utf8.dropFirst((root?.path.utf8.count ?? 0) + 1).split(separator: UInt8(ascii: "/")).map {
      String(decoding: $0, as: UTF8.self)
    }
    guard let root, let name = components.last else { throw LogbookError.invalid("\(path) isn’t in a configured workspace.") }
    let top = try OwnedDirectory.open(path: root.path)
    let relativePath = components.joined(separator: "/")
    let existing = try components.indices.dropLast().prefix { try top.information(at: components[...$0].joined(separator: "/")) != nil }
      .count
    var isDone = false
    defer { if !isDone { top.removeEmptyDirectories(above: relativePath, keeping: existing) } }
    var folder = top
    for component in components.dropLast() { folder = try folder.makeChild(named: component) }
    guard try folder.information(named: name) == nil else { throw LogbookError.invalid("There is something else at \(path) already.") }
    let unfinished = ".logbook-clone-" + UUID().uuidString
    // Git clears away what it began, unless it is stopped the hard way.
    defer { try? FileManager.default.removeItem(at: folder.url.appendingPathComponent(unfinished)) }
    try git(["clone", "--quiet", "--", address, unfinished], at: folder, timeout: cloneTimeout)
    guard renameatx_np(folder.descriptor, unfinished, folder.descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
      throw OwnedDirectory.posixError(operation: "Move the clone to \(path)", errorNumber: errno)
    }
    isDone = true
  }
}
