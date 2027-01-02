import Foundation

/// A file that was discarded.
struct HeldFile: Equatable, Sendable {
  let path: String
  /// False for one that was deleted, and that discarding brought back.
  let wasThere: Bool
  /// What Git has staged for the file that discarding left in its place. It tells whether that is still the same one.
  let staged: [IndexEntries.Entry]
  /// Nothing of it was staged, but Git was told about it with `git add --intent-to-add`.
  var wasNamed = false

  /// Otherwise nothing took its place.
  var isReplaced: Bool { !staged.isEmpty }
}

/// Where discarded files wait in case they are wanted back: in the folder that Git keeps for the checkout, which neither Git nor anyone who
/// looks at the files of the checkout takes for a part of it. They are only moved, so a worktree on another volume than its repository can’t
/// discard anything.
struct DiscardedFiles {
  static let folderName = "logbook-discarded"
  /// As long as Git keeps what nothing leads to any more.
  static let lifetime: TimeInterval = 14 * 24 * 60 * 60

  let checkout: OwnedDirectory
  let gitDirectory: OwnedDirectory
  /// Of the folder inside `folderName` that one discarding has for itself.
  let name: String

  init(checkout: OwnedDirectory, gitDirectory: OwnedDirectory, name: String) {
    self.checkout = checkout
    self.gitDirectory = gitDirectory
    self.name = name
  }

  /// A new one. It also removes what has waited for too long.
  init(checkout: OwnedDirectory, gitDirectory: OwnedDirectory, startingAt date: Date) {
    let stamp = date.formatted(.iso8601.timeSeparator(.omitted).dateTimeSeparator(.space))
    self.init(checkout: checkout, gitDirectory: gitDirectory, name: "\(stamp) \(UUID().uuidString.prefix(8))")
    guard let folder = try? gitDirectory.child(named: Self.folderName), let names = try? folder.entries() else { return }
    for name in names {
      guard let information = try? folder.information(named: name),
        date.timeIntervalSince(OwnedDirectory.modificationDate(information)) > Self.lifetime
      else { continue }
      try? FileManager.default.removeItem(at: folder.url.appendingPathComponent(name))
    }
  }

  func take(_ path: String) throws {
    let folder = try gitDirectory.makeChild(named: Self.folderName).makeChild(named: name)
    try checkout.moveItem(at: path, to: folder, replacing: false)
  }

  func putBack(_ path: String, replacing: Bool) throws {
    try gitDirectory.child(named: Self.folderName).child(named: name).moveItem(at: path, to: checkout, replacing: replacing)
  }

  /// Puts files back after something failed, and returns what to say about it. One that can’t go back is still in this folder.
  func putBack(_ files: [(path: String, replacing: Bool)], after error: any Error) -> any Error {
    let held = files.filter { file in (try? putBack(file.path, replacing: file.replacing)) == nil }.map(\.path)
    guard let first = held.first else { return error }
    let folder = gitDirectory.url.appendingPathComponent(Self.folderName).appendingPathComponent(name).path
    let what = held.count == 1 ? "\(first) couldn’t be put back. It is" : "\(first) and other files couldn’t be put back. They are"
    return LogbookError.invalid("\(error.localizedDescription) \(what) in \(folder).")
  }

  func remove() {
    guard let folder = try? gitDirectory.child(named: Self.folderName) else { return }
    try? FileManager.default.removeItem(at: folder.url.appendingPathComponent(name))
  }
}
