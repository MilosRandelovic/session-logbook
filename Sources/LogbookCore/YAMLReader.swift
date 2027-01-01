import Foundation

public struct ConfigurationError: LocalizedError, Equatable, Sendable {
  /// Counted from one, as editors show it. Nil when the problem has no line of its own.
  public let line: Int?
  public let message: String

  public init(line: Int?, message: String) {
    self.line = line
    self.message = message
  }

  public var errorDescription: String? { line.map { "Line \($0): \(message)" } ?? message }
}

/// One value in the file, with the place it was written so an edit can change that place alone.
struct YAMLNode {
  struct Entry {
    let key: String
    let value: YAMLNode
    let line: Int
    let endLine: Int
  }

  enum Content {
    case empty
    case scalar(String)
    case sequence([YAMLNode])
    case mapping([Entry])
  }

  let content: Content
  /// Zero-based line of the first token.
  let line: Int
  /// The line after the last one that holds part of this value. Comments and blank lines that follow are outside.
  let endLine: Int
  /// Column of a block's entries, or of its dashes for a sequence.
  let indent: Int
  /// Columns of a value written on one line. Nil for a block.
  let columns: Range<Int>?

  var entries: [Entry] {
    if case .mapping(let entries) = content { return entries }
    return []
  }

  var items: [YAMLNode] {
    if case .sequence(let items) = content { return items }
    return []
  }

  subscript(key: String) -> Entry? { entries.first { $0.key == key } }
}

/// Reads the part of YAML the configuration file uses: block mappings and sequences, one-line lists, plain and quoted text, and comments.
/// Every scalar is text. Anything else YAML allows is refused by line, because reading it differently from another YAML tool would be worse than
/// not reading it.
///
/// It reads Unicode scalars, as YAML defines them. A combining mark at the start of a name makes one character with the space or quote before it.
struct YAMLReader {
  private struct Line {
    let number: Int
    var indent: Int
    let characters: [Unicode.Scalar]

    func text(_ columns: Range<Int>) -> String { String(String.UnicodeScalarView(characters[columns])) }
  }

  private var lines: [Line] = []
  private var position = 0

  static func read(_ text: String) throws -> YAMLNode {
    var reader = YAMLReader()
    try reader.collectLines(text)
    guard let first = reader.lines.first else { return YAMLNode(content: .empty, line: 0, endLine: 0, indent: 0, columns: nil) }
    guard first.indent == 0 else { throw reader.failure(first, "The first entry must start at the left edge.") }
    let node = try reader.block(indent: 0)
    if let rest = reader.current { throw reader.failure(rest, "This line isn’t indented to match the lines above it.") }
    return node
  }

  private var current: Line? { position < lines.count ? lines[position] : nil }

  private func failure(_ line: Line, _ message: String) -> ConfigurationError {
    ConfigurationError(line: line.number + 1, message: message)
  }

  private mutating func collectLines(_ text: String) throws {
    for (number, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      // Swift reads a carriage return and line feed as one character, so a Windows line ending never reaches the split above.
      guard !raw.unicodeScalars.contains("\r") else {
        throw ConfigurationError(line: number + 1, message: "Save the file with Unix line endings.")
      }
      let characters = Array(raw.unicodeScalars)
      guard let indent = characters.firstIndex(where: { $0 != " " }) else { continue }
      guard characters[indent] != "\t" else { throw ConfigurationError(line: number + 1, message: "Indent with spaces, not tabs.") }
      guard characters[indent] != "#" else { continue }
      if indent == 0, raw.hasPrefix("---") || raw.hasPrefix("...") || raw.hasPrefix("%") {
        throw ConfigurationError(line: number + 1, message: "Document markers aren’t supported. Remove this line.")
      }
      lines.append(Line(number: number, indent: indent, characters: characters))
    }
  }

  private func isItem(_ line: Line) -> Bool {
    line.characters[line.indent] == "-" && (line.indent + 1 == line.characters.count || line.characters[line.indent + 1] == " ")
  }

  private mutating func block(indent: Int) throws -> YAMLNode {
    guard let line = current else { preconditionFailure("A block starts on a line that was read.") }
    return try isItem(line) ? sequence(indent: indent) : mapping(indent: indent)
  }

