import Foundation

public enum ConfigurationEdit: Equatable, Sendable {
  public enum WorkspaceSetting: Equatable, Sendable {
    case name(String)
    case root(String)
    case remote(String?)
    case worktrees(String?)
    case protectedBranches([String])
  }

  public enum RepositorySetting: Equatable, Sendable {
    case remote(LogbookConfiguration.Remote?)
    case protectedBranches([String]?)
    case checks([String])
  }

  case addWorkspace(LogbookConfiguration.Workspace)
  case removeWorkspace(String)
  /// The position counts the other workspaces only.
  case moveWorkspace(String, to: Int)
  case setWorkspace(String, WorkspaceSetting)
  case addRepositories([String], to: String)
  case removeRepository(String, from: String)
  case moveRepository(String, from: String, to: String)
  case renameRepository(String, in: String, to: String)
  case setRepository(String, in: String, RepositorySetting)
}

extension LogbookConfiguration {
  /// What the configuration must say after an edit. The edited text is read back and compared with this before it is saved.
  func applying(_ edit: ConfigurationEdit) throws -> LogbookConfiguration {
    var result = self
    func index(_ name: String) throws -> Int {
      guard let index = workspaces.firstIndex(where: { $0.name == name }) else {
        throw ConfigurationError(line: nil, message: "The workspace “\(name)” is no longer in the configuration.")
      }
      return index
    }
    func repositoryIndex(_ name: String, in workspace: Int) throws -> Int {
      guard let index = workspaces[workspace].repositories.firstIndex(where: { $0.name == name }) else {
        throw ConfigurationError(line: nil, message: "“\(name)” is no longer in the workspace “\(workspaces[workspace].name)”.")
      }
      return index
    }
    switch edit {
    case .addWorkspace(let workspace): result.workspaces.append(workspace)
    case .removeWorkspace(let name): result.workspaces.remove(at: try index(name))
    case .moveWorkspace(let name, let position):
      let workspace = result.workspaces.remove(at: try index(name))
      result.workspaces.insert(workspace, at: min(max(position, 0), result.workspaces.count))
    case .setWorkspace(let name, let setting):
      let index = try index(name)
      switch setting {
      case .name(let value): result.workspaces[index].name = value
      case .root(let value): result.workspaces[index].root = value
      case .remote(let value): result.workspaces[index].remote = value
      case .worktrees(let value): result.workspaces[index].worktrees = value
      case .protectedBranches(let value): result.workspaces[index].protectedBranches = value
      }
    case .addRepositories(let names, let workspace):
      result.workspaces[try index(workspace)].repositories += names.map { Repository(name: $0) }
    case .removeRepository(let name, let workspace):
      let index = try index(workspace)
      result.workspaces[index].repositories.remove(at: try repositoryIndex(name, in: index))
    case .moveRepository(let name, let source, let destination):
      let (from, to) = (try index(source), try index(destination))
      result.workspaces[to].repositories.append(result.workspaces[from].repositories.remove(at: try repositoryIndex(name, in: from)))
    case .renameRepository(let name, let workspace, let newName):
      let index = try index(workspace)
      result.workspaces[index].repositories[try repositoryIndex(name, in: index)].name = newName
    case .setRepository(let name, let workspace, let setting):
      let index = try index(workspace)
      let repository = try repositoryIndex(name, in: index)
      switch setting {
      case .remote(let value): result.workspaces[index].repositories[repository].remote = value
      case .protectedBranches(let value): result.workspaces[index].repositories[repository].protectedBranches = value
      case .checks(let value): result.workspaces[index].repositories[repository].checks = value
      }
    }
    return result
  }

  static let emptyText = "version: 1\n\nworkspaces:\n"

  /// Changes only the lines the edit is about, so comments, order and spacing elsewhere in the file stay as the user wrote them.
  static func editing(_ text: String, with edit: ConfigurationEdit) throws -> (text: String, configuration: LogbookConfiguration) {
    let current = try LogbookConfiguration(text: text)
    let expected = try current.applying(edit)
    let comments = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
    var editor = ConfigurationTextEditor(text: try isBlank(text) ? comments + emptyText : text)
    try editor.apply(edit, configuration: current)
    let result = editor.text
    let written = try LogbookConfiguration(text: result)
    guard written == expected else {
      throw ConfigurationError(line: nil, message: "Logbook couldn’t make this change without rewriting the file. Use Edit as Code.")
    }
    return (result, written)
  }

