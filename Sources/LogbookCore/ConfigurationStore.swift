import Foundation

/// The configuration file on disk. The app and every server process read the same one, and only the app writes it.
public final class ConfigurationStore: Sendable {
  public struct Document: Equatable, Sendable {
    public let text: String
    public let configuration: LogbookConfiguration
  }

  public let fileURL: URL
  // Held from reading the file to replacing it, so two changes made at once in this process follow each other.
  private let writing = NSLock()

  public init(fileURL: URL) { self.fileURL = fileURL }

  /// Nil when there is no file, which leaves whatever was last loaded in use.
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
  public func synchronize(_ store: LogbookStore) throws {
    guard let document = try read() else { return }
    try store.apply(document.configuration)
  }

  /// The document the edit was made against is compared with the file first, so a change made elsewhere in the meantime is never overwritten.
  public func edit(_ edit: ConfigurationEdit, of document: Document?) throws -> Document {
    try writing.withLock { try writeEdit(edit, of: document) }
  }

  /// Makes the changes that `edits` works out from the file as it is now.
  public func update(_ edits: (_ configuration: LogbookConfiguration) throws -> [ConfigurationEdit]) throws {
    try writing.withLock {
      var document = try read()
      for edit in try edits(document?.configuration ?? LogbookConfiguration()) { document = try writeEdit(edit, of: document) }
    }
  }

  private func writeEdit(_ edit: ConfigurationEdit, of document: Document?) throws -> Document {
    let edited = try LogbookConfiguration.editing(document?.text ?? "", with: edit)
    try write(edited.text, replacing: document?.text)
    return Document(text: edited.text, configuration: edited.configuration)
  }

  public func save(_ text: String, replacing previous: String?) throws -> Document {
    let configuration = try LogbookConfiguration(text: text)
    try writing.withLock { try write(text, replacing: previous) }
    return Document(text: text, configuration: configuration)
  }

  private func write(_ text: String, replacing previous: String?) throws {
    guard try readText() == previous else {
      throw ConfigurationError(
        line: nil, message: "The configuration file was changed elsewhere. Logbook has loaded it again; make your change once more.")
    }
    // The file can be a link into a dotfiles repository. Replacing the link would cut that repository off from later changes.
    let destination = fileURL.resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: destination, options: .atomic)
  }
}
