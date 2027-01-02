import Foundation

/// The workspaces and repositories the user wrote down, before any of it is looked up on this Mac.
public struct LogbookConfiguration: Equatable, Sendable {
  public enum Remote: Equatable, Sendable {
    case noRemote
    case address(String)
  }

  public struct Repository: Equatable, Sendable, Identifiable {
    /// The folder below the workspace’s root, which is also the name shown.
    public var name: String
    public var remote: Remote?
    public var protectedBranches: [String]?
    public var checks: [String]
    public var id: String { name }

    public init(name: String, remote: Remote? = nil, protectedBranches: [String]? = nil, checks: [String] = []) {
      self.name = name
      self.remote = remote
      self.protectedBranches = protectedBranches
      self.checks = checks
    }
  }

  public struct Workspace: Equatable, Sendable, Identifiable {
    public var name: String
    /// As written, which can start with `~`.
    public var root: String
    /// An address with `{name}` where the repository’s name goes.
    public var remote: String?
    public var worktrees: String?
    public var protectedBranches: [String]
    public var repositories: [Repository]
    public var id: String { name }

    public init(
      name: String, root: String, remote: String? = nil, worktrees: String? = nil, protectedBranches: [String] = [],
      repositories: [Repository] = []
    ) {
      self.name = name
      self.root = root
      self.remote = remote
      self.worktrees = worktrees
      self.protectedBranches = protectedBranches
      self.repositories = repositories
    }

    public func remote(for repository: Repository) -> String? {
      if case .address(let address)? = decision(on: repository)?.remote { address } else { nil }
    }

    fileprivate func decision(on repository: Repository) -> RemoteDecision? {
      repository.remote.map { RemoteDecision(remote: $0, isForWorkspace: false) }
        ?? remote.map {
          RemoteDecision(remote: .address($0.replacingOccurrences(of: Self.namePlaceholder, with: repository.name)), isForWorkspace: true)
        }
    }

    public static let namePlaceholder = "{name}"
  }

  /// Which remote a repository should have.
  public struct RemoteDecision: Equatable, Sendable {
    public let remote: Remote
    /// It follows from what the workspace says for all its repositories.
    public let isForWorkspace: Bool

    public init(remote: Remote, isForWorkspace: Bool) {
      self.remote = remote
      self.isForWorkspace = isForWorkspace
    }
  }

  public var workspaces: [Workspace]

  public init(workspaces: [Workspace] = []) { self.workspaces = workspaces }

  /// The folder for new worktrees when the configuration doesn’t name one.
  public static let defaultWorktrees = ".worktrees"

  /// What applies to one repository, with what its workspace says for all.
  public struct Settings: Equatable, Sendable {
    public var remote: String?
    /// The folder for new worktrees of this repository when one is written down. It is inside the main checkout, unless it starts with `/` or
    /// `~/`.
    public var worktrees: String?
    public var protectedBranches: [String] = []
    public var checks: [String] = []
    /// Nil for a repository that isn’t listed.
    public var workspace: String?

    public init() {}

    /// Where the worktrees of this repository go, whoever makes them.
    public func worktreeFolder(ofRepositoryAt path: String) -> String {
      let folder = worktrees ?? LogbookConfiguration.defaultWorktrees
      return LogbookConfiguration.isInsideRepository(folder) ? path + "/" + folder : LogbookConfiguration.expandedPath(folder)
    }
  }

  static func isInsideRepository(_ worktrees: String) -> Bool { !worktrees.hasPrefix("/") && !worktrees.hasPrefix("~/") }

  /// Several workspaces can list a repository, and one that protects the branch is enough. In a repository that isn’t listed, the defaults of
  /// the workspaces that it is in count.
  public func isProtected(_ branch: String, ofRepositoryAt path: String, in roots: [WorkspaceRoot]) -> Bool {
    let listed = roots.map { settings(ofRepositoryAt: path, in: $0) }.filter { $0.workspace != nil }.map(\.protectedBranches)
    let containing = roots.filter { path.utf8.starts(with: ($0.path + "/").utf8) }.compactMap { root in
      workspaces.first { $0.name == root.name }?.protectedBranches
    }
    return (listed.isEmpty ? containing : listed).joined().contains { Self.matches(branch, $0) }
  }