  /// True for a file that holds at most comments.
  static func isBlank(_ text: String) throws -> Bool {
    if case .empty = try YAMLReader.read(text).content { return true }
    return false
  }
}

private struct ConfigurationTextEditor {
  private enum Value {
    case text(String)
    case list([String])

    var written: String {
      switch self {
      case .text(let text): YAMLWriter.scalar(text)
      case .list(let items): YAMLWriter.list(items)
      }
    }
  }

  private var lines: [String]

  init(text: String) { lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }

  var text: String { lines.joined(separator: "\n") }

  /// Positions go stale with every change, so each step reads the lines as they are now.
  private func document() throws -> YAMLNode { try YAMLReader.read(text) }

  private func workspaceNode(_ index: Int) throws -> YAMLNode {
    guard let items = try document()["workspaces"]?.value.items, items.indices.contains(index) else {
      throw ConfigurationError(line: nil, message: "The workspace is no longer in the configuration.")
    }
    return items[index]
  }

  mutating func apply(_ edit: ConfigurationEdit, configuration: LogbookConfiguration) throws {
    func index(_ name: String) -> Int { configuration.workspaces.firstIndex { $0.name == name } ?? -1 }
    func repositoryIndex(_ name: String, in workspace: Int) -> Int {
      configuration.workspaces[workspace].repositories.firstIndex { $0.name == name } ?? -1
    }
    switch edit {
    case .addWorkspace(let workspace): try append(block(workspace), to: "workspaces") { try $0.document() }
    case .removeWorkspace(let name): _ = take(try workspaceNode(index(name)))
    case .moveWorkspace(let name, let position):
      let moved = take(try workspaceNode(index(name)))
      let others = try document()["workspaces"]?.value.items ?? []
      if position < others.count {
        lines.insert(contentsOf: moved, at: start(of: others[max(position, 0)]))
      } else {
        lines.insert(contentsOf: moved, at: others.last.map(end) ?? lines.count)
      }
    case .setWorkspace(let name, let setting):
      let index = index(name)
      switch setting {
      case .name(let value): try set("name", .text(value)) { try $0.workspaceNode(index) }
      case .root(let value): try set("root", .text(value)) { try $0.workspaceNode(index) }
      case .remote(let value): try setDefault("remote", value.map { .text($0) }, workspace: index)
      case .worktrees(let value): try setDefault("worktrees", value.map { .text($0) }, workspace: index)
      case .protectedBranches(let value): try setDefault("protected", value.isEmpty ? nil : .list(value), workspace: index)
      }
    case .addRepositories(let names, let workspace):
      let index = index(workspace)
      try append(names.map { "- " + YAMLWriter.scalar($0) }, to: "repositories") { try $0.workspaceNode(index) }
    case .removeRepository(let name, let workspace):
      let index = index(workspace)
      try useBlockList("repositories") { try $0.workspaceNode(index) }
      _ = take(try repositoryNode(repositoryIndex(name, in: index), workspace: index))
    case .moveRepository(let name, let source, let destination):
      let (from, to) = (index(source), index(destination))
      try useBlockList("repositories") { try $0.workspaceNode(from) }
      let node = try repositoryNode(repositoryIndex(name, in: from), workspace: from)
      let indent = try dashIndent("repositories") { try $0.workspaceNode(from) }
      let moved = take(node).map { String($0.dropFirst(min(indent, $0.prefix { $0 == " " }.count))) }
      try append(moved, to: "repositories") { try $0.workspaceNode(to) }
    case .renameRepository(let name, let workspace, let newName):
      let index = index(workspace)
      let repository = repositoryIndex(name, in: index)
      try useBlockList("repositories") { try $0.workspaceNode(index) }
      let node = try repositoryNode(repository, workspace: index)
      if case .scalar = node.content, let columns = node.columns {
        replace(columns, on: node.line, with: YAMLWriter.scalar(newName))
      } else {
        try set("name", .text(newName)) { try $0.repositoryNode(repository, workspace: index) }
      }
    case .setRepository(let name, let workspace, let setting):
      let index = index(workspace)
      let repository = repositoryIndex(name, in: index)
      let key: String
      let value: Value?
      switch setting {
      case .remote(let remote):
        key = "remote"
        value = remote.map { if case .address(let address) = $0 { .text(address) } else { .text(LogbookConfiguration.noRemote) } }
      case .protectedBranches(let branches): (key, value) = ("protected", branches.map { .list($0) })
      case .checks(let checks): (key, value) = ("checks", checks.isEmpty ? nil : .list(checks))
      }
      try useBlockList("repositories") { try $0.workspaceNode(index) }
      let node = try repositoryNode(repository, workspace: index)
      if case .scalar = node.content {
        guard value != nil else { return }
        replace(node.indent..<node.indent, on: node.line, with: "name: ")
      }
      try set(key, value) { try $0.repositoryNode(repository, workspace: index) }
    }
  }

