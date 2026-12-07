import CoreFoundation
import Foundation
import LogbookCore
import Observation

protocol IntegrationArtifactReading: Sendable {
  func read(upToCount count: Int) throws -> Data?
  func close() throws
}

extension FileHandle: IntegrationArtifactReading {}

enum HarnessKind: String, CaseIterable, Identifiable, Sendable {
  case codex
  case claudeCode
  case grok

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .codex: "Codex"
    case .claudeCode: "Claude Code"
    case .grok: "Grok Build"
    }
  }

  var executableName: String {
    switch self {
    case .codex: "codex"
    case .claudeCode: "claude"
    case .grok: "grok"
    }
  }

  var resourceDirectory: String {
    switch self {
    case .codex: "Codex"
    case .claudeCode: "ClaudeCode"
    case .grok: "Grok"
    }
  }

  var symbol: String {
    switch self {
    case .codex: "chevron.left.forwardslash.chevron.right"
    case .claudeCode: "sparkles"
    case .grok: "asterisk"
    }
  }
}

enum HarnessIntegrationStatus: Equatable, Sendable {
  case checking
  case harnessNotFound
  case notInstalled
  case disabled(version: String)
  case installed(version: String)
  case updateAvailable(installed: String, bundled: String)
  case repairNeeded(version: String)
  case installing
  case failed(String)

  var title: String {
    switch self {
    case .checking: "Checking…"
    case .harnessNotFound: "Harness not found"
    case .notInstalled: "Not installed"
    case .disabled: "Disabled"
    case .installed: "Installed"
    case .updateAvailable: "Update available"
    case .repairNeeded: "Needs repair"
    case .installing: "Installing…"
    case .failed: "Installation problem"
    }
  }

  var detail: String? {
    switch self {
    case .installed(let version): "Version \(version)"
    case .disabled(let version): "Version \(version)"
    case .repairNeeded(let version): "Version \(version) is installed, but its local integration needs repair"
    case .updateAvailable(let installed, let bundled): "Version \(installed) installed · \(bundled) available"
    case .failed(let message): message
    default: nil
    }
  }

  var actionTitle: String? {
    switch self {
    case .notInstalled, .failed: "Install"
    case .disabled: "Enable"
    case .updateAvailable: "Update"
    case .repairNeeded: "Repair"
    default: nil
    }
  }
}

package struct CommandResult: Sendable {
  let status: Int32
  let standardOutput: Data
  let standardError: Data

  var outputString: String { String(decoding: standardOutput, as: UTF8.self) }
  var errorString: String { String(decoding: standardError, as: UTF8.self) }
}

package protocol CommandRunning: Sendable { func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> CommandResult }

extension CommandRunning {
  func run(executable: URL, arguments: [String]) throws -> CommandResult {
    try run(executable: executable, arguments: arguments, timeout: 20)
  }
}

package struct ProcessCommandRunner: CommandRunning {
  let runtime: LogbookRuntime
  package init(runtime: LogbookRuntime) { self.runtime = runtime }
  package func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> CommandResult {
    let result = try SubprocessCapture(runtime: runtime).run(executable: executable, arguments: arguments, timeout: timeout)
    return CommandResult(status: result.status, standardOutput: result.standardOutput, standardError: result.standardError)
  }
}

enum HarnessIntegrationError: LocalizedError {
  case missingResources
  case missingMCPServer
  case commandFailed(String)

  var errorDescription: String? {
    switch self {
    case .missingResources: "The integration files are missing from this copy of Session Logbook."
    case .missingMCPServer: "The bundled Session Logbook MCP server could not be found."
    case .commandFailed(let message): message
    }
  }
}