  private mutating func sequence(indent: Int) throws -> YAMLNode {
    var items: [YAMLNode] = []
    var end = position
    let start = lines[position].number
    while let line = current, line.indent == indent, isItem(line) {
      let column = line.characters[(indent + 1)...].firstIndex { $0 != " " }
      if let column, line.characters[column] != "#" {
        var inner = line
        inner.indent = column
        guard !isItem(inner) else { throw failure(line, "A list directly inside a list isn’t supported.") }
        if try key(in: inner) != nil {
          lines[position] = inner
          items.append(try mapping(indent: column))
        } else {
          position += 1
          items.append(try inlineValue(line, from: column))
        }
      } else {
        position += 1
        guard let next = current, next.indent > indent else { throw failure(line, "This list item has no value.") }
        // The item starts at its dash, which is what removing the item has to take away.
        let value = try block(indent: next.indent)
        items.append(
          YAMLNode(content: value.content, line: line.number, endLine: value.endLine, indent: value.indent, columns: value.columns))
      }
      end = position
      if let next = current, next.indent > indent { throw failure(next, "This line isn’t indented to match the lines above it.") }
    }
    if let next = current, next.indent == indent, !isItem(next), indent > 0, items.isEmpty { throw failure(next, "Expected a list item.") }
    return YAMLNode(content: .sequence(items), line: start, endLine: lines[end - 1].number + 1, indent: indent, columns: nil)
  }

  private mutating func mapping(indent: Int) throws -> YAMLNode {
    var entries: [YAMLNode.Entry] = []
    let start = lines[position].number
    while let line = current, line.indent == indent, !isItem(line) {
      guard let (key, afterColon) = try key(in: line) else { throw failure(line, "Expected “name: value”.") }
      guard !entries.contains(where: { $0.key == key }) else { throw failure(line, "“\(key)” is written twice.") }
      position += 1
      let value: YAMLNode
      let column = line.characters[afterColon...].firstIndex { $0 != " " }
      if let column, line.characters[column] != "#" {
        value = try inlineValue(line, from: column)
      } else if let next = current, next.indent > indent || (next.indent == indent && isItem(next)) {
        value = try block(indent: next.indent)
      } else {
        value = YAMLNode(content: .empty, line: line.number, endLine: line.number + 1, indent: indent, columns: afterColon..<afterColon)
      }
      entries.append(YAMLNode.Entry(key: key, value: value, line: line.number, endLine: value.endLine))
      if let next = current, next.indent > indent { throw failure(next, "This line isn’t indented to match the lines above it.") }
    }
    return YAMLNode(content: .mapping(entries), line: start, endLine: entries.last?.endLine ?? start + 1, indent: indent, columns: nil)
  }

  /// The key and the column after its colon, or nil when the line holds a value alone.
  private func key(in line: Line) throws -> (String, Int)? {
    let characters = line.characters
    if characters[line.indent] == "\"" || characters[line.indent] == "'" {
      let (text, end) = try quoted(line, from: line.indent)
      guard end < characters.count, characters[end] == ":", end + 1 == characters.count || characters[end + 1] == " " else { return nil }
      return (text, end + 1)
    }
    // An unquoted list or an unsupported token holds no key, whatever colons are inside it.
    guard !"[{&*!|>%@`".unicodeScalars.contains(characters[line.indent]) else { return nil }
    for index in line.indent..<characters.count {
      if characters[index] == "#", index > line.indent, characters[index - 1] == " " { return nil }
      if characters[index] == ":", index + 1 == characters.count || characters[index + 1] == " " {
        guard index > line.indent else { throw failure(line, "This entry has no name.") }
        return (line.text(line.indent..<index).trimmingCharacters(in: .whitespaces), index + 1)
      }
    }
    return nil
  }

  private func inlineValue(_ line: Line, from column: Int) throws -> YAMLNode {
    let content: YAMLNode.Content
    let end: Int
    if line.characters[column] == "[" {
      (content, end) = try inlineList(line, from: column)
    } else {
      let (text, after) = try scalar(line, from: column, insideList: false)
      (content, end) = (.scalar(text), after)
    }
    try requireNothing(after: end, in: line)
    return YAMLNode(content: content, line: line.number, endLine: line.number + 1, indent: column, columns: column..<end)
  }

  private func requireNothing(after end: Int, in line: Line) throws {
    guard let next = line.characters[end...].firstIndex(where: { $0 != " " }) else { return }
    guard line.characters[next] == "#", next > end else { throw failure(line, "Unexpected text after the value.") }
  }

  private func inlineList(_ line: Line, from start: Int) throws -> (YAMLNode.Content, Int) {
    let characters = line.characters
    var items: [YAMLNode] = []
    var index = start + 1
    func skipSpaces() { while index < characters.count, characters[index] == " " { index += 1 } }
    skipSpaces()
    while index < characters.count {
      if characters[index] == "]" { return (.sequence(items), index + 1) }
      guard characters[index] != "," else { throw failure(line, "This list has an empty item.") }
      guard characters[index] != "[" else { throw failure(line, "A list directly inside a list isn’t supported.") }
      let (text, end) = try scalar(line, from: index, insideList: true)
      items.append(YAMLNode(content: .scalar(text), line: line.number, endLine: line.number + 1, indent: index, columns: index..<end))
      index = end
      skipSpaces()
      guard index < characters.count, characters[index] == "," || characters[index] == "]" else { break }
      if characters[index] == "," { index += 1 }
      skipSpaces()
    }
    throw failure(line, "This list isn’t closed. Write a list on one line as [one, two].")
  }