  private func repositoryNode(_ index: Int, workspace: Int) throws -> YAMLNode {
    guard let items = try workspaceNode(workspace)["repositories"]?.value.items, items.indices.contains(index) else {
      throw ConfigurationError(line: nil, message: "The repository is no longer in the configuration.")
    }
    return items[index]
  }

  private func block(_ workspace: LogbookConfiguration.Workspace) -> [String] {
    var result = ["- name: " + YAMLWriter.scalar(workspace.name), "  root: " + YAMLWriter.scalar(workspace.root)]
    let defaults = [
      workspace.remote.map { "remote: " + YAMLWriter.scalar($0) }, workspace.worktrees.map { "worktrees: " + YAMLWriter.scalar($0) },
      workspace.protectedBranches.isEmpty ? nil : "protected: " + YAMLWriter.list(workspace.protectedBranches),
    ].compactMap { $0 }
    if !defaults.isEmpty { result += ["  defaults:"] + defaults.map { "    " + $0 } }
    result.append("  repositories:")
    result += workspace.repositories.map { "    - " + YAMLWriter.scalar($0.name) }
    return result
  }

  private mutating func setDefault(_ key: String, _ value: Value?, workspace: Int) throws {
    let node = try workspaceNode(workspace)
    if node["defaults"]?.value.entries.isEmpty == false {
      try set(key, value) { editor in
        guard let defaults = try editor.workspaceNode(workspace)["defaults"] else {
          throw ConfigurationError(line: nil, message: "The workspace’s defaults are no longer in the configuration.")
        }
        return defaults.value
      }
      // A block left without settings goes too, unless it still holds a comment.
      let edited = try workspaceNode(workspace)
      if let emptied = edited["defaults"], case .empty = emptied.value.content,
        commentEnd(after: emptied.endLine, deeperThan: edited.indent) == emptied.endLine
      {
        remove(emptied, from: edited)
      }
      return
    }
    guard let value else { return }
    let line = String(repeating: " ", count: node.indent + 2) + key + ": " + value.written
    if let defaults = node["defaults"] {
      lines.insert(line, at: defaults.endLine)
    } else {
      let after = (node["root"] ?? node["name"])?.endLine ?? node.endLine
      lines.insert(contentsOf: [String(repeating: " ", count: node.indent) + "defaults:", line], at: after)
    }
  }

  private mutating func set(_ key: String, _ value: Value?, in mapping: (Self) throws -> YAMLNode) throws {
    let node = try mapping(self)
    guard let entry = node[key] else {
      guard let value else { return }
      lines.insert(String(repeating: " ", count: node.indent) + key + ": " + value.written, at: node.endLine)
      return
    }
    guard let value else {
      remove(entry, from: node)
      return
    }
    if let columns = entry.value.columns {
      replace(columns, on: entry.value.line, with: columns.isEmpty ? " " + value.written : value.written)
      return
    }
    guard case .list(let items) = value else { throw ConfigurationError(line: entry.line + 1, message: "“\(key)” needs one value.") }
    // Items that stay keep their lines and comments. When only some were taken away the others don't move, and otherwise the list is changed in
    // place from the top. Lines are added and removed from the bottom, so the positions above them stay right.
    var existing = entry.value.items
    let texts = existing.map { node -> String? in if case .scalar(let text) = node.content { text } else { nil } }
    let isShortened = items.count < existing.count && items == texts.compactMap { $0 }.filter(items.contains)
    if items.count > existing.count {
      let indent = String(repeating: " ", count: entry.value.indent)
      lines.insert(contentsOf: items[existing.count...].map { indent + "- " + YAMLWriter.scalar($0) }, at: entry.value.endLine)
    }
    let surplus =
      isShortened ? existing.indices.filter { !items.contains(texts[$0] ?? "") } : Array(existing.indices.dropFirst(items.count))
    for index in surplus.reversed() {
      lines.removeSubrange(existing[index].line..<existing[index].endLine)
      existing.remove(at: index)
    }
    // Written right after the key, because the line can end in a comment.
    if items.isEmpty, let name = lines[entry.line].range(of: key + ":") { lines[entry.line].insert(contentsOf: " []", at: name.upperBound) }
    guard !isShortened else { return }
    for (node, item) in zip(existing, items) where node.columns != nil {
      if case .scalar(item) = node.content { continue }
      replace(node.columns ?? 0..<0, on: node.line, with: YAMLWriter.scalar(item))
    }
  }

