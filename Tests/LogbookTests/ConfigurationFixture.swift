import Foundation

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

/// The workspaces a test puts in the store are written to a configuration file of its own too, so loading that file keeps them.
extension LogbookStore {
  // Named after the database, because several fixtures keep theirs in one folder.
  static func fixtureConfigurationURL(databasePath: String) -> URL { URL(fileURLWithPath: databasePath + ".config.yml") }
  var fixtureConfiguration: ConfigurationStore { ConfigurationStore(fileURL: Self.fixtureConfigurationURL(databasePath: databaseURL.path)) }

  @discardableResult func addWorkspace(path: String) throws -> WorkspaceRoot {
    let workspace = try grantWorkspace(path: path)
    try writeFixtureConfiguration()
    try fixtureConfiguration.synchronize(self)
    return try listWorkspaces().first { $0.id == workspace.id } ?? workspace
  }

  func removeWorkspace(id: String) throws { try rewriteWorkspaces { $0.filter { $0.id != id } } }

  func reorderWorkspaces(ids: [String]) throws {
    try rewriteWorkspaces { stored in ids.compactMap { id in stored.first { $0.id == id } } + stored.filter { !ids.contains($0.id) } }
  }

  private func rewriteWorkspaces(_ change: ([WorkspaceRoot]) -> [WorkspaceRoot]) throws {
    try apply(LogbookConfiguration(workspaces: change(try listWorkspaces()).map { .init(name: $0.name, root: $0.path) }))
    try writeFixtureConfiguration()
  }

  /// Names the only workspace’s folder by another path in the file, which takes effect the next time the file is loaded.
  func changeFixtureRoot(to folder: URL) throws {
    try fixtureConfiguration.update(for: self) { configuration in
      configuration.workspaces.map { ConfigurationEdit.setWorkspace($0.name, .root(folder.path)) }
    }
  }

  func writeFixtureConfigurationIfMissing() throws {
    guard !FileManager.default.fileExists(atPath: fixtureConfiguration.fileURL.path), try !listWorkspaces().isEmpty else { return }
    try writeFixtureConfiguration()
  }

  /// Writes the store’s workspaces, with the repositories now in their folders, as if the user had set them up in the file.
  func writeFixtureConfiguration() throws {
    let discovery = GitDiscovery(runtime: fixtureRuntime)
    var names: Set<String> = []
    let workspaces = try listWorkspaces().map { workspace in
      var name = workspace.name
      while !names.insert(name).inserted { name += " 2" }
      let repositories = (try? discovery.repositories(below: URL(fileURLWithPath: workspace.path))) ?? []
      return LogbookConfiguration.Workspace(name: name, root: workspace.path, repositories: repositories.map { .init(name: $0) })
    }
    let text = try workspaces.reduce("") { try LogbookConfiguration.editing($0, with: .addWorkspace($1)).text }
    try Data((text.isEmpty ? LogbookConfiguration.emptyText : text).utf8).write(to: fixtureConfiguration.fileURL, options: .atomic)
  }
}

/// Stands in for the shell the user logs in with. A real one would read the profiles of whoever runs the tests.
func fixtureShell(besides file: URL) -> URL {
  let shell = file.deletingLastPathComponent().appendingPathComponent("fixture-shell")
  let script = "#!/bin/sh\n[ \"$1\" = -l ] && shift\nexec /bin/sh \"$@\"\n"
  FileManager.default.createFile(atPath: shell.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
  return shell
}

extension LogbookModel {
  convenience init(
    runtime: LogbookRuntime, store: LogbookStore, discovery: any WorkDiscovering, harnessActivityDiscovery: any HarnessActivityDiscovering,
    queueCodex: @escaping @Sendable (_ sessionID: String, _ notice: String) throws -> Bool = { _, _ in false },
    reviewService: ClaimReviewService? = nil
  ) {
    try? store.writeFixtureConfigurationIfMissing()
    self.init(
      runtime: runtime, store: store, discovery: discovery, harnessActivityDiscovery: harnessActivityDiscovery,
      configuration: store.fixtureConfiguration, findRepositories: { try GitDiscovery(runtime: runtime).repositories(below: $0) },
      checkRunner: CheckRunner(runtime: runtime, shell: fixtureShell(besides: store.databaseURL)), queueCodex: queueCodex,
      reviewService: reviewService)
  }

  /// Every change from the sidebar loads the file afterwards, and adding nothing changes nothing else.
  func loadConfigurationAgain() { addWorkspaces([]) }
}

extension MCPServer {
  init(
    store: LogbookStore, environment: [String: String], now: @escaping @Sendable () -> Date, discovery: any WorkDiscovering,
    harnessActivityDiscovery: any HarnessActivityDiscovering, writeResponse: @escaping @Sendable (_ data: Data) -> Void,
    serverVersion: String, channelEnabled: Bool = false, grokMonitorExecutable: URL? = nil,
    queueCodexMessage: (@Sendable (_ sessionID: String, _ notice: String) throws -> Bool)? = nil
  ) {
    try? store.writeFixtureConfigurationIfMissing()
    self.init(
      store: store, configuration: store.fixtureConfiguration, environment: environment, now: now, discovery: discovery,
      harnessActivityDiscovery: harnessActivityDiscovery, writer: RepositoryWriter(runtime: fixtureRuntime), writeResponse: writeResponse,
      serverVersion: serverVersion, channelEnabled: channelEnabled, grokMonitorExecutable: grokMonitorExecutable,
      queueCodexMessage: queueCodexMessage)
  }
}

/// The product's scan over workspaces that list every repository in their folder, or the folder itself when it is one, for
/// tests that are about what a scan makes of a repository.
extension GitDiscovery {
  func scanFolders(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { waitForScan(in: workspaces.map(listing)) }
  func discoverFolders(in workspaces: [WorkspaceRoot]) -> [DiscoveredWork] { scanFolders(in: workspaces).items }

  fileprivate func listing(_ workspace: WorkspaceRoot) -> WorkspaceRoot {
    // Listing the filesystem root would walk the whole Mac.
    guard workspace.path != "/" else { return workspace }
    let folder = URL(fileURLWithPath: workspace.path)
    // Without this discovery's other observers, which are there for the scan itself.
    var listing = GitDiscovery(runtime: fixtureRuntime, maximumDepth: maximumDepth)
    listing.enumerateDirectory = enumerateDirectory
    listing.finderMetadata = finderMetadata
    let names = try? listing.repositories(below: folder)
    var listed = workspace
    listed.repositories = (names ?? []).map { workspace.path + "/" + $0 }
    // A configuration can’t list the workspace folder itself, so this shape exists only in tests.
    if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) { listed.repositories = [workspace.path] }
    return listed
  }
}

/// The same scan for a model or a server.
struct FolderDiscovery: WorkDiscovering {
  let discovery: GitDiscovery

  init(_ discovery: GitDiscovery = GitDiscovery(runtime: fixtureRuntime)) { self.discovery = discovery }

  func scan(in workspaces: [WorkspaceRoot]) async -> DiscoveryScan<DiscoveredWork> {
    await discovery.scan(in: workspaces.map(discovery.listing))
  }
}