  private func scalar(_ line: Line, from start: Int, insideList: Bool) throws -> (String, Int) {
    let characters = line.characters
    let first = characters[start]
    if first == "\"" || first == "'" { return try quoted(line, from: start) }
    let unsupported: [Unicode.Scalar: String] = [
      "{": "Write these settings on their own lines instead of in braces.", "&": "Anchors aren’t supported.",
      "*": "Aliases aren’t supported.", "!": "Tags aren’t supported.", "|": "Text over several lines isn’t supported.",
      ">": "Text over several lines isn’t supported.",
    ]
    if let message = unsupported[first] { throw failure(line, message) }
    guard !"%@`]}".unicodeScalars.contains(first),
      !("-?:".unicodeScalars.contains(first) && (start + 1 == characters.count || characters[start + 1] == " "))
    else { throw failure(line, "Put quotes around this value.") }
    var end = start
    for index in start..<characters.count {
      let character = characters[index]
      if character == "#", characters[index - 1] == " " { break }
      if insideList, character == "," || character == "]" { break }
      guard character != "\t" else { throw failure(line, "Remove the tab from this value, or put quotes around it.") }
      if insideList, "[{}".unicodeScalars.contains(character) { throw failure(line, "Put quotes around this value.") }
      if character == ":", index + 1 == characters.count || characters[index + 1] == " " {
        throw failure(line, "Put quotes around a value that contains a colon and a space.")
      }
      if character != " " { end = index + 1 }
    }
    let text = line.text(start..<end)
    guard text != "~", text != "null" else { throw failure(line, "This entry has no value. Remove it, or put quotes around the text.") }
    return (text, end)
  }

  private func quoted(_ line: Line, from start: Int) throws -> (String, Int) {
    let characters = line.characters
    let quote = characters[start]
    var text = String.UnicodeScalarView()
    var index = start + 1
    while index < characters.count {
      let character = characters[index]
      if character == quote {
        guard quote == "'", index + 1 < characters.count, characters[index + 1] == "'" else { return (String(text), index + 1) }
        index += 1
      } else if character == "\\", quote == "\"" {
        index += 1
        let escapes: [Unicode.Scalar: Unicode.Scalar] = ["\\": "\\", "\"": "\"", "n": "\n", "t": "\t"]
        guard index < characters.count, let escaped = escapes[characters[index]] else {
          throw failure(line, "This escape isn’t supported. Use \\\\, \\\", \\n or \\t.")
        }
        text.append(escaped)
        index += 1
        continue
      }
      text.append(characters[index])
      index += 1
    }
    throw failure(line, "This quote isn’t closed.")
  }
}

enum YAMLWriter {
  /// The text as YAML, quoted only where a YAML reader would otherwise see something else.
  static func scalar(_ text: String, insideList: Bool = false) -> String {
    isPlain(text, insideList: insideList) ? text : "\"" + escaped(text) + "\""
  }

  static func list(_ items: [String]) -> String { "[" + items.map { scalar($0, insideList: true) }.joined(separator: ", ") + "]" }

  private static func escaped(_ text: String) -> String {
    let escapes: [Unicode.Scalar: String] = ["\\": "\\\\", "\"": "\\\"", "\n": "\\n", "\t": "\\t"]
    return text.unicodeScalars.reduce(into: "") { $0.unicodeScalars.append(contentsOf: (escapes[$1] ?? String($1)).unicodeScalars) }
  }

  private static func isPlain(_ text: String, insideList: Bool) -> Bool {
    let scalars = text.unicodeScalars
    guard let first = scalars.first, let last = scalars.last, first != " ", last != " ", last != ":",
      !"-?:,[]{}#&*!|>'\"%@`".unicodeScalars.contains(first),
      !zip(scalars, scalars.dropFirst()).contains(where: { $0 == (":", " ") || $0 == (" ", "#") }),
      !scalars.contains(where: { CharacterSet.newlines.contains($0) || $0 == "\t" }), Double(text) == nil
    else { return false }
    if insideList, scalars.contains(where: { ",[]{}".unicodeScalars.contains($0) }) { return false }
    return !["true", "false", "null", "yes", "no", "on", "off", "~"].contains(text.lowercased())
  }
}