  private mutating func replace(_ columns: Range<Int>, on line: Int, with text: String) {
    var characters = Array(lines[line].unicodeScalars)
    characters.replaceSubrange(columns, with: text.unicodeScalars)
    lines[line] = String(String.UnicodeScalarView(characters))
  }

  private func dashIndent(_ key: String, in mapping: (Self) throws -> YAMLNode) throws -> Int {
    let node = try mapping(self)
    guard let value = node[key]?.value, value.columns == nil else { return node.indent + 2 }
    return value.indent
  }

  private mutating func append(_ block: [String], to key: String, in mapping: (Self) throws -> YAMLNode) throws {
    try useBlockList(key, in: mapping)
    let node = try mapping(self)
    let indent = String(repeating: " ", count: try dashIndent(key, in: mapping))
    let written = block.map { $0.isEmpty ? $0 : indent + $0 }
    if let entry = node[key] {
      lines.insert(contentsOf: written, at: entry.value.items.last.map(end) ?? entry.endLine)
    } else {
      lines.insert(contentsOf: [String(repeating: " ", count: node.indent) + key + ":"] + written, at: node.endLine)
    }
  }

  /// A list written as [one, two] has no line per item to change, so it is spread over lines first.
  private mutating func useBlockList(_ key: String, in mapping: (Self) throws -> YAMLNode) throws {
    let node = try mapping(self)
    guard let entry = node[key], let columns = entry.value.columns, !columns.isEmpty else { return }
    let items = entry.value.items.compactMap { item -> String? in if case .scalar(let text) = item.content { text } else { nil } }
    replace(columns.lowerBound - 1..<columns.upperBound, on: entry.line, with: "")
    lines[entry.line] = lines[entry.line].trimmingTrailingSpaces
    let indent = String(repeating: " ", count: node.indent + 2)
    lines.insert(contentsOf: items.map { indent + "- " + YAMLWriter.scalar($0) }, at: entry.endLine)
  }

  private func indent(_ line: Int) -> Int { lines[line].unicodeScalars.prefix { $0 == " " }.count }
  private func isComment(_ line: Int) -> Bool { lines[line].unicodeScalars.first { $0 != " " } == "#" }

  /// Comment lines directly above an item describe it, so they move and leave with it. One indented deeper than the item’s dash belongs to the
  /// item before it.
  private func start(of item: YAMLNode) -> Int {
    var start = item.line
    while start > 0, isComment(start - 1), indent(start - 1) <= indent(item.line) { start -= 1 }
    return start
  }

  /// The line after an item and the comments below it that are indented deeper than its dash, such as a setting that was commented out.
  private func end(of item: YAMLNode) -> Int { commentEnd(after: item.endLine, deeperThan: indent(item.line)) }

  private func commentEnd(after firstLine: Int, deeperThan column: Int) -> Int {
    var end = firstLine
    for line in firstLine..<max(firstLine, lines.count) {
      if isComment(line), indent(line) > column { end = line + 1 } else if lines[line].contains(where: { $0 != " " }) { break }
    }
    return end
  }

  private mutating func take(_ item: YAMLNode) -> [String] {
    let range = start(of: item)..<end(of: item)
    let taken = Array(lines[range])
    lines.removeSubrange(range)
    return taken
  }

  /// Takes a setting away and leaves the comments that have a line of their own.
  private mutating func remove(_ entry: YAMLNode.Entry, from mapping: YAMLNode) {
    // The first entry of a list item shares its line with the dash, which the next entry then has to carry. Comments between the two are then
    // above the item, so they line up with its dash.
    let dash = lines[entry.line].prefix(mapping.indent)
    if dash.contains("-"), let next = mapping.entries.first(where: { $0.line > entry.line }) {
      lines[next.line] = String(dash) + lines[next.line].dropFirst(mapping.indent)
      for line in entry.line + 1..<next.line where isComment(line) {
        lines[line] = String(dash.prefix { $0 == " " }) + lines[line].drop { $0 == " " }
      }
    }
    for line in (entry.line..<entry.endLine).reversed() where !isComment(line) { lines.remove(at: line) }
  }
}

private extension String { var trimmingTrailingSpaces: String { String(reversed().drop { $0 == " " }.reversed()) } }
