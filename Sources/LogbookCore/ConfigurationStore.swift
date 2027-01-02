import Foundation

public extension ConfigurationError {
  static let fileChanged = ConfigurationError(
    line: nil, message: "The configuration file changed before this was saved. Logbook has loaded it again; make your change once more.")

  static func sameFolder(_ workspace: String) -> ConfigurationError {
    ConfigurationError(line: nil, message: "“\(workspace)” uses the same folder as another workspace.")
  }
}

/// The configuration file on disk. The app and every server process read the same one. Only the app writes it by convention, and the user may
/// edit it too.
public final class ConfigurationStore: Sendable {
  public struct Document: Equatable, Sendable {
    public let text: String
    public let configuration: LogbookConfiguration
  }

  public let fileURL: URL
  // Held while a save checks that the file still holds the text the change was made to, and then replaces it, so that changes made through one
  // `ConfigurationStore` never overwrite each other unnoticed. Nothing stops another program from writing between the comparison and the
  // replacement. Never held while waiting for the `LogbookStore`, which `testAChangeMadeWhileAnotherIsCheckedIsKept` checks.
  private let writing = NSLock()

  public init(fileURL: URL) { self.fileURL = fileURL }

  /// Nil when there is no file.
  public func read() throws -> Document? {
    guard let text = try readText() else { return nil }
    return Document(text: text, configuration: try LogbookConfiguration(text: text))
  }

  public func readText() throws -> String? {
    do {
      let data = try Data(contentsOf: fileURL)
      guard let text = String(data: data, encoding: .utf8) else {
        throw ConfigurationError(line: nil, message: "The configuration file isn’t UTF-8 text.")
      }
      return text
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
  }

  /// Makes the store hold what the file says. A file that can’t be read or understood throws, and the store keeps the workspaces it loaded before.
  ///
  /// The store is compared with the file each time. Remembering which file was last loaded would miss another process that read the file just
  /// before a change and stored the older workspaces just after it.
  ///
  /// Returns what the file says, or nil when there is none.
  @discardableResult public func synchronize(_ store: LogbookStore) throws -> LogbookConfiguration? { try synchronize(store, budget: nil) }

  @discardableResult func synchronize(_ store: LogbookStore, budget: ObservationBudget?) throws -> LogbookConfiguration? {
    let configuration = try document(for: store, budget: budget)?.configuration
    if let configuration { try store.apply(configuration, budget: budget) }
    return configuration
  }

  /// Nil when there is no file and nothing was loaded before. A missing or blank file while the store has workspaces throws instead: it is more
  /// likely a file that went away than a wish to remove them all, a scan without its list of repositories would look at nothing and still seem
  /// complete, and a change made without it would start a new file that holds nothing else.
  private func document(for store: LogbookStore, budget: ObservationBudget? = nil) throws -> Document? {
    let document = try read()
    if try isUnexpectedlyBlank(document?.text, for: store, budget: budget) {
      let path = (fileURL.path as NSString).abbreviatingWithTildeInPath
      throw ConfigurationError(
        line: nil, message: "There is no configuration in \(path). Restore the file, or add your workspaces again in Settings.")
    }
    return document
  }

  /// True for a missing or blank file while the store has workspaces. `checkApplying` doesn’t catch it, because an empty list of workspaces is
  /// how the user removes them all.
  private func isUnexpectedlyBlank(_ text: String?, for store: LogbookStore, budget: ObservationBudget? = nil) throws -> Bool {
    if let text, try !LogbookConfiguration.isBlank(text) { return false }
    return try !store.listWorkspaces(budget: budget).isEmpty
  }

  /// Throws without writing when the file no longer holds the document the edit was made to, or when `store` could not load the result.
  ///
  /// Unlike `update`, this accepts a missing or blank file while the store has workspaces. Adding them again in Settings is how the user replaces
  /// a file that went away.
  public func edit(_ edit: ConfigurationEdit, of document: Document?, for store: LogbookStore) throws -> Document {
    let edited = try LogbookConfiguration.editing(document?.text ?? "", with: edit)
    try store.checkApplying(edited.configuration)
    guard try replace(document?.text, with: edited.text) else { throw ConfigurationError.fileChanged }
    return Document(text: edited.text, configuration: edited.configuration)
  }

  /// Makes all the changes that `edits` works out from the file as it is now, or none of them. Like loading, it refuses a file that went away,
  /// and like `edit` it refuses a result that `store` could not load. `edits` is called again when the file changed during that check.
  public func update(for store: LogbookStore, _ edits: (_ configuration: LogbookConfiguration) throws -> [ConfigurationEdit]) throws {
    while true {
      let document = try document(for: store)
      var edited = (text: document?.text ?? "", configuration: document?.configuration ?? LogbookConfiguration())
      let edits = try edits(edited.configuration)
      guard !edits.isEmpty else { return }
      for edit in edits { edited = try LogbookConfiguration.editing(edited.text, with: edit) }
      try store.checkApplying(edited.configuration)
      if try replace(document?.text, with: edited.text) { return }
      try Task.checkCancellation()
    }
  }

  /// Saves text typed by the user. Throws without writing when the file no longer holds `previous`, or when `store` could not load the text.
  public func save(_ text: String, replacing previous: String?, for store: LogbookStore) throws -> Document {
    let configuration = try LogbookConfiguration(text: text)
    if try isUnexpectedlyBlank(text, for: store) {
      throw ConfigurationError(
        line: nil, message: "A blank file doesn’t remove your workspaces. To remove them all, leave an empty “workspaces” list.")
    }
    try store.checkApplying(configuration)
    guard try replace(previous, with: text) else { throw ConfigurationError.fileChanged }
    return Document(text: text, configuration: configuration)
  }

  /// False leaves the file alone, because it doesn’t hold `previous` any more.
  private func replace(_ previous: String?, with text: String) throws -> Bool {
    try writing.withLock {
      guard try readText() == previous else { return false }
      // The file can be a link into a dotfiles repository. Replacing the link would cut that repository off from later changes.
      let destination = fileURL.resolvingSymlinksInPath()
      if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path) {
        let path = (fileURL.path as NSString).abbreviatingWithTildeInPath
        throw ConfigurationError(
          line: nil, message: "\(path) is a link to \(target), which isn’t there. Restore that file, or remove the link.")
      }
      try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: destination, options: .atomic)
      return true
    }
  }
}