  /// A star stands for any text, also for none. Git allows none in the name of a branch. Like names, patterns are compared by their bytes.
  private static func matches(_ branch: String, _ pattern: String) -> Bool {
    let parts = pattern.utf8.split(separator: UInt8(ascii: "*"), omittingEmptySubsequences: false)
    guard parts.count > 1, let first = parts.first, let last = parts.last else {
      return ActivityReconciler.sameIdentity(branch, as: pattern)
    }
    guard branch.utf8.count >= first.count + last.count, branch.utf8.starts(with: first), branch.utf8.suffix(last.count).elementsEqual(last)
    else { return false }
    var rest = Array(branch.utf8.dropFirst(first.count).dropLast(last.count))[...]
    for part in parts.dropFirst().dropLast() where !part.isEmpty {
      guard let found = rest.firstRange(of: part) else { return false }
      rest = rest[found.upperBound...]
    }
    return true
  }

  /// By the paths of the repositories. Those for which nothing is written down are left out.
  public func remotes(in root: WorkspaceRoot) -> [String: RemoteDecision] {
    guard let workspace = workspaces.first(where: { $0.name == root.name }) else { return [:] }
    return workspace.repositories.reduce(into: [:]) { $0[root.path + "/" + $1.name] = workspace.decision(on: $1) }
  }

  /// For a repository that isn’t listed there are only the defaults.
  public func settings(ofRepositoryAt path: String, in root: WorkspaceRoot?) -> Settings {
    var settings = Settings()
    guard let root, let workspace = workspaces.first(where: { $0.name == root.name }),
      let repository = workspace.repositories.first(where: { root.path + "/" + $0.name == path })
    else { return settings }
    settings.workspace = workspace.name
    settings.remote = workspace.remote(for: repository)
    settings.worktrees = workspace.worktrees.map { folder in
      // Several repositories share a folder outside of them, and two can have a branch of the same name.
      Self.isInsideRepository(folder) ? folder : (folder.hasSuffix("/") ? folder : folder + "/") + repository.name
    }
    settings.protectedBranches = repository.protectedBranches ?? workspace.protectedBranches
    settings.checks = repository.checks
    return settings
  }
}

extension LogbookConfiguration {
  static let noRemote = "none"

  init(text: String) throws { self = try Self.decode(YAMLReader.read(text)) }

  static func decode(_ document: YAMLNode) throws -> LogbookConfiguration {
    if case .empty = document.content { return LogbookConfiguration() }
    let top = try Fields(document, name: "The file", allowed: ["version", "workspaces"])
    let version = try top.text("version", required: true)
    guard version == "1" else {
      throw ConfigurationError(line: top.line("version"), message: "This version of Logbook reads “version: 1”, not “\(version ?? "")”.")
    }
    var workspaces: [Workspace] = []
    for node in try top.items("workspaces") {
      let workspace = try workspace(node)
      guard !workspaces.contains(where: { $0.name == workspace.name }) else {
        throw ConfigurationError(line: node.line + 1, message: "Two workspaces are named “\(workspace.name)”.")
      }
      guard !workspaces.contains(where: { expandedPath($0.root) == expandedPath(workspace.root) }) else {
        throw ConfigurationError(line: node.line + 1, message: "Two workspaces use the folder “\(workspace.root)”.")
      }
      workspaces.append(workspace)
    }
    return LogbookConfiguration(workspaces: workspaces)
  }

