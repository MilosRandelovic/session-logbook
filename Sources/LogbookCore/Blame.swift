import Foundation

/// Which commit each line of a file comes from.
public struct Blame: Equatable, Sendable {
  public struct Origin: Identifiable, Equatable, Sendable {
    /// The commit, or nil for lines that aren’t committed yet.
    public let commit: String?
    public let subject: String
    public let author: String
    public let authoredAt: Date
    /// The file before that commit. Nil when the commit added it.
    public let previous: FileVersion?
    public var id: String { commit ?? "" }

    public init(commit: String?, subject: String, author: String, authoredAt: Date, previous: FileVersion?) {
      self.commit = commit
      self.subject = subject
      self.author = author
      self.authoredAt = authoredAt
      self.previous = previous
    }
  }

  /// Lines that follow each other and come from the same commit.
  public struct Section: Identifiable, Equatable, Sendable {
    public let origin: Origin
    /// Counted from 1.
    public let firstLine: Int
    public let lines: [String]
    public var id: Int { firstLine }

    public init(origin: Origin, firstLine: Int, lines: [String]) {
      self.origin = origin
      self.firstLine = firstLine
      self.lines = lines
    }
  }

  public let sections: [Section]

  public init(sections: [Section]) { self.sections = sections }
}

/// A file in a commit, or in the folder when there is none.
public struct FileVersion: Hashable, Sendable {
  public let path: String
  public let commit: String?

  public init(path: String, commit: String? = nil) {
    self.path = path
    self.commit = commit
  }
}

public enum BlameResult: Equatable, Sendable {
  case text(Blame)
  case binary
  /// More than the window can show usefully.
  case tooLarge
}

extension RepositoryReader {
  public func blame(_ file: FileVersion, at path: String, in workspaces: [WorkspaceRoot]) throws -> BlameResult {
    if let commit = file.commit { try validate(commit) }
    return try read(path, in: workspaces) { directory in
      do {
        let output = try git(
          ["blame", "--porcelain", "--no-textconv", "--encoding=UTF-8"] + [file.commit].compactMap { $0 } + ["--", file.path], at: directory
        )
        return output.contains(0) ? .binary : .text(try BlameParser.blame(output))
      } catch SubprocessError.outputLimit { return .tooLarge }
    }
  }
}

enum BlameParser {
  /// The output of `git blame --porcelain`: for each line of the file its commit, what there is to say about a commit when it is named for the
  /// first time, and the line after a tab.
  static func blame(_ output: Data) throws -> Blame {
    var origins: [String: Blame.Origin] = [:]
    var sections: [(origin: String, firstLine: Int, lines: [String])] = []
    var (current, number, details): (String, Int, [String: String]) = ("", 0, [:])
    for record in output.split(separator: UInt8(ascii: "\n")) {
      let line = String(decoding: record, as: UTF8.self)
      if record.first == UInt8(ascii: "\t") {
        guard !current.isEmpty else { throw unreadable }
        if origins[current] == nil { origins[current] = try origin(current, details) }
        let text = String(line.hasSuffix("\r") ? line.dropFirst().dropLast() : line.dropFirst())
        if sections.last?.origin == current {
          sections[sections.count - 1].lines.append(text)
        } else {
          sections.append((current, number, [text]))
        }
        (current, details) = ("", [:])
      } else if current.isEmpty {
        let fields = line.split(separator: " ")
        guard fields.count >= 3, RepositoryContentsParser.isHash(String(fields[0])), let position = Int(fields[2]) else { throw unreadable }
        (current, number) = (String(fields[0]), position)
      } else {
        let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        details[String(fields[0])] = fields.count == 2 ? String(fields[1]) : ""
      }
    }
    return Blame(
      sections: try sections.map { section in
        guard let origin = origins[section.origin] else { throw unreadable }
        return Blame.Section(origin: origin, firstLine: section.firstLine, lines: section.lines)
      })
  }

  private static func origin(_ hash: String, _ details: [String: String]) throws -> Blame.Origin {
    guard let author = details["author"], let time = details["author-time"].flatMap(TimeInterval.init) else { throw unreadable }
    let previous = try details["previous"].map { text in
      let fields = text.split(separator: " ", maxSplits: 1).map(String.init)
      guard fields.count == 2, RepositoryContentsParser.isHash(fields[0]) else { throw unreadable }
      return FileVersion(path: unquoted(fields[1]), commit: fields[0])
    }
    let isCommitted = hash.contains { $0 != "0" }
    return Blame.Origin(
      commit: isCommitted ? hash : nil, subject: details["summary"] ?? "", author: author, authoredAt: Date(timeIntervalSince1970: time),
      previous: previous)
  }

  /// Git puts a path with unusual characters in quotation marks, and writes these characters as in C.
  static func unquoted(_ path: String) -> String {
    guard path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") else { return path }
    let escapes: [UInt8: UInt8] = [
      UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10, UInt8(ascii: "v"): 11, UInt8(ascii: "f"): 12,
      UInt8(ascii: "r"): 13,
    ]
    var rest = path.utf8.dropFirst().dropLast()
    var bytes: [UInt8] = []
    while let byte = rest.popFirst() {
      guard byte == UInt8(ascii: "\\"), let next = rest.popFirst() else {
        bytes.append(byte)
        continue
      }
      let digits = [next] + rest.prefix(2)
      if digits.count == 3, let value = UInt8(String(decoding: digits, as: UTF8.self), radix: 8) {
        bytes.append(value)
        rest = rest.dropFirst(2)
      } else {
        bytes.append(escapes[next] ?? next)
      }
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  private static var unreadable: any Error { RepositoryContentsParser.unreadable("blame") }
}