// FileManager documents its shared, delegate-free instance as safe for concurrent calls; every other stored value is immutable and Sendable.
// Service configuration and Sendable callbacks are copied as values. Injected FileManager
// subclasses own synchronization for mutable overrides; configure callbacks before sharing.
package struct HarnessIntegrationService: @unchecked Sendable {
  private enum MarketplaceLocation {
    case directory(String)
    case differentSource

    func matches(_ root: URL) -> Bool {
      guard case .directory(let path) = self else { return false }
      return canonicalWorkspacePath(path) == canonicalWorkspacePath(root.path)
    }
  }

  static let marketplaceName = "session-logbook-app"
  static let pluginID = "session-logbook@session-logbook-app"
  static let installationCommandTimeout: TimeInterval = 120
  static let maximumIntegrationArtifactBytes = 1_024 * 1_024

  let resourcesURL: URL
  let stagingURL: URL
  let mcpExecutableURL: URL
  let bundledVersion: String
  let environment: [String: String]
  let runner: any CommandRunning
  let fileManager: FileManager
  var resourceDirectoryEnumerator: @Sendable (_ root: URL, _ fileManager: FileManager) -> FileManager.DirectoryEnumerator? = {
    root, fileManager in fileManager.enumerator(at: root, includingPropertiesForKeys: nil)
  }

  var openIntegrationArtifact: @Sendable (_ url: URL) throws -> any IntegrationArtifactReading = { try FileHandle(forReadingFrom: $0) }

  package init(
    resourcesURL: URL, stagingURL: URL, mcpExecutableURL: URL, bundledVersion: String, environment: [String: String],
    runner: any CommandRunning, fileManager: FileManager
  ) {
    self.resourcesURL = resourcesURL
    self.stagingURL = stagingURL
    self.mcpExecutableURL = mcpExecutableURL
    self.bundledVersion = bundledVersion
    self.environment = environment
    self.runner = runner
    self.fileManager = fileManager
  }

  func status(for harness: HarnessKind) throws -> HarnessIntegrationStatus {
    guard let executable = findExecutable(named: harness.executableName) else { return .harnessNotFound }
    if harness == .grok { return try grokStatus(executable: executable) }
    let result = try listedPlugins(harness, executable: executable)
    guard let data = result.outputString.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
      Self.pluginList(in: object) != nil
    else { throw HarnessIntegrationError.commandFailed("\(harness.displayName) returned an unreadable plugin list.") }
    guard let plugin = Self.installedPlugin(in: object) else { return .notInstalled }
    let installedVersion = plugin.version
    if !plugin.enabled { return .disabled(version: installedVersion) }
    if installedVersion != bundledVersion { return .updateAvailable(installed: installedVersion, bundled: bundledVersion) }
    if !stagedConfigurationMatches(harness) { return .repairNeeded(version: installedVersion) }
    let marketplaceLocation = try listedMarketplaceLocation(harness, executable: executable)
    let expectedRoot = stagingURL.appendingPathComponent(harness.resourceDirectory)
    guard marketplaceLocation?.matches(expectedRoot) == true else { return .repairNeeded(version: installedVersion) }
    return .installed(version: installedVersion)
  }

  private func listedPlugins(_ harness: HarnessKind, executable: URL) throws -> CommandResult {
    let arguments = harness == .codex ? ["plugin", "list", "--marketplace", Self.marketplaceName, "--json"] : ["plugin", "list", "--json"]
    return try checkedRun(executable, arguments: arguments)
  }

  func install(_ harness: HarnessKind) throws {
    guard let executable = findExecutable(named: harness.executableName) else {
      throw HarnessIntegrationError.commandFailed("Install \(harness.displayName) before enabling this integration.")
    }
    if harness == .grok {
      try installGrok(executable: executable);
      return
    }
    let needsPathRepair = !stagedConfigurationMatches(harness)
    let list = try listedPlugins(harness, executable: executable)
    guard let listedObject = try? JSONSerialization.jsonObject(with: list.standardOutput), let plugins = Self.pluginList(in: listedObject)
    else { throw HarnessIntegrationError.commandFailed("\(harness.displayName) returned an unreadable plugin list.") }
    let installedPlugin = Self.installedPlugin(in: listedObject)
    let isInstalled = installedPlugin != nil
    let existingMarketplace = try listedMarketplaceLocation(harness, executable: executable)
    let expectedRoot = stagingURL.appendingPathComponent(harness.resourceDirectory)
    if harness == .claudeCode, let existingMarketplace, !existingMarketplace.matches(expectedRoot),
      plugins.contains(where: { Self.belongsToMarketplace($0) && !Self.matchesPlugin($0) })
    {
      throw HarnessIntegrationError.commandFailed(
        "Repair would remove other plugins from the Session Logbook marketplace; resolve its location first.")
    }
    let stagedRoot = try stage(harness)
    let replacedMarketplace = try ensureMarketplace(
      harness, executable: executable, root: stagedRoot, existingLocation: existingMarketplace)
    switch harness {
    case .codex:
      if isInstalled {
        _ = try checkedRun(executable, arguments: ["plugin", "remove", Self.pluginID, "--json"], timeout: Self.installationCommandTimeout)
      }
      _ = try checkedRun(executable, arguments: ["plugin", "add", Self.pluginID, "--json"], timeout: Self.installationCommandTimeout)
      try removeLegacyMCP(executable: executable, arguments: ["mcp", "remove", "session-logbook"])
    case .claudeCode:
      if replacedMarketplace {
        _ = try checkedRun(
          executable, arguments: ["plugin", "install", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
      } else if isInstalled, needsPathRepair {
        _ = try checkedRun(
          executable, arguments: ["plugin", "uninstall", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
        _ = try checkedRun(
          executable, arguments: ["plugin", "install", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
      } else if isInstalled {
        _ = try checkedRun(
          executable, arguments: ["plugin", "update", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
      } else {
        _ = try checkedRun(
          executable, arguments: ["plugin", "install", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
      }
      if installedPlugin?.enabled == false {
        _ = try checkedRun(
          executable, arguments: ["plugin", "enable", Self.pluginID, "--scope", "user"], timeout: Self.installationCommandTimeout)
      }
      try removeLegacyMCP(executable: executable, arguments: ["mcp", "remove", "session-logbook", "--scope", "user"])
    case .grok: break
    }
  }

  func stage(_ harness: HarnessKind, beforeReplacing: () throws -> Void = {}) throws -> URL {
    let source = resourcesURL.appendingPathComponent(harness.resourceDirectory, isDirectory: true)
    guard fileManager.fileExists(atPath: source.path) else { throw HarnessIntegrationError.missingResources }
    guard fileManager.isExecutableFile(atPath: mcpExecutableURL.path) else { throw HarnessIntegrationError.missingMCPServer }
    try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
    let destination = stagingURL.appendingPathComponent(harness.resourceDirectory, isDirectory: true)
    let temporary = stagingURL.appendingPathComponent(".\(harness.resourceDirectory)-\(UUID().uuidString)", isDirectory: true)
    let backup = stagingURL.appendingPathComponent(".\(harness.resourceDirectory)-backup-\(UUID().uuidString)", isDirectory: true)
    do {
      try fileManager.copyItem(at: source, to: temporary)
      try replaceMCPPlaceholder(in: temporary)
      try validateJSON(in: temporary)
      try beforeReplacing()
      let hadDestination = fileManager.fileExists(atPath: destination.path)
      if hadDestination { try fileManager.moveItem(at: destination, to: backup) }
      do { try fileManager.moveItem(at: temporary, to: destination) } catch {
        let replacementError = error
        if hadDestination {
          do { try fileManager.moveItem(at: backup, to: destination) } catch {
            let restoreError = contextualError(error, operation: "Could not restore the previous \(harness.displayName) integration")
            var details = restoreError.userInfo
            details[NSMultipleUnderlyingErrorsKey] = [error as NSError, replacementError as NSError]
            throw NSError(domain: restoreError.domain, code: restoreError.code, userInfo: details)
          }
        }
        throw error
      }
      // The replacement is live now. Cleanup is best-effort; a failed removal must not report a failed swap.
      if hadDestination { try? fileManager.removeItem(at: backup) }
      return destination
    } catch {
      try? fileManager.removeItem(at: temporary)
      throw error
    }
  }

  func findExecutable(named name: String) -> URL? {
    var directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
    directories.append(contentsOf: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    if let home = environment["HOME"] { directories.append(URL(fileURLWithPath: home).appendingPathComponent(".local/bin").path) }
    if name == "grok", let home = environment["HOME"] {
      directories.insert(URL(fileURLWithPath: home).appendingPathComponent(".grok/bin").path, at: 0)
    }
    for directory in directories where !directory.isEmpty {
      let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name)
      if fileManager.isExecutableFile(atPath: candidate.path) { return candidate }
    }
    return nil
  }

  static func installedVersion(in object: Any) -> String? { installedPlugin(in: object)?.version }

  static func installedPlugin(in object: Any) -> (version: String, enabled: Bool)? { pluginList(in: object).flatMap { plugin(in: $0) } }

  private static func pluginList(in object: Any) -> [[String: Any]]? {
    let entries: [[String: Any]]?
    if let dictionary = object as? [String: Any] {
      entries = dictionary["installed"] as? [[String: Any]]
    } else {
      entries = object as? [[String: Any]]
    }
    guard let entries else { return nil }
    let identityKeys = ["pluginId", "id", "name", "marketplaceName", "marketplace"]
    guard
      entries.allSatisfy({ entry in
        guard identityKeys.allSatisfy({ key in entry[key] == nil || nonblankString(entry[key]) != nil }) else { return false }
        // Modern Codex reports source metadata as an object; only legacy string sources are identities.
        if let source = entry["source"], nonblankString(source) == nil && !(source is [String: Any]) { return false }
        let id = entry["pluginId"] ?? entry["id"] ?? entry["source"]
        let marketplace = entry["marketplaceName"] ?? entry["marketplace"]
        guard nonblankString(id) != nil || (nonblankString(entry["name"]) != nil && nonblankString(marketplace) != nil) else {
          return false
        }
        let explicitIDs = ["pluginId", "id", "source"].compactMap { nonblankString(entry[$0]) }
        let marketplaces = ["marketplaceName", "marketplace"].compactMap { nonblankString(entry[$0]) }
        // Every entry participates in destructive-repair preflight, not only our target plugin.
        guard explicitIDs.allSatisfy({ $0 == explicitIDs.first }), marketplaces.allSatisfy({ $0 == marketplaces.first }) else {
          return false
        }
        if (entry["name"] as? String == "session-logbook" && marketplace as? String == marketplaceName) || explicitIDs.contains(pluginID) {
          guard explicitIDs.allSatisfy({ $0 == pluginID }) else { return false }
        }
        if explicitIDs.contains(pluginID) {
          guard entry["name"] == nil || entry["name"] as? String == "session-logbook" else { return false }
          guard marketplaces.allSatisfy({ $0 == marketplaceName }) else { return false }
        }
        guard matchesPlugin(entry) else { return true }
        guard entry["version"] == nil || nonblankString(entry["version"]) != nil else { return false }
        if let enabled = entry["enabled"] {
          guard let number = enabled as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        }
        return true
      }), entries.filter({ matchesPlugin($0) }).count <= 1
    else { return nil }
    return entries
  }

  private static func nonblankString(_ object: Any?) -> String? {
    guard let string = object as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return string
  }

  private static func matchesPlugin(_ plugin: [String: Any]) -> Bool {
    let id = (plugin["pluginId"] ?? plugin["id"] ?? plugin["source"]) as? String
    let marketplace = (plugin["marketplaceName"] ?? plugin["marketplace"]) as? String
    if let id { return id == pluginID }
    return plugin["name"] as? String == "session-logbook" && marketplace == marketplaceName
  }

  private static func belongsToMarketplace(_ plugin: [String: Any]) -> Bool {
    let id = (plugin["pluginId"] ?? plugin["id"] ?? plugin["source"]) as? String
    let marketplace = (plugin["marketplaceName"] ?? plugin["marketplace"]) as? String
    return marketplace == marketplaceName || id?.split(separator: "@").last.map(String.init) == marketplaceName
  }

  private static func plugin(in plugins: [[String: Any]]) -> (version: String, enabled: Bool)? {
    guard let plugin = plugins.first(where: { matchesPlugin($0) }) else { return nil }
    return (plugin["version"] as? String ?? "unknown", plugin["enabled"] as? Bool ?? true)
  }

  private func listedMarketplaceLocation(_ harness: HarnessKind, executable: URL) throws -> MarketplaceLocation? {
    let result = try checkedRun(executable, arguments: ["plugin", "marketplace", "list", "--json"])
    guard let object = try? JSONSerialization.jsonObject(with: result.standardOutput), let entries = Self.marketplaceList(in: object) else {
      throw HarnessIntegrationError.commandFailed("\(harness.displayName) returned an unreadable marketplace list.")
    }
    let matching = entries.filter { $0["name"] as? String == Self.marketplaceName }
    guard matching.count <= 1 else {
      throw HarnessIntegrationError.commandFailed("\(harness.displayName) returned an ambiguous marketplace list.")
    }
    guard let entry = matching.first else { return nil }
    let location: MarketplaceLocation?
    switch harness {
    case .codex: location = Self.absoluteMarketplacePath(entry["root"] ?? entry["installLocation"] ?? entry["repo"]).map { .directory($0) }
    case .claudeCode: location = Self.claudeMarketplaceLocation(entry)
    case .grok: return nil
    }
    guard let location else {
      throw HarnessIntegrationError.commandFailed("\(harness.displayName) returned an unreadable marketplace location.")
    }
    return location
  }

  private func ensureMarketplace(_ harness: HarnessKind, executable: URL, root: URL, existingLocation: MarketplaceLocation?) throws -> Bool
  {
    let rootMatches = existingLocation?.matches(root) == true
    if existingLocation != nil, !rootMatches {
      let removeArguments =
        ["plugin", "marketplace", "remove", Self.marketplaceName] + (harness == .claudeCode ? ["--scope", "user"] : [])
      _ = try checkedRun(executable, arguments: removeArguments, timeout: Self.installationCommandTimeout)
    }
    if !rootMatches {
      let addArguments = ["plugin", "marketplace", "add", root.path] + (harness == .claudeCode ? ["--scope", "user"] : [])
      _ = try checkedRun(executable, arguments: addArguments, timeout: Self.installationCommandTimeout)
    }
    if harness == .claudeCode, !rootMatches {
      let currentLocation = try listedMarketplaceLocation(harness, executable: executable)
      guard currentLocation?.matches(root) == true else {
        throw HarnessIntegrationError.commandFailed(
          "Claude Code retained a different marketplace location. Resolve its other scope declarations before repairing this integration.")
      }
    }
    return existingLocation != nil && !rootMatches
  }

  private static func absoluteMarketplacePath(_ object: Any?) -> String? {
    guard let path = nonblankString(object), path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    return path
  }

  private static func claudeMarketplaceLocation(_ entry: [String: Any]) -> MarketplaceLocation? {
    switch nonblankString(entry["source"]) {
    case "directory": return absoluteMarketplacePath(entry["path"]).map { .directory($0) }
    case "file": return absoluteMarketplacePath(entry["path"]).map { _ in .differentSource }
    case "github": return nonblankString(entry["repo"]).map { _ in .differentSource }
    case "git", "url": return nonblankString(entry["url"]).map { _ in .differentSource }
    case "claudeai":
      guard nonblankString(entry["marketplaceId"]) != nil, nonblankString(entry["organizationUuid"]) != nil else { return nil }
      return .differentSource
    default: return nil
    }
  }

  private static func marketplaceList(in object: Any) -> [[String: Any]]? {
    let entries: [[String: Any]]?
    if let dictionary = object as? [String: Any] {
      entries = dictionary["marketplaces"] as? [[String: Any]]
    } else {
      entries = object as? [[String: Any]]
    }
    guard let entries, entries.allSatisfy({ nonblankString($0["name"]) != nil }) else { return nil }
    return entries
  }

  // Grok expands configuration variables before launch; encode path bytes until the final shell exec.
  private var grokMCPLaunch: String {
    let encoded = Data(mcpExecutableURL.path.utf8).base64EncodedString()
    return "exec \"$(/usr/bin/printf '%s' '\(encoded)' | /usr/bin/base64 -D)\""
  }

  private func templateContents(_ contents: String) throws -> String {
    let encodedPath = String(
      data: try JSONSerialization.data(withJSONObject: mcpExecutableURL.path, options: [.fragmentsAllowed]), encoding: .utf8)!
    let encodedLaunch = String(data: try JSONEncoder().encode(grokMCPLaunch), encoding: .utf8)!
    return contents.replacingOccurrences(of: "\"__SESSION_LOGBOOK_MCP_PATH__\"", with: encodedPath).replacingOccurrences(
      of: "\"__SESSION_LOGBOOK_GROK_MCP_LAUNCH__\"", with: encodedLaunch)
  }

  private func replaceMCPPlaceholder(in root: URL) throws {
    guard let enumerator = resourceDirectoryEnumerator(root, fileManager) else { throw HarnessIntegrationError.missingResources }
    var replaced = false
    for case let url as URL in enumerator where [".mcp.json", "hooks.json"].contains(url.lastPathComponent) {
      let contents = try String(contentsOf: url, encoding: .utf8)
      if url.lastPathComponent == ".mcp.json" {
        guard contents.contains("\"__SESSION_LOGBOOK_MCP_PATH__\"") || contents.contains("\"__SESSION_LOGBOOK_GROK_MCP_LAUNCH__\"") else {
          throw HarnessIntegrationError.missingResources
        }
        replaced = true
      }
      try templateContents(contents).write(to: url, atomically: true, encoding: .utf8)
    }
    guard replaced else { throw HarnessIntegrationError.missingResources }
  }

  private func validateJSON(in root: URL) throws {
    guard let enumerator = resourceDirectoryEnumerator(root, fileManager) else { throw HarnessIntegrationError.missingResources }
    for case let url as URL in enumerator where url.pathExtension == "json" {
      do { _ = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) } catch {
        throw contextualError(error, operation: "Could not validate staged JSON resource at \(url.absoluteString)")
      }
    }
  }

  private func removeLegacyMCP(executable: URL, arguments: [String]) throws {
    let result = try runner.run(executable: executable, arguments: arguments)
    guard result.status != 0 else { return }
    let message = (result.errorString + "\n" + result.outputString).lowercased()
    let absencePatterns = [
      #"(?<![\w-])(?:mcp server\s+)?["']?session-logbook["']?\s+(?:not found|does not exist)"#,
      #"no mcp server (?:named|called) (?:"session-logbook"|'session-logbook'|session-logbook(?=\s|$))"#,
    ]
    if absencePatterns.contains(where: { message.range(of: $0, options: .regularExpression) != nil }) { return }
    let detail = result.errorString.trimmingCharacters(in: .whitespacesAndNewlines)
    throw HarnessIntegrationError.commandFailed(
      detail.isEmpty ? "Could not remove the older standalone Session Logbook MCP registration." : detail)
  }

  private func stagedConfigurationMatches(_ harness: HarnessKind) -> Bool {
    switch harness {
    case .grok: return grokConfigurationMatches(in: grokPluginRoot)
    case .codex, .claudeCode:
      let configuration = stagingURL.appendingPathComponent(harness.resourceDirectory).appendingPathComponent(
        "plugins/session-logbook/.mcp.json")
      guard let data = try? Data(contentsOf: configuration), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      let command: String?
      if harness == .codex {
        let servers = object["mcpServers"] as? [String: Any]
        command = (servers?["session-logbook"] as? [String: Any])?["command"] as? String
      } else {
        command = (object["session-logbook"] as? [String: Any])?["command"] as? String
      }
      return command.map { URL(fileURLWithPath: $0).standardizedFileURL == mcpExecutableURL.standardizedFileURL } ?? false
    }
  }

  private func grokConfigurationMatches(in root: URL) -> Bool {
    for relativePath in [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md"] {
      do {
        let source = resourcesURL.appendingPathComponent("Grok/plugins/session-logbook").appendingPathComponent(relativePath)
        let expected = Data(try templateContents(String(contentsOf: source, encoding: .utf8)).utf8)
        let handle = try openIntegrationArtifact(root.appendingPathComponent(relativePath))
        defer { try? handle.close() }
        guard let actual = try handle.read(upToCount: Self.maximumIntegrationArtifactBytes + 1),
          actual.count <= Self.maximumIntegrationArtifactBytes
        else { return false }
        if source.pathExtension == "json" {
          let expectedJSON = try JSONSerialization.jsonObject(with: expected)
          let actualJSON = try JSONSerialization.jsonObject(with: actual)
          guard
            try JSONSerialization.data(withJSONObject: actualJSON, options: [.sortedKeys])
              == JSONSerialization.data(withJSONObject: expectedJSON, options: [.sortedKeys])
          else { return false }
        } else if actual != expected {
          return false
        }
      } catch { return false }
    }
    return true
  }

  private static let grokPluginName = "session-logbook-grok"
  private static let legacyGrokPluginName = "session-logbook"

  private struct GrokPlugin: Decodable {
    let name: String
    let status: String
    let version: String?
    let source: String
    let path: String
    let repoKey: String
    enum CodingKeys: String, CodingKey {
      case name, status, version, source, path
      case repoKey = "repo_key"
    }
  }

  private func grokPlugins(executable: URL) throws -> [GrokPlugin] {
    let result = try checkedRun(executable, arguments: ["plugin", "list", "--json"])
    guard let plugins = try? JSONDecoder().decode([GrokPlugin].self, from: result.standardOutput),
      plugins.allSatisfy({ !$0.name.isEmpty && !$0.repoKey.isEmpty && $0.status == "installed" }), plugins.filter(isGrokTarget).count <= 1
    else { throw HarnessIntegrationError.commandFailed("Grok Build returned an unreadable or ambiguous plugin list.") }
    return plugins
  }

  private func isGrokTarget(_ plugin: GrokPlugin) -> Bool { plugin.name == Self.grokPluginName || plugin.name == Self.legacyGrokPluginName }

  private var grokPluginRoot: URL { stagingURL.appendingPathComponent("Grok/plugins/session-logbook") }

  private func grokInstalledRoot(_ plugin: GrokPlugin) -> URL? {
    guard let path = Self.absoluteMarketplacePath(plugin.path) else { return nil }
    if canonicalWorkspacePath(path) == canonicalWorkspacePath(grokPluginRoot.path) { return grokPluginRoot }
    guard ![".", ".."].contains(plugin.repoKey), !plugin.repoKey.utf8.contains(0x2F), !plugin.repoKey.utf8.contains(0) else { return nil }
    let home = environment["GROK_HOME"] ?? environment["HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent(".grok").path }
    guard let home = Self.absoluteMarketplacePath(home) else { return nil }
    let cache = URL(fileURLWithPath: home).appendingPathComponent("installed-plugins").appendingPathComponent(plugin.repoKey)
    let installed = URL(fileURLWithPath: path).standardizedFileURL
    return installed == cache.standardizedFileURL ? installed : nil
  }

  private func grokStatus(executable: URL) throws -> HarnessIntegrationStatus {
    guard let plugin = try grokPlugins(executable: executable).first(where: isGrokTarget) else { return .notInstalled }
    let version = plugin.version ?? "unknown"
    guard plugin.name == Self.grokPluginName, plugin.source == grokPluginRoot.path, let installedRoot = grokInstalledRoot(plugin) else {
      return .repairNeeded(version: version)
    }
    if version != bundledVersion { return .updateAvailable(installed: version, bundled: bundledVersion) }
    guard stagedConfigurationMatches(.grok), grokConfigurationMatches(in: installedRoot) else { return .repairNeeded(version: version) }
    return .installed(version: version)
  }

  private func installGrok(executable: URL) throws {
    let plugins = try grokPlugins(executable: executable)
    let existing = plugins.first(where: isGrokTarget)
    if let existing {
      guard existing.source == grokPluginRoot.path, plugins.filter({ $0.repoKey == existing.repoKey }).count == 1 else {
        throw HarnessIntegrationError.commandFailed(
          "A different Session Logbook plugin is installed in Grok. Remove that plugin in Grok before installing this copy.")
      }
    }
    _ = try stage(.grok) {
      if let existing {
        // A linked install resolves its name from the staged manifest until uninstall finishes.
        _ = try checkedRun(executable, arguments: ["plugin", "uninstall", existing.name], timeout: Self.installationCommandTimeout)
      }
    }
    _ = try checkedRun(
      executable, arguments: ["plugin", "install", grokPluginRoot.path, "--trust"], timeout: Self.installationCommandTimeout)
    _ = try checkedRun(executable, arguments: ["plugin", "enable", Self.grokPluginName], timeout: Self.installationCommandTimeout)
    guard case .installed = try grokStatus(executable: executable) else {
      throw HarnessIntegrationError.commandFailed("Grok Build did not confirm the installed integration. Try Repair.")
    }
  }

  private func checkedRun(_ executable: URL, arguments: [String], timeout: TimeInterval = 20) throws -> CommandResult {
    let result = try runner.run(executable: executable, arguments: arguments, timeout: timeout)
    guard result.status == 0 else {
      let message = result.errorString.trimmingCharacters(in: .whitespacesAndNewlines)
      throw HarnessIntegrationError.commandFailed(
        message.isEmpty ? "\(executable.lastPathComponent) could not complete the request." : message)
    }
    return result
  }
}

@Observable @MainActor package final class HarnessIntegrationModel {
  private(set) var statuses = Dictionary(uniqueKeysWithValues: HarnessKind.allCases.map { ($0, HarnessIntegrationStatus.checking) })
  private let service: HarnessIntegrationService

  package init(service: HarnessIntegrationService) { self.service = service }

  func status(for harness: HarnessKind) -> HarnessIntegrationStatus { statuses[harness] ?? .checking }

  func refresh() async {
    for harness in HarnessKind.allCases where status(for: harness) != .installing {
      statuses[harness] = .checking
      do { statuses[harness] = try await Task.detached(priority: .utility) { [service] in try service.status(for: harness) }.value } catch {
        statuses[harness] = .failed(error.localizedDescription)
      }
    }
  }

  func install(_ harness: HarnessKind) {
    guard status(for: harness) != .installing else { return }
    statuses[harness] = .installing
    Task {
      do {
        try await Task.detached(priority: .userInitiated) { [service] in try service.install(harness) }.value
        statuses[harness] = try await Task.detached(priority: .utility) { [service] in try service.status(for: harness) }.value
      } catch { statuses[harness] = .failed(error.localizedDescription) }
    }
  }
}
