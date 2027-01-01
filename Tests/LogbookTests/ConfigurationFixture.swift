import Foundation

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

// These fixtures have no configuration file, so the workspaces a test puts in the store stay as they are.
extension LogbookStore {
  var fixtureConfiguration: ConfigurationStore {
    ConfigurationStore(fileURL: databaseURL.deletingLastPathComponent().appendingPathComponent("config.yml"))
  }
}

extension LogbookModel {
  convenience init(
    runtime: LogbookRuntime, store: LogbookStore, discovery: any WorkDiscovering, harnessActivityDiscovery: any HarnessActivityDiscovering,
    reviewService: ClaimReviewService? = nil
  ) {
    self.init(
      runtime: runtime, store: store, discovery: discovery, harnessActivityDiscovery: harnessActivityDiscovery,
      configuration: store.fixtureConfiguration, findRepositories: { try GitDiscovery(runtime: runtime).repositories(below: $0) },
      reviewService: reviewService)
  }
}

extension MCPServer {
  init(
    store: LogbookStore, environment: [String: String], now: @escaping @Sendable () -> Date, discovery: any WorkDiscovering,
    harnessActivityDiscovery: any HarnessActivityDiscovering, writeResponse: @escaping @Sendable (_ data: Data) -> Void,
    serverVersion: String, channelEnabled: Bool = false, grokMonitorExecutable: URL? = nil,
    queueCodexMessage: (@Sendable (_ sessionID: String, _ notice: String) throws -> Bool)? = nil
  ) {
    self.init(
      store: store, configuration: store.fixtureConfiguration, environment: environment, now: now, discovery: discovery,
      harnessActivityDiscovery: harnessActivityDiscovery, writeResponse: writeResponse, serverVersion: serverVersion,
      channelEnabled: channelEnabled, grokMonitorExecutable: grokMonitorExecutable, queueCodexMessage: queueCodexMessage)
  }
}

/// Discovery over every repository below the workspace folders, for tests that are about what a scan makes of a repository.
func folderDiscovery(runtime: LogbookRuntime, maximumDepth: Int = 4) -> GitDiscovery {
  var discovery = GitDiscovery(runtime: runtime, maximumDepth: maximumDepth)
  discovery.repositorySource = .folders
  return discovery
}

extension LogbookStore {
  func removeWorkspace(id: String) throws { try rewriteWorkspaces { $0.filter { $0.id != id } } }

  func reorderWorkspaces(ids: [String]) throws {
    try rewriteWorkspaces { stored in ids.compactMap { id in stored.first { $0.id == id } } + stored.filter { !ids.contains($0.id) } }
  }

  private func rewriteWorkspaces(_ change: ([WorkspaceRoot]) -> [WorkspaceRoot]) throws {
    try apply(LogbookConfiguration(workspaces: change(try listWorkspaces()).map { .init(name: $0.name, root: $0.path) }))
  }

  /// Writes the store’s current workspaces to its configuration file, as if the user had set them up there.
  func writeFixtureConfiguration() throws {
    let discovery = GitDiscovery(runtime: fixtureRuntime)
    let workspaces = try listWorkspaces().map { workspace in
      LogbookConfiguration.Workspace(
        name: workspace.name, root: workspace.path,
        repositories: try discovery.repositories(below: URL(fileURLWithPath: workspace.path)).map { .init(name: $0) })
    }
    try fixtureConfiguration.update { _ in workspaces.map { .addWorkspace($0) } }
  }
}