  private static func workspace(_ node: YAMLNode) throws -> Workspace {
    let fields = try Fields(node, name: "A workspace", allowed: ["name", "root", "defaults", "repositories"])
    let name = try fields.text("name", required: true) ?? ""
    let root = try fields.text("root", required: true) ?? ""
    guard root == "~" || root.hasPrefix("/") || root.hasPrefix("~/"), expandedPath(root) != "/" else {
      throw ConfigurationError(line: fields.line("root"), message: "“root” must be a folder that starts with / or ~/.")
    }
    var workspace = Workspace(name: name, root: root)
    if let entry = node["defaults"], case .empty = entry.value.content {
    } else if let entry = node["defaults"] {
      let defaults = try Fields(entry.value, name: "“defaults”", allowed: ["remote", "worktrees", "protected"])
      workspace.remote = try defaults.text("remote")
      if let remote = workspace.remote, !remote.contains(Workspace.namePlaceholder) {
        throw ConfigurationError(
          line: defaults.line("remote"), message: "The workspace’s “remote” needs {name} where the repository’s name goes.")
      }
      workspace.worktrees = try defaults.text("worktrees")
      if let worktrees = workspace.worktrees, isInsideRepository(worktrees), !isPathBelow(worktrees) {
        throw ConfigurationError(
          line: defaults.line("worktrees"), message: "“worktrees” must be a folder inside the repository, or start with / or ~/.")
      }
      workspace.protectedBranches = try defaults.list("protected") ?? []
    }
    for item in try fields.items("repositories") {
      let repository = try repository(item)
      guard !workspace.repositories.contains(where: { $0.name == repository.name }) else {
        throw ConfigurationError(line: item.line + 1, message: "“\(repository.name)” is listed twice in “\(name)”.")
      }
      workspace.repositories.append(repository)
    }
    return workspace
  }

  private static func repository(_ node: YAMLNode) throws -> Repository {
    var repository: Repository
    if case .scalar(let name) = node.content {
      repository = Repository(name: name)
    } else {
      let fields = try Fields(node, name: "A repository", allowed: ["name", "remote", "protected", "checks"])
      repository = Repository(name: try fields.text("name", required: true) ?? "")
      repository.remote = try fields.text("remote").map { $0 == noRemote ? .noRemote : .address($0) }
      repository.protectedBranches = try fields.list("protected")
      repository.checks = try fields.list("checks") ?? []
    }
    guard isPathBelow(repository.name) else {
      throw ConfigurationError(
        line: node.line + 1, message: "“\(repository.name)” must be a folder below the workspace’s root, without . or .. in it.")
    }
    return repository
  }

  package static func expandedPath(_ path: String) -> String {
    URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL.path
  }

  private static func isPathBelow(_ path: String) -> Bool {
    !path.utf8.contains(0)
      && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
  }
}

private struct Fields {
  private let node: YAMLNode

  init(_ node: YAMLNode, name: String, allowed: [String]) throws {
    guard case .mapping(let entries) = node.content else {
      throw ConfigurationError(line: node.line + 1, message: "\(name) must hold “name: value” lines.")
    }
    if let unknown = entries.first(where: { !allowed.contains($0.key) }) {
      throw ConfigurationError(
        line: unknown.line + 1, message: "“\(unknown.key)” isn’t a setting here. Use \(allowed.formatted(.list(type: .or))).")
    }
    self.node = node
  }

  func line(_ key: String) -> Int { (node[key]?.line ?? node.line) + 1 }

  func text(_ key: String, required: Bool = false) throws -> String? {
    guard let entry = node[key] else {
      if required { throw ConfigurationError(line: node.line + 1, message: "“\(key)” is missing.") }
      return nil
    }
    guard case .scalar(let text) = entry.value.content, !text.isEmpty else {
      throw ConfigurationError(line: entry.line + 1, message: "“\(key)” needs one value.")
    }
    return text
  }

  func items(_ key: String) throws -> [YAMLNode] {
    guard let entry = node[key] else { return [] }
    switch entry.value.content {
    case .empty: return []
    case .sequence(let items): return items
    case .scalar, .mapping: throw ConfigurationError(line: entry.line + 1, message: "“\(key)” must be a list.")
    }
  }

  func list(_ key: String) throws -> [String]? {
    guard node[key] != nil else { return nil }
    var values: [String] = []
    for item in try items(key) {
      guard case .scalar(let text) = item.content, !text.isEmpty else {
        throw ConfigurationError(line: item.line + 1, message: "“\(key)” must be a list of text.")
      }
      guard !values.contains(text) else { throw ConfigurationError(line: item.line + 1, message: "“\(text)” is listed twice.") }
      values.append(text)
    }
    return values
  }
}
