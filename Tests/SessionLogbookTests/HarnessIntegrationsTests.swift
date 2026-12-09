import Darwin
import Foundation
import LogbookCore
import XCTest

@testable import SessionLogbook

// The lock guards mutable call records and access returns copies; the Sendable response closure is immutable after initialization.
final class StubCommandRunner: CommandRunning, @unchecked Sendable {
  private let lock = NSLock()
  private var storedCalls: [[String]] = []
  private var storedTimeouts: [TimeInterval] = []
  let response: @Sendable (_ arguments: [String]) -> CommandResult

  init(response: @escaping @Sendable (_ arguments: [String]) -> CommandResult) { self.response = response }

  var calls: [[String]] { lock.withLock { storedCalls } }
  var timeouts: [TimeInterval] { lock.withLock { storedTimeouts } }

  func run(executable _: URL, arguments: [String], timeout: TimeInterval) throws -> CommandResult {
    lock.withLock {
      storedCalls.append(arguments)
      storedTimeouts.append(timeout)
    }
    return response(arguments)
  }
}

// This test-only subclass has no mutable state; its override delegates to FileManager.
private final class FailingReplacementFileManager: FileManager, @unchecked Sendable {
  override func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
    if sourceURL.lastPathComponent.hasPrefix(".Codex-") && !sourceURL.lastPathComponent.hasPrefix(".Codex-backup-")
      && destinationURL.lastPathComponent == "Codex"
    {
      throw NSError(domain: "SessionLogbookTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "Replacement failed"])
    }
    try super.moveItem(at: sourceURL, to: destinationURL)
  }
}

// This test-only subclass has no mutable state; its override delegates all other moves to FileManager.
private final class FailingBackupMoveFileManager: FileManager, @unchecked Sendable {
  override func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
    if sourceURL.lastPathComponent == "Codex" && destinationURL.lastPathComponent.hasPrefix(".Codex-backup-") {
      throw NSError(domain: "SessionLogbookTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "Backup move failed"])
    }
    try super.moveItem(at: sourceURL, to: destinationURL)
  }
}

// This test-only subclass has no mutable state; its override delegates all other moves to FileManager.
private final class FailingFirstInstallMoveFileManager: FileManager, @unchecked Sendable {
  override func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
    if sourceURL.lastPathComponent.hasPrefix(".Codex-") && destinationURL.lastPathComponent == "Codex" {
      throw NSError(domain: "SessionLogbookTests", code: 11, userInfo: [NSLocalizedDescriptionKey: "First install move failed"])
    }
    try super.moveItem(at: sourceURL, to: destinationURL)
  }
}

// This test-only subclass has no mutable state and delegates all other moves to FileManager.
private final class FailingReplacementAndRestoreFileManager: FileManager, @unchecked Sendable {
  override func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
    if destinationURL.lastPathComponent == "Codex"
      && (sourceURL.lastPathComponent.hasPrefix(".Codex-") || sourceURL.lastPathComponent.hasPrefix(".Codex-backup-"))
    {
      let restoring = sourceURL.lastPathComponent.hasPrefix(".Codex-backup-")
      throw NSError(
        domain: "SessionLogbookTests", code: restoring ? 9 : 7,
        userInfo: [NSLocalizedDescriptionKey: restoring ? "Restore failed" : "Replacement failed"])
    }
    try super.moveItem(at: sourceURL, to: destinationURL)
  }
}

// This test-only subclass fails only after the new tree has been moved into place.
private final class FailingBackupCleanupFileManager: FileManager, @unchecked Sendable {
  override func removeItem(at url: URL) throws {
    if url.lastPathComponent.hasPrefix(".Codex-backup-") {
      throw NSError(domain: "SessionLogbookTests", code: 8, userInfo: [NSLocalizedDescriptionKey: "Backup cleanup failed"])
    }
    try super.removeItem(at: url)
  }
}

// This test manager leaves the same partial temporary tree a failed filesystem copy can leave.
private final class FailingPartialCopyFileManager: FileManager, @unchecked Sendable {
  override func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
    if sourceURL.lastPathComponent == "Codex" && destinationURL.lastPathComponent.hasPrefix(".Codex-") {
      try super.createDirectory(at: destinationURL, withIntermediateDirectories: true)
      try Data("partial".utf8).write(to: destinationURL.appendingPathComponent("partial"))
      throw NSError(domain: "SessionLogbookTests", code: 12, userInfo: [NSLocalizedDescriptionKey: "Partial copy failed"])
    }
    try super.copyItem(at: sourceURL, to: destinationURL)
  }
}

// This test-only subclass has no mutable state and always returns the same result.
final class NoExecutableFileManager: FileManager, @unchecked Sendable { override func isExecutableFile(atPath _: String) -> Bool { false } }

// The lock protects probe snapshots; only the owned candidate is executable.
private final class RecordingExecutableFileManager: FileManager, @unchecked Sendable {
  private let lock = NSLock()
  private let candidate: String
  private var paths: [String] = []
  init(candidate: String) {
    self.candidate = candidate;
    super.init()
  }
  override func isExecutableFile(atPath path: String) -> Bool {
    lock.withLock {
      paths.append(path);
      return path == candidate
    }
  }
  var probes: [String] { lock.withLock { paths } }
}

final class HarnessIntegrationsTests: XCTestCase {
  func testExecutableResolutionUsesOwnedHomeFallbackAndRefusesWithoutHome() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let home = fixture.directory.appendingPathComponent("home")
    let bin = home.appendingPathComponent(".local/bin")
    let name = "session-logbook-owned-\(UUID().uuidString)"
    let executable = bin.appendingPathComponent(name)
    let runner = StubCommandRunner { _ in result(json: [:]) }
    for includeHome in [true, false] {
      var environment = ["PATH": fixture.bin.path]
      if includeHome { environment["HOME"] = home.path }
      let manager = RecordingExecutableFileManager(candidate: executable.path)
      let service = HarnessIntegrationService(
        resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: fixture.bundledVersion,
        environment: environment, runner: runner, fileManager: manager)
      XCTAssertTrue(manager.probes.isEmpty)
      XCTAssertEqual(service.findExecutable(named: name), includeHome ? executable : nil)
      let snapshot = manager.probes
      XCTAssertEqual(
        snapshot,
        ([fixture.bin.path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] + (includeHome ? [bin.path] : [])).map {
          URL(fileURLWithPath: $0).appendingPathComponent(name).path
        })
      XCTAssertEqual(manager.probes, snapshot)
    }
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testCommandRunnerRecordsArgumentsAndTimeoutsAsIndependentSnapshotsAndForwardsResponse() throws {
    let runner = StubCommandRunner { arguments in
      CommandResult(
        status: Int32(arguments.count), standardOutput: Data(arguments.joined(separator: "/").utf8), standardError: Data("stderr".utf8))
    }
    XCTAssertTrue(runner.calls.isEmpty)
    XCTAssertTrue(runner.timeouts.isEmpty)
    let first = try runner.run(executable: URL(fileURLWithPath: "/not-executed"), arguments: ["first"], timeout: 7)
    let calls = runner.calls
    let timeouts = runner.timeouts
    let second = try runner.run(executable: URL(fileURLWithPath: "/not-executed"), arguments: ["second", "argument"], timeout: 11)
    XCTAssertEqual(calls, [["first"]])
    XCTAssertEqual(timeouts, [7])
    XCTAssertEqual(runner.calls, [["first"], ["second", "argument"]])
    XCTAssertEqual(runner.timeouts, [7, 11])
    XCTAssertEqual(first.status, 1)
    XCTAssertEqual(first.standardOutput, Data("first".utf8))
    XCTAssertEqual(second.status, 2)
    XCTAssertEqual(second.standardOutput, Data("second/argument".utf8))
    XCTAssertEqual(second.standardError, Data("stderr".utf8))
  }

  func testTargetPluginIDWithOtherNameRefusesStatusAndInstallBeforeWrites() throws {
    try assertTargetPluginContradiction(["name": "other"], assertion: "Target ID with other name must fail plugin preflight")
  }

  func testTargetPluginIDWithForeignMarketplaceRefusesStatusAndInstallBeforeWrites() throws {
    for key in ["marketplaceName", "marketplace"] {
      try assertTargetPluginContradiction(
        [key: "foreign-marketplace"], assertion: "Target ID with foreign marketplace must fail plugin preflight")
    }
  }

  private func assertTargetPluginContradiction(_ metadata: [String: String], assertion: String) throws {
    for harness in [HarnessKind.codex, .claudeCode] {
      for idKey in ["pluginId", "id", "source"] {
        let fixture = try makeIntegrationFixture()
        let creation = try NativeDirectoryCreationIdentity(at: fixture.directory)
        defer { do { try creation.remove(at: fixture.directory) } catch { XCTFail("Integration fixture cleanup failed: \(error)") } }
        let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(harness)
        let sentinel = staged.appendingPathComponent("keep")
        try Data("preserve prior stage".utf8).write(to: sentinel)
        let inventory = { () throws -> [String: Data] in
          let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixture.staging, includingPropertiesForKeys: [.isDirectoryKey]))
          var entries: [String: Data] = [:]
          for case let url as URL in enumerator {
            entries[url.path] = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? Data() : Data(contentsOf: url)
          }
          return entries
        }
        let priorInventory = try inventory()
        let plugin = [idKey: HarnessIntegrationService.pluginID, "version": "0.1.0"].merging(metadata) { _, new in new }
        let bytes = try JSONSerialization.data(withJSONObject: ["installed": [plugin]])
        let pluginListArguments =
          harness == .codex ? ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] : ["plugin", "list", "--json"]
        let runner = StubCommandRunner { arguments in
          if arguments == pluginListArguments { return CommandResult(status: 0, standardOutput: bytes, standardError: Data()) }
          if arguments == ["plugin", "marketplace", "list", "--json"] {
            return result(json: [
              ["name": HarnessIntegrationService.marketplaceName, "root": staged.path, "source": "directory", "path": staged.path]
            ])
          }
          return result(json: [:])
        }
        let service = fixture.service(runner: runner)
        let context = "\(assertion), harness=\(harness.displayName), key=\(idKey)"
        for (operationName, operation) in [
          ("status", { try service.status(for: harness) as Any }), ("install", { try service.install(harness) as Any }),
        ] {
          XCTAssertThrowsError(try operation(), "\(context), operation=\(operationName)") { error in
            guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
            XCTAssertEqual(message, "\(harness.displayName) returned an unreadable plugin list.", "\(context), operation=\(operationName)")
          }
        }
        XCTAssertEqual(runner.calls, [pluginListArguments, pluginListArguments], context)
        XCTAssertEqual(try inventory(), priorInventory, "Contradictory target metadata must preserve every staged byte and entry")
      }
    }
  }

  func testSuccessfulReplacementCleansBackupAndPreservesDestinationAndUnrelatedSentinel() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: []) }
    let destination = try fixture.service(runner: runner).stage(.codex)
    let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let original = try Data(contentsOf: configuration)
    let sentinel = fixture.staging.appendingPathComponent("keep")
    try Data("sentinel".utf8).write(to: sentinel)
    let replacement = fixture.bin.appendingPathComponent("updated-mcp")
    try FileManager.default.copyItem(at: fixture.mcp, to: replacement)
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: replacement, bundledVersion: fixture.bundledVersion,
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: .default)
    XCTAssertEqual(try service.stage(.codex), destination)
    let updated = try Data(contentsOf: configuration)
    XCTAssertNotEqual(updated, original)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: updated) as? [String: Any])
    let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
    let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
    XCTAssertEqual(server["command"] as? String, replacement.path)
    XCTAssertEqual(try Data(contentsOf: sentinel), Data("sentinel".utf8))
    XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path)), Set(["Codex", "keep"]))
    XCTAssertTrue(runner.calls.isEmpty)
  }

  func testHarnessMetadataAndStatusPresentation() {
    XCTAssertEqual(HarnessKind.codex.displayName, "Codex")
    XCTAssertEqual(HarnessKind.claudeCode.executableName, "claude")
    XCTAssertEqual(HarnessKind.allCases.map(\.resourceDirectory), ["Codex", "ClaudeCode", "Grok"])
    XCTAssertEqual(HarnessIntegrationStatus.notInstalled.actionTitle, "Install")
    XCTAssertEqual(HarnessIntegrationStatus.updateAvailable(installed: "0.1", bundled: "0.2").actionTitle, "Update")
    XCTAssertEqual(HarnessIntegrationStatus.disabled(version: "0.1").actionTitle, "Enable")
    XCTAssertEqual(HarnessIntegrationStatus.repairNeeded(version: "0.1").actionTitle, "Repair")
    XCTAssertEqual(HarnessIntegrationStatus.installed(version: "0.1").detail, "Version 0.1")
    XCTAssertNil(HarnessIntegrationStatus.checking.actionTitle)
    XCTAssertEqual(HarnessIntegrationStatus.failed("Nope").detail, "Nope")
  }

  func testInstalledVersionParsesCodexAndClaudeShapes() {
    let codex: [String: Any] = [
      "installed": [["pluginId": "session-logbook@session-logbook-app", "name": "session-logbook", "version": "0.1.0"]]
    ]
    let claude: [[String: Any]] = [["name": "session-logbook", "marketplaceName": "session-logbook-app", "version": "0.2.0"]]
    let unrelated: [[String: Any]] = [["name": "another-plugin", "version": "1.0.0"]]
    XCTAssertEqual(HarnessIntegrationService.installedVersion(in: codex), "0.1.0")
    XCTAssertEqual(HarnessIntegrationService.installedVersion(in: claude), "0.2.0")
    XCTAssertNil(HarnessIntegrationService.installedVersion(in: unrelated))
    XCTAssertNil(HarnessIntegrationService.installedVersion(in: [["name": "session-logbook", "version": "8.0.0"]]))
    XCTAssertNil(
      HarnessIntegrationService.installedVersion(in: [["name": "session-logbook", "marketplaceName": "foreign", "version": "9.0.0"]]))
    XCTAssertNil(HarnessIntegrationService.installedVersion(in: [["pluginId": "session-logbook@another-marketplace", "version": "9.0.0"]]))
    XCTAssertNil(HarnessIntegrationService.installedVersion(in: ["installed": "invalid"]))
    XCTAssertEqual(HarnessIntegrationService.installedPlugin(in: [["id": HarnessIntegrationService.pluginID]])?.enabled, true)
    XCTAssertEqual(HarnessIntegrationService.installedVersion(in: ["installed": [["id": HarnessIntegrationService.pluginID]]]), "unknown")
  }

  func testCodexNativeSourceMetadataDoesNotBecomePluginIdentity() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let inventory: [String: Any] = [
      "installed": [
        [
          "pluginId": "other@remote", "name": "other", "marketplaceName": "remote", "version": "1.0", "enabled": true,
          "source": ["source": "remote", "id": "remote-plugin"],
        ],
        [
          "pluginId": HarnessIntegrationService.pluginID, "name": "session-logbook",
          "marketplaceName": HarnessIntegrationService.marketplaceName, "version": "0.1.0", "enabled": true, "installed": true,
          "source": ["source": "local", "path": fixture.staging.appendingPathComponent("Codex/plugins/session-logbook").path],
        ],
      ], "available": [],
    ]
    let inventoryResult = result(json: inventory)
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [
          "marketplaces": [
            ["name": HarnessIntegrationService.marketplaceName, "root": fixture.staging.appendingPathComponent("Codex").path]
          ]
        ])
      }
      return inventoryResult
    }
    let service = fixture.service(runner: runner)
    _ = try service.stage(.codex)
    XCTAssertEqual(try service.status(for: .codex), .installed(version: "0.1.0"))
    XCTAssertEqual(
      runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
    let target: [String: Any] = ["pluginId": HarnessIntegrationService.pluginID, "source": ["source": "local", "path": fixture.bin.path]]
    for malformed: Any in [NSNull(), 42, true, [], ""] {
      XCTAssertNil(HarnessIntegrationService.installedVersion(in: ["installed": [target.merging(["source": malformed]) { _, new in new }]]))
    }
    for conflict in [["id": "other@remote"], ["marketplaceName": "remote"], ["name": "other"]] {
      XCTAssertNil(HarnessIntegrationService.installedVersion(in: ["installed": [target.merging(conflict) { _, new in new }]]))
    }
    XCTAssertNil(
      HarnessIntegrationService.installedVersion(in: ["installed": [["source": ["source": "local", "path": fixture.bin.path]]]]))
  }

  func testStatusDetectsMissingInstalledAndUpdateStates() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installedRunner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [
          "marketplaces": [
            ["name": HarnessIntegrationService.marketplaceName, "installLocation": fixture.staging.appendingPathComponent("Codex").path]
          ]
        ])
      }
      return result(json: ["installed": [["pluginId": HarnessIntegrationService.pluginID, "version": "0.1.0"]]])
    }
    var service = fixture.service(runner: installedRunner)
    _ = try service.stage(.codex)
    XCTAssertEqual(try service.status(for: .codex), .installed(version: "0.1.0"))
    try FileManager.default.removeItem(at: fixture.staging.appendingPathComponent("Codex/plugins/session-logbook/.mcp.json"))
    XCTAssertEqual(try service.status(for: .codex), .repairNeeded(version: "0.1.0"))

    let oldRunner = StubCommandRunner { _ in
      result(json: [["name": "session-logbook", "marketplaceName": HarnessIntegrationService.marketplaceName, "version": "0.0.9"]])
    }
    service = fixture.service(runner: oldRunner)
    XCTAssertEqual(try service.status(for: .claudeCode), .updateAvailable(installed: "0.0.9", bundled: "0.1.0"))

    let emptyRunner = StubCommandRunner { _ in result(json: ["installed": []]) }
    service = fixture.service(runner: emptyRunner)
    XCTAssertEqual(try service.status(for: .codex), .notInstalled)

    let disabledRunner = StubCommandRunner { _ in
      result(json: ["installed": [["pluginId": HarnessIntegrationService.pluginID, "version": "0.1.0", "enabled": false]]])
    }
    service = fixture.service(runner: disabledRunner)
    XCTAssertEqual(try service.status(for: .codex), .disabled(version: "0.1.0"))

    XCTAssertNil(service.findExecutable(named: "definitely-not-a-session-logbook-harness"))
    let missingHarnessService = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: installedRunner, fileManager: NoExecutableFileManager())
    XCTAssertEqual(try missingHarnessService.status(for: .codex), .harnessNotFound)
  }

  func testStagingCopiesIntegrationAndSafelyReplacesMCPPath() throws {
    let fixture = try makeIntegrationFixture(mcpName: "session logbook \"mcp\"")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let service = fixture.service(runner: StubCommandRunner { _ in result(json: [:]) })
    let staged = try service.stage(.codex)
    let data = try Data(contentsOf: staged.appendingPathComponent("plugins/session-logbook/.mcp.json"))
    let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
    let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
    XCTAssertEqual(server["command"] as? String, fixture.mcp.path)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("__SESSION_LOGBOOK_MCP_PATH__"))
  }

  func testShippedIntegrationManifestsHooksAndMCPCommands() throws {
    let fixture = try makeIntegrationFixture(useAssembledBundle: true)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let macOSDirectory = fixture.resources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MacOS")
    XCTAssertTrue(FileManager.default.fileExists(atPath: macOSDirectory.appendingPathComponent("SessionLogbook").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: macOSDirectory.appendingPathComponent("session-logbook-mcp").path))
    let service = fixture.service(runner: StubCommandRunner { _ in result(json: [:]) })
    let assembledVersion = "9.8.7"
    let info = try XCTUnwrap(
      PropertyListSerialization.propertyList(
        from: Data(
          contentsOf: fixture.resources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")),
        format: nil) as? [String: Any])
    XCTAssertEqual(info["CFBundleShortVersionString"] as? String, assembledVersion)
    let codexManifest = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: Data(contentsOf: fixture.resources.appendingPathComponent("Codex/plugins/session-logbook/.codex-plugin/plugin.json")))
        as? [String: Any])
    let claudeManifest = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: Data(contentsOf: fixture.resources.appendingPathComponent("ClaudeCode/plugins/session-logbook/.claude-plugin/plugin.json")))
        as? [String: Any])
    let claudeMarketplace = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: Data(contentsOf: fixture.resources.appendingPathComponent("ClaudeCode/.claude-plugin/marketplace.json"))) as? [String: Any])
    XCTAssertEqual(codexManifest["version"] as? String, assembledVersion)
    XCTAssertEqual(claudeManifest["version"] as? String, assembledVersion)
    XCTAssertEqual((claudeMarketplace["plugins"] as? [[String: Any]])?.first?["version"] as? String, assembledVersion)
    for harness in [HarnessKind.codex, .claudeCode] {
      let staged = try service.stage(harness)
      let files = try XCTUnwrap(FileManager.default.enumerator(at: staged, includingPropertiesForKeys: nil)?.allObjects as? [URL])
      for file in files where file.pathExtension == "json" { _ = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) }
      let plugin = staged.appendingPathComponent("plugins/session-logbook")
      let marketplacePath: String
      let pluginManifestPath: String
      switch harness {
      case .grok: throw LogbookError.invalid("Grok direct plugin is tested separately")
      case .codex:
        marketplacePath = ".agents/plugins/marketplace.json"
        pluginManifestPath = ".codex-plugin/plugin.json"
      case .claudeCode:
        marketplacePath = ".claude-plugin/marketplace.json"
        pluginManifestPath = ".claude-plugin/plugin.json"
      }
      let marketplace = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: staged.appendingPathComponent(marketplacePath))) as? [String: Any])
      XCTAssertEqual(marketplace["name"] as? String, HarnessIntegrationService.marketplaceName)
      let entries = try XCTUnwrap(marketplace["plugins"] as? [[String: Any]])
      let entry = try XCTUnwrap(entries.first)
      XCTAssertEqual(entries.map { $0["name"] as? String }, ["session-logbook"])
      let manifest = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent(pluginManifestPath))) as? [String: Any])
      XCTAssertEqual(manifest["name"] as? String, "session-logbook")
      XCTAssertEqual(manifest["version"] as? String, service.bundledVersion)
      switch harness {
      case .grok: throw LogbookError.invalid("Grok direct plugin is tested separately")
      case .codex:
        XCTAssertEqual(entries.map { ($0["source"] as? [String: Any])?["path"] as? String }, ["./plugins/session-logbook"])
        let source = try XCTUnwrap(entry["source"] as? [String: Any])
        XCTAssertEqual(source["source"] as? String, "local")
        XCTAssertEqual(source["path"] as? String, "./plugins/session-logbook")
        XCTAssertEqual(manifest["mcpServers"] as? String, "./.mcp.json")
      case .claudeCode:
        XCTAssertEqual(entries.map { $0["source"] as? String }, ["./plugins/session-logbook"])
        XCTAssertEqual(entries.map { $0["version"] as? String }, [service.bundledVersion])
        XCTAssertEqual(entry["source"] as? String, "./plugins/session-logbook")
        XCTAssertEqual(entry["version"] as? String, service.bundledVersion)
      }
      let hooks = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("hooks/hooks.json"))) as? [String: Any])
      let events = try XCTUnwrap(hooks["hooks"] as? [String: Any])
      XCTAssertEqual(Set(events.keys), ["PostToolUse"])
      let postToolUse = try XCTUnwrap(events["PostToolUse"] as? [[String: Any]])
      XCTAssertEqual(postToolUse.count, 1)
      let expectedMatcher: String
      let expectedServer: String
      let expectedHarness: String
      switch harness {
      case .grok: throw LogbookError.invalid("Grok direct plugin is tested separately")
      case .codex:
        expectedMatcher = "Bash|Edit|Write|apply_patch|register_work$"
        expectedServer = "session-logbook"
        expectedHarness = "codex"
      case .claudeCode:
        expectedMatcher = "Bash|Edit|Write|NotebookEdit|mcp__plugin_session-logbook_session-logbook__register_work$"
        expectedServer = "plugin:session-logbook:session-logbook"
        expectedHarness = "claude-code"
      }
      XCTAssertEqual(postToolUse.first?["matcher"] as? String, expectedMatcher)
      XCTAssertEqual((postToolUse.first?["hooks"] as? [[String: Any]])?.count, 1)
      let hook = try XCTUnwrap((postToolUse.first?["hooks"] as? [[String: Any]])?.first)
      XCTAssertEqual(hook["type"] as? String, "mcp_tool")
      XCTAssertEqual(hook["server"] as? String, expectedServer)
      XCTAssertEqual(hook["tool"] as? String, "observe_activity")
      XCTAssertEqual(hook["timeout"] as? Int, 5)
      let configuration = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent(".mcp.json"))) as? [String: Any])
      if harness == .claudeCode {
        // hooks.json and the test's expectedServer and expectedMatcher are hand-written, so one wrong name can sit in both and still agree.
        // Claude Code names a plugin's MCP tools mcp__plugin_<plugin>_<server>__<tool>, and an mcp_tool hook addresses that server
        // as plugin:<plugin>:<server>. So the hook's server must be the one built from the plugin's manifest name and its .mcp.json
        // server key, and the matcher must name register_work under the hook's server, its colons written as underscores. This
        // holds for names made of ASCII letters, digits, _ and -, which Claude Code keeps unchanged.
        let pluginName = try XCTUnwrap(manifest["name"] as? String)
        XCTAssertEqual(configuration.count, 1)
        let serverKey = try XCTUnwrap(configuration.keys.first)
        let hookServer = try XCTUnwrap(hook["server"] as? String)
        XCTAssertEqual(hookServer, "plugin:\(pluginName):\(serverKey)")
        let registrationAlternative = "mcp__" + hookServer.replacingOccurrences(of: ":", with: "_") + "__register_work$"
        let matcher = try XCTUnwrap(postToolUse.first?["matcher"] as? String)
        XCTAssertTrue(
          matcher.split(separator: "|").map(String.init).contains(registrationAlternative),
          "The matcher must name the register_work tool Claude Code generates for the server the hook calls")
      }
      let input = try XCTUnwrap(hook["input"] as? [String: Any])
      XCTAssertEqual(input["sessionId"] as? String, "${session_id}")
      XCTAssertEqual(input["harness"] as? String, expectedHarness)
      XCTAssertEqual(input["workingDirectory"] as? String, "${cwd}")
      XCTAssertEqual(input["event"] as? String, "${tool_name}")

      let server: [String: Any]
      switch harness {
      case .grok: throw LogbookError.invalid("Grok direct plugin is tested separately")
      case .codex:
        let servers = try XCTUnwrap(configuration["mcpServers"] as? [String: Any])
        server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
      case .claudeCode: server = try XCTUnwrap(configuration["session-logbook"] as? [String: Any])
      }
      XCTAssertEqual(server["command"] as? String, fixture.mcp.path)
    }
  }

  func testFailedBackupMovePreservesTheWorkingIntegrationWithoutPartialStaging() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let original = try fixture.service(runner: runner).stage(.codex)
    let configuration = original.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let originalBytes = try Data(contentsOf: configuration)
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingBackupMoveFileManager())
    XCTAssertThrowsError(try service.stage(.codex)) { error in
      XCTAssertEqual((error as NSError).domain, "SessionLogbookTests")
      XCTAssertEqual((error as NSError).code, 10)
    }
    XCTAssertEqual(try Data(contentsOf: configuration), originalBytes)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path), ["Codex"])
  }

  func testPartialCopyFailurePreservesDestinationAndRemovesOnlyOwnStage() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let destination = try fixture.service(runner: runner).stage(.codex)
    let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let originalBytes = try Data(contentsOf: configuration)
    let unrelated = fixture.staging.appendingPathComponent("keep")
    try Data("keep".utf8).write(to: unrelated)
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingPartialCopyFileManager())
    XCTAssertThrowsError(try service.stage(.codex)) { error in
      XCTAssertEqual((error as NSError).domain, "SessionLogbookTests")
      XCTAssertEqual((error as NSError).code, 12)
    }
    XCTAssertEqual(try Data(contentsOf: configuration), originalBytes)
    XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
    XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path)), Set(["Codex", "keep"]))
  }

  func testFailedFirstInstallMoveLeavesNoDestinationOrTemporaryTree() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingFirstInstallMoveFileManager())
    XCTAssertThrowsError(try service.stage(.codex)) { error in
      XCTAssertEqual((error as NSError).domain, "SessionLogbookTests")
      XCTAssertEqual((error as NSError).code, 11)
    }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path), [])
  }

  func testFailedReplacementRestoresTheWorkingIntegration() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let original = try fixture.service(runner: runner).stage(.codex)
    let configuration = original.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let originalBytes = try Data(contentsOf: configuration)
    let failingService = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingReplacementFileManager())
    XCTAssertThrowsError(try failingService.stage(.codex)) { error in
      XCTAssertEqual((error as NSError).domain, "SessionLogbookTests")
      XCTAssertEqual((error as NSError).code, 7)
    }
    XCTAssertEqual(try Data(contentsOf: configuration), originalBytes)
  }

  func testFailedReplacementAndRestoreKeepsOriginalBackup() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let original = try fixture.service(runner: runner).stage(.codex)
    let originalBytes = try Data(contentsOf: original.appendingPathComponent("plugins/session-logbook/.mcp.json"))
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: fixture.mcp, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingReplacementAndRestoreFileManager())
    XCTAssertThrowsError(try service.stage(.codex)) { error in
      XCTAssertTrue(error.localizedDescription.contains("Could not restore the previous Codex integration: Restore failed"))
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, "SessionLogbookTests")
      XCTAssertEqual(wrapped.code, 9)
      let restore = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
      XCTAssertEqual(restore?.domain, "SessionLogbookTests")
      XCTAssertEqual(restore?.code, 9)
      XCTAssertEqual(restore?.localizedDescription, "Restore failed")
      let causes = wrapped.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError]
      XCTAssertEqual(causes?.map(\.domain), ["SessionLogbookTests", "SessionLogbookTests"])
      XCTAssertEqual(causes?.map(\.code), [9, 7], "Replacement error must remain alongside restore failure")
      XCTAssertEqual(causes?.map(\.localizedDescription), ["Restore failed", "Replacement failed"])
    }
    let backups = try FileManager.default.contentsOfDirectory(at: fixture.staging, includingPropertiesForKeys: nil).filter {
      $0.lastPathComponent.hasPrefix(".Codex-backup-")
    }
    XCTAssertEqual(backups.count, 1)
    XCTAssertEqual(
      try Data(contentsOf: XCTUnwrap(backups.first).appendingPathComponent("plugins/session-logbook/.mcp.json")), originalBytes)
  }

  func testBackupCleanupFailureDoesNotMisreportSuccessfulReplacement() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in result(json: [:]) }
    let original = try fixture.service(runner: runner).stage(.codex)
    let configuration = original.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let oldBytes = try Data(contentsOf: configuration)
    let updatedMCP = fixture.directory.appendingPathComponent("updated-mcp")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: updatedMCP)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: updatedMCP.path)
    let service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: updatedMCP, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: FailingBackupCleanupFileManager())

    XCTAssertEqual(try service.stage(.codex), original)
    let updatedBytes = try Data(contentsOf: configuration)
    XCTAssertNotEqual(updatedBytes, oldBytes)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: updatedBytes) as? [String: Any])
    let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
    let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
    XCTAssertEqual(server["command"] as? String, updatedMCP.path)
  }

  func testMalformedStagedJSONKeepsInstalledIntegrationAndSkipsInstall() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      result(json: arguments == ["plugin", "marketplace", "list", "--json"] ? ["marketplaces": []] : ["installed": []])
    }
    let probe = StubCommandRunner { _ in result(json: [:]) }
    var service = fixture.service(runner: runner)
    service.resourceDirectoryEnumerator = { root, fileManager in
      _ = try? probe.run(executable: fixture.mcp, arguments: [canonicalPath(root)])
      return fileManager.enumerator(at: root, includingPropertiesForKeys: nil)
    }
    let destination = try service.stage(.codex)
    let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let original = try Data(contentsOf: configuration)
    let manifest = fixture.resources.appendingPathComponent("Codex/plugins/session-logbook/.codex-plugin/plugin.json")
    try Data("{".utf8).write(to: manifest)
    XCTAssertEqual(try Data(contentsOf: manifest), Data("{".utf8))

    XCTAssertThrowsError(try service.install(.codex)) { error in
      let parsingError = error as NSError
      XCTAssertEqual(parsingError.domain, NSCocoaErrorDomain)
      XCTAssertEqual(parsingError.code, 3840)
      guard let stagedPath = probe.calls.last?.first else { return XCTFail("Missing validation root") }
      let resource = URL(fileURLWithPath: stagedPath, isDirectory: true).appendingPathComponent(
        "plugins/session-logbook/.codex-plugin/plugin.json")
      XCTAssertTrue(parsingError.localizedDescription.hasPrefix("Could not validate staged JSON resource at \(resource.absoluteString):"))
      let cause = parsingError.userInfo[NSUnderlyingErrorKey] as? NSError
      XCTAssertEqual(cause?.domain, NSCocoaErrorDomain)
      XCTAssertEqual(cause?.code, 3840)
      XCTAssertEqual(cause?.userInfo[NSDebugDescriptionErrorKey] as? String, parsingError.userInfo[NSDebugDescriptionErrorKey] as? String)
      XCTAssertEqual(
        parsingError.localizedDescription,
        "Could not validate staged JSON resource at \(resource.absoluteString): \(cause?.localizedDescription ?? "missing parsing cause")")
    }
    XCTAssertEqual(try Data(contentsOf: configuration), original)
    XCTAssertEqual(
      runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
  }

  func testValidationEnumeratorFailureAfterMCPReplacementPreservesDestinationAndRemovesOnlyOwnStage() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      result(json: arguments == ["plugin", "marketplace", "list", "--json"] ? ["marketplaces": []] : ["installed": []])
    }
    let destination = try fixture.service(runner: runner).stage(.codex)
    let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let originalBytes = try Data(contentsOf: configuration)
    let destinationSentinel = destination.appendingPathComponent("keep")
    let destinationSentinelBytes = Data("preserve destination sentinel".utf8)
    try destinationSentinelBytes.write(to: destinationSentinel)
    let unrelated = fixture.staging.appendingPathComponent(".Codex-unrelated", isDirectory: true)
    try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
    let unrelatedSentinel = unrelated.appendingPathComponent("keep")
    let unrelatedSentinelBytes = Data("preserve unrelated sentinel".utf8)
    try unrelatedSentinelBytes.write(to: unrelatedSentinel)
    let replacement = fixture.bin.appendingPathComponent("replacement-mcp")
    try FileManager.default.copyItem(at: fixture.mcp, to: replacement)
    let sourceConfiguration = fixture.resources.appendingPathComponent("Codex/plugins/session-logbook/.mcp.json")
    let sourceBytes = try Data(contentsOf: sourceConfiguration)
    XCTAssertTrue(String(decoding: sourceBytes, as: UTF8.self).contains("__SESSION_LOGBOOK_MCP_PATH__"))
    let validationProbe = StubCommandRunner { _ in result(json: [:]) }
    let replacementProbe = StubCommandRunner { _ in result(json: [:]) }
    var service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: replacement, bundledVersion: fixture.bundledVersion,
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: .default)
    service.resourceDirectoryEnumerator = { root, fileManager in
      if replacementProbe.calls.isEmpty {
        _ = try? replacementProbe.run(executable: replacement, arguments: [root.path])
        return fileManager.enumerator(at: root, includingPropertiesForKeys: nil)
      }
      _ = try? validationProbe.run(executable: replacement, arguments: [root.path])
      XCTAssertEqual(root.deletingLastPathComponent(), fixture.staging)
      XCTAssertTrue(root.lastPathComponent.hasPrefix(".Codex-"))
      do {
        let bytes = try Data(contentsOf: root.appendingPathComponent("plugins/session-logbook/.mcp.json"))
        XCTAssertNotEqual(bytes, sourceBytes)
        XCTAssertNotEqual(bytes, originalBytes)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("__SESSION_LOGBOOK_MCP_PATH__"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, replacement.path)
      } catch { XCTFail("Expected successful MCP placeholder replacement before validation: \(error)") }
      return nil
    }

    XCTAssertThrowsError(try service.install(.codex), "Validation enumeration failure must abort installation") { error in
      guard case HarnessIntegrationError.missingResources = error else { return XCTFail("Wrong error: \(error)") }
    }
    XCTAssertEqual(validationProbe.calls.count, 1)
    let temporaryPath = try XCTUnwrap(validationProbe.calls.first?.first)
    XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryPath))
    XCTAssertEqual(try Data(contentsOf: configuration), originalBytes)
    XCTAssertEqual(try Data(contentsOf: destinationSentinel), destinationSentinelBytes)
    XCTAssertEqual(try Data(contentsOf: unrelatedSentinel), unrelatedSentinelBytes)
    XCTAssertEqual(try Data(contentsOf: sourceConfiguration), sourceBytes)
    XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path)), Set(["Codex", ".Codex-unrelated"]))
    XCTAssertEqual(
      runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
  }

  func testMissingOrUnchangedMCPPlaceholderKeepsInstalledIntegrationAndSkipsInstall() throws {
    for removeConfiguration in [false, true] {
      let fixture = try makeIntegrationFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let runner = StubCommandRunner { arguments in
        result(json: arguments == ["plugin", "marketplace", "list", "--json"] ? ["marketplaces": []] : ["installed": []])
      }
      let service = fixture.service(runner: runner)
      let destination = try service.stage(.codex)
      let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
      let original = try Data(contentsOf: configuration)
      let source = fixture.resources.appendingPathComponent("Codex/plugins/session-logbook/.mcp.json")
      if removeConfiguration {
        try FileManager.default.removeItem(at: source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
      } else {
        let contents = try String(contentsOf: source, encoding: .utf8)
        try contents.replacingOccurrences(of: "__SESSION_LOGBOOK_MCP_PATH__", with: "/usr/bin/false").write(
          to: source, atomically: true, encoding: .utf8)
        XCTAssertFalse(try String(contentsOf: source, encoding: .utf8).contains("__SESSION_LOGBOOK_MCP_PATH__"))
      }

      XCTAssertThrowsError(try service.install(.codex)) { error in
        guard case HarnessIntegrationError.missingResources = error else { return XCTFail("Wrong error: \(error)") }
      }
      XCTAssertEqual(try Data(contentsOf: configuration), original)
      XCTAssertEqual(
        runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
    }
  }

  func testLegacyMCPRemovalFailureIsReported() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] { return result(json: ["marketplaces": []]) }
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["mcp", "remove", "session-logbook"] {
        return CommandResult(status: 1, standardOutput: Data(), standardError: Data("Permission denied".utf8))
      }
      return result(json: [:])
    }
    XCTAssertThrowsError(try fixture.service(runner: runner).install(.codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Permission denied")
    }
  }

  func testLegacyMCPRemovalEmptyFailureHasContext() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] { return result(json: ["marketplaces": []]) }
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["mcp", "remove", "session-logbook"] {
        return CommandResult(status: 1, standardOutput: Data(), standardError: Data())
      }
      return result(json: [:])
    }
    XCTAssertThrowsError(try fixture.service(runner: runner).install(.codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Could not remove the older standalone Session Logbook MCP registration.")
    }
  }

  func testLegacyMCPRemovalAcceptsOnlyNamedRegistrationAbsence() throws {
    let fixture = try makeIntegrationFixture()
    let creation = try NativeDirectoryCreationIdentity(at: fixture.directory)
    defer { do { try creation.remove(at: fixture.directory) } catch { XCTFail("Integration fixture cleanup failed: \(error)") } }
    let cases: [(message: String, succeeds: Bool)] = [
      ("MCP server 'session-logbook' not found", true), ("No MCP server named session-logbook", true),
      ("MCP server 'session-logbook' does not exist", true), ("Not found", false), ("MCP server 'another-server' not found", false),
      ("session-logbook is installed; another server not found", false), ("No MCP server configured", false),
      ("MCP server other-session-logbook not found", false), ("No MCP server named session-logbook-backup", false),
      ("No MCP server called session-logbook", true), ("No MCP server called another-server", false),
      ("No MCP server called session-logbook-backup", false), ("No MCP server named 'session-logbook.backup'", false),
      ("No MCP server named session-logbook.backup", false), ("No MCP server called \"session-logbook.backup\"", false),
      ("No MCP server called session-logbook.backup", false),
    ]
    for testCase in cases {
      for stdoutOnly in [false, true] {
        let runner = StubCommandRunner { arguments in
          if arguments == ["plugin", "marketplace", "list", "--json"] { return result(json: ["marketplaces": []]) }
          if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
          if arguments == ["mcp", "remove", "session-logbook"] {
            return CommandResult(
              status: 1, standardOutput: stdoutOnly ? Data(testCase.message.utf8) : Data(),
              standardError: stdoutOnly ? Data() : Data(testCase.message.utf8))
          }
          return result(json: [:])
        }
        if testCase.succeeds {
          XCTAssertNoThrow(
            try fixture.service(runner: runner).install(.codex),
            "Named legacy absence must succeed stdoutOnly=\(stdoutOnly): \(testCase.message)")
        } else {
          XCTAssertThrowsError(try fixture.service(runner: runner).install(.codex), testCase.message) { error in
            guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
            XCTAssertEqual(
              message, stdoutOnly ? "Could not remove the older standalone Session Logbook MCP registration." : testCase.message)
          }
        }
        XCTAssertEqual(runner.calls.filter { $0 == ["mcp", "remove", "session-logbook"] }.count, 1, testCase.message)
        XCTAssertEqual(runner.calls.last, ["mcp", "remove", "session-logbook"], testCase.message)
      }
    }
  }

  func testCodexInstallAddsMarketplaceAndReplacesStandaloneRegistration() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] { return result(json: ["marketplaces": []]) }
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
      return result(json: [:])
    }
    try fixture.service(runner: runner).install(.codex)
    XCTAssertTrue(runner.calls.contains { $0.prefix(3) == ["plugin", "marketplace", "add"] })
    XCTAssertTrue(runner.calls.contains(["plugin", "add", HarnessIntegrationService.pluginID, "--json"]))
    XCTAssertTrue(runner.calls.contains(["mcp", "remove", "session-logbook"]))
  }

  func testInstalledCodexPluginIsRemovedBeforeAddAndRemovalFailureStopsInstall() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installed: @Sendable (_ arguments: [String]) -> CommandResult = { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] {
        return result(json: ["installed": [["pluginId": HarnessIntegrationService.pluginID, "version": "0.1.0"]]])
      }
      if arguments == ["plugin", "marketplace", "list", "--json"] { return result(json: ["marketplaces": []]) }
      return result(json: [:])
    }
    let successful = StubCommandRunner(response: installed)
    try fixture.service(runner: successful).install(.codex)
    let remove = ["plugin", "remove", HarnessIntegrationService.pluginID, "--json"]
    let add = ["plugin", "add", HarnessIntegrationService.pluginID, "--json"]
    let removeIndex = try XCTUnwrap(successful.calls.firstIndex(of: remove))
    let addIndex = try XCTUnwrap(successful.calls.firstIndex(of: add))
    XCTAssertLessThan(removeIndex, addIndex)
    XCTAssertEqual(successful.timeouts[removeIndex], 120)

    let failing = StubCommandRunner { arguments in
      if arguments == remove { return CommandResult(status: 7, standardOutput: Data(), standardError: Data("Removal refused".utf8)) }
      return installed(arguments)
    }
    XCTAssertThrowsError(try fixture.service(runner: failing).install(.codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.contains("Removal refused"))
    }
    XCTAssertTrue(failing.calls.contains(remove))
    XCTAssertFalse(failing.calls.contains(add))
  }

  func testClaudeUpdateReusesMarketplaceAndUpdatesInstalledPlugin() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [
          [
            "name": HarnessIntegrationService.marketplaceName, "source": "directory",
            "path": fixture.staging.appendingPathComponent("ClaudeCode").path,
          ]
        ])
      }
      if arguments == ["plugin", "list", "--json"] {
        return result(json: [["name": "session-logbook", "marketplaceName": HarnessIntegrationService.marketplaceName, "version": "0.0.9"]])
      }
      return result(json: [:])
    }
    let service = fixture.service(runner: runner)
    _ = try service.stage(.claudeCode)
    try service.install(.claudeCode)
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"],
        ["plugin", "update", HarnessIntegrationService.pluginID, "--scope", "user"],
        ["mcp", "remove", "session-logbook", "--scope", "user"],
      ])
    XCTAssertEqual(runner.calls.count { $0 == ["plugin", "marketplace", "list", "--json"] }, 1)
    let updateIndex = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "update", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(runner.timeouts[updateIndex], 120)
    XCTAssertTrue(runner.calls.contains(["mcp", "remove", "session-logbook", "--scope", "user"]))
  }

  func testClaudeChangedRootVerifiesPostAddBeforeInstallingTarget() throws {
    for retainedOldRoot in [false, true] {
      let fixture = try makeIntegrationFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let added = fixture.directory.appendingPathComponent("marketplace-added")
      let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
      let oldRoot = "/cached/old-root"
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] {
          return result(json: [
            ["id": HarnessIntegrationService.pluginID, "version": "0.1.0"],
            ["id": "other@foreign-marketplace", "version": "1.0.0", "enabled": true],
          ])
        }
        if arguments == ["plugin", "marketplace", "list", "--json"] {
          let location = FileManager.default.fileExists(atPath: added.path) && !retainedOldRoot ? expectedRoot : oldRoot
          return result(json: [
            ["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": location, "installLocation": expectedRoot]
          ])
        }
        if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: added) }
        return result(json: [:])
      }
      let service = fixture.service(runner: runner)
      _ = try service.stage(.claudeCode)
      if retainedOldRoot {
        XCTAssertThrowsError(try service.install(.claudeCode)) { error in
          guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
          XCTAssertTrue(message.contains("retained a different marketplace location"))
        }
      } else {
        try service.install(.claudeCode)
      }
      let remove = ["plugin", "marketplace", "remove", HarnessIntegrationService.marketplaceName, "--scope", "user"]
      let add = ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"]
      let list = ["plugin", "marketplace", "list", "--json"]
      let removeIndex = try XCTUnwrap(runner.calls.firstIndex(of: remove))
      let addIndex = try XCTUnwrap(runner.calls.firstIndex(of: add))
      let readIndexes = runner.calls.indices.filter { runner.calls[$0] == list }
      guard readIndexes.count == 2 else { return XCTFail("Expected a second marketplace read after add") }
      XCTAssertLessThan(readIndexes[0], removeIndex)
      XCTAssertLessThan(removeIndex, addIndex)
      XCTAssertLessThan(addIndex, readIndexes[1])
      XCTAssertEqual(runner.timeouts[removeIndex], 120)
      XCTAssertEqual(runner.timeouts[addIndex], 120)
      XCTAssertEqual(runner.timeouts[readIndexes[1]], 20)
      let pluginWrites = runner.calls.filter { $0.count > 1 && $0[0] == "plugin" && ["install", "update", "uninstall"].contains($0[1]) }
      XCTAssertEqual(pluginWrites, retainedOldRoot ? [] : [["plugin", "install", HarnessIntegrationService.pluginID, "--scope", "user"]])
      if !retainedOldRoot {
        let installIndex = try XCTUnwrap(runner.calls.firstIndex(of: pluginWrites[0]))
        XCTAssertLessThan(readIndexes[1], installIndex)
        XCTAssertEqual(runner.timeouts[installIndex], 120)
      }
    }
  }

  func testClaudePostAddCacheMatchCannotReplaceDeclaredSourceCheck() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let added = fixture.directory.appendingPathComponent("marketplace-added")
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        let source =
          FileManager.default.fileExists(atPath: added.path)
          ? ["source": "github", "repo": "other/marketplace", "installLocation": expectedRoot]
          : ["source": "directory", "path": "/cached/old-root", "installLocation": expectedRoot]
        return result(json: [["name": HarnessIntegrationService.marketplaceName].merging(source) { _, new in new }])
      }
      if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: added) }
      return result(json: [:])
    }
    XCTAssertThrowsError(try fixture.service(runner: runner).install(.claudeCode)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.contains("retained a different marketplace location"))
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: added.path))
    XCTAssertEqual(runner.calls.count { $0 == ["plugin", "marketplace", "list", "--json"] }, 2)
    XCTAssertFalse(runner.calls.contains { $0.count > 1 && $0[0] == "plugin" && ["install", "update", "uninstall"].contains($0[1]) })
  }

  func testClaudeDistinctSupportedSourceRepairsThenInstalls() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let added = fixture.directory.appendingPathComponent("marketplace-added")
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        let source =
          FileManager.default.fileExists(atPath: added.path)
          ? ["source": "directory", "path": expectedRoot, "installLocation": "/different/cache"]
          : ["source": "github", "repo": "other/marketplace", "installLocation": expectedRoot]
        return result(json: [["name": HarnessIntegrationService.marketplaceName].merging(source) { _, new in new }])
      }
      if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: added) }
      return result(json: [:])
    }
    try fixture.service(runner: runner).install(.claudeCode)
    let remove = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "marketplace", "remove", HarnessIntegrationService.marketplaceName, "--scope", "user"]))
    let add = try XCTUnwrap(runner.calls.firstIndex(of: ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"]))
    let lists = runner.calls.indices.filter { runner.calls[$0] == ["plugin", "marketplace", "list", "--json"] }
    let install = try XCTUnwrap(runner.calls.firstIndex(of: ["plugin", "install", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(lists.count, 2)
    XCTAssertLessThan(lists[0], remove)
    XCTAssertLessThan(remove, add)
    XCTAssertLessThan(add, lists[1])
    XCTAssertLessThan(lists[1], install)
  }

  func testClaudeMatchingSourceRootUpdatesWithOtherDedicatedMarketplacePlugin() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode")
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] {
        return result(json: [
          ["id": HarnessIntegrationService.pluginID, "version": "0.0.9"], ["id": "other@session-logbook-app", "version": "1.0.0"],
        ])
      }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": expectedRoot.path]])
      }
      return result(json: [:])
    }
    let service = fixture.service(runner: runner)
    let staged = try service.stage(.claudeCode)
    let configuration = staged.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let original = try Data(contentsOf: configuration)
    let servers = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
    let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
    XCTAssertEqual(server["command"] as? String, fixture.mcp.path)

    XCTAssertNoThrow(try service.install(.claudeCode))
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"],
        ["plugin", "update", HarnessIntegrationService.pluginID, "--scope", "user"],
        ["mcp", "remove", "session-logbook", "--scope", "user"],
      ])
    XCTAssertFalse(runner.calls.contains { $0.prefix(3) == ["plugin", "marketplace", "remove"] })
    XCTAssertFalse(runner.calls.contains { $0.prefix(3) == ["plugin", "marketplace", "add"] })
    XCTAssertEqual(try Data(contentsOf: configuration), original)
  }

  func testCodexChangedRootRepairsWithOtherDedicatedMarketplacePlugin() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let expectedRoot = fixture.staging.appendingPathComponent("Codex")
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] {
        return result(json: [
          ["id": HarnessIntegrationService.pluginID, "version": "0.1.0"], ["id": "other@session-logbook-app", "version": "1.0.0"],
        ])
      }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [["name": HarnessIntegrationService.marketplaceName, "root": "/cached/old-root"]])
      }
      return result(json: [:])
    }
    XCTAssertNoThrow(try fixture.service(runner: runner).install(.codex), "Codex changed-root repair must allow another marketplace plugin")
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"],
        ["plugin", "marketplace", "remove", HarnessIntegrationService.marketplaceName],
        ["plugin", "marketplace", "add", expectedRoot.path], ["plugin", "remove", HarnessIntegrationService.pluginID, "--json"],
        ["plugin", "add", HarnessIntegrationService.pluginID, "--json"], ["mcp", "remove", "session-logbook"],
      ])
    let configuration = try Data(contentsOf: expectedRoot.appendingPathComponent("plugins/session-logbook/.mcp.json"))
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: configuration) as? [String: Any])
    let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
    let server = try XCTUnwrap(servers["session-logbook"] as? [String: Any])
    XCTAssertEqual(server["command"] as? String, fixture.mcp.path)
  }

  func testClaudeOtherMarketplacePluginRefusesRepairBeforeStage() throws {
    let otherPlugins = [
      ["id": "other@session-logbook-app"], ["name": "other", "marketplaceName": HarnessIntegrationService.marketplaceName],
      ["name": "other", "marketplace": HarnessIntegrationService.marketplaceName],
    ]
    for otherPlugin in otherPlugins {
      let fixture = try makeIntegrationFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
      let sentinelFile = staged.appendingPathComponent(".claude-plugin/marketplace.json")
      let sentinel = Data("preserve prior Claude stage".utf8)
      try sentinel.write(to: sentinelFile)
      let inventory = { () throws -> [String: Data] in
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixture.staging, includingPropertiesForKeys: [.isDirectoryKey]))
        var entries: [String: Data] = [:]
        for case let url as URL in enumerator {
          entries[url.path] = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? Data() : Data(contentsOf: url)
        }
        return entries
      }
      let priorInventory = try inventory()
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] {
          return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0"], otherPlugin])
        }
        return result(json: [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": "/cached/old-root"]])
      }
      XCTAssertThrowsError(try fixture.service(runner: runner).install(.claudeCode)) { error in
        guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
        XCTAssertTrue(message.contains("other plugins"))
      }
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"]])
      XCTAssertEqual(try Data(contentsOf: sentinelFile), sentinel)
      XCTAssertEqual(try inventory(), priorInventory)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path), ["ClaudeCode"])
    }
  }

  func testFirstPlaceholderEnumeratorFailurePreservesStageAndSkipsPluginWrites() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      result(json: arguments == ["plugin", "marketplace", "list", "--json"] ? ["marketplaces": []] : ["installed": []])
    }
    let destination = try fixture.service(runner: runner).stage(.codex)
    let configuration = destination.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let originalBytes = try Data(contentsOf: configuration)
    let sentinel = destination.appendingPathComponent("keep")
    let sentinelBytes = Data("destination sentinel".utf8)
    try sentinelBytes.write(to: sentinel)
    let unrelated = fixture.staging.appendingPathComponent(".Codex-unrelated")
    try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
    let unrelatedFile = unrelated.appendingPathComponent("keep")
    let unrelatedBytes = Data("unrelated sentinel".utf8)
    try unrelatedBytes.write(to: unrelatedFile)
    let probe = StubCommandRunner { _ in result(json: [:]) }
    var service = fixture.service(runner: runner)
    service.resourceDirectoryEnumerator = { root, fileManager in
      let first = probe.calls.isEmpty
      _ = try? probe.run(executable: fixture.mcp, arguments: [root.path])
      return first ? nil : fileManager.enumerator(at: root, includingPropertiesForKeys: nil)
    }
    XCTAssertThrowsError(try service.install(.codex)) { error in
      guard case HarnessIntegrationError.missingResources = error else { return XCTFail("Wrong error: \(error)") }
    }
    XCTAssertEqual(probe.calls.count, 1)
    let temporary = try XCTUnwrap(probe.calls.first?.first)
    XCTAssertTrue(URL(fileURLWithPath: temporary).lastPathComponent.hasPrefix(".Codex-"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: temporary))
    XCTAssertEqual(try Data(contentsOf: configuration), originalBytes)
    XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes)
    XCTAssertEqual(try Data(contentsOf: unrelatedFile), unrelatedBytes)
    XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path)), Set(["Codex", ".Codex-unrelated"]))
    XCTAssertEqual(
      runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
  }

  func testClaudeHiddenInventoryAliasesRefuseRepairWithoutChangingStagedBytes() throws {
    let otherPlugins = [
      ["pluginId": "other@foreign-marketplace", "id": "other@session-logbook-app"],
      ["name": "other", "marketplaceName": "foreign-marketplace", "marketplace": "session-logbook-app"],
    ]
    for otherPlugin in otherPlugins {
      let fixture = try makeIntegrationFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
      let sentinelFile = staged.appendingPathComponent(".claude-plugin/marketplace.json")
      let sentinel = Data("preserve stage before alias validation".utf8)
      try sentinel.write(to: sentinelFile)
      let inventory = { () throws -> [String: Data] in
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixture.staging, includingPropertiesForKeys: [.isDirectoryKey]))
        var entries: [String: Data] = [:]
        for case let url as URL in enumerator {
          entries[url.path] = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? Data() : Data(contentsOf: url)
        }
        return entries
      }
      let priorInventory = try inventory()
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] {
          return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0"], otherPlugin])
        }
        if arguments == ["plugin", "marketplace", "list", "--json"] {
          return result(json: [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": "/cached/old-root"]])
        }
        return result(json: [:])
      }
      let service = fixture.service(runner: runner)
      for operation in [{ try service.status(for: .claudeCode) as Any }, { try service.install(.claudeCode) as Any }] {
        XCTAssertThrowsError(try operation(), "\(otherPlugin)") { error in
          guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
          XCTAssertEqual(message, "Claude Code returned an unreadable plugin list.")
        }
      }
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"], ["plugin", "list", "--json"]])
      XCTAssertEqual(try inventory(), priorInventory)
      XCTAssertEqual(try Data(contentsOf: sentinelFile), sentinel)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path), ["ClaudeCode"])
    }
  }

  func testClaudeConsistentInventoryAliasesAllowInstalledPluginUpdate() throws {
    let fixture = try makeIntegrationFixture()
    let creation = try NativeDirectoryCreationIdentity(at: fixture.directory)
    defer { do { try creation.remove(at: fixture.directory) } catch { XCTFail("Integration fixture cleanup failed: \(error)") } }
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] {
        return result(json: [
          [
            "pluginId": HarnessIntegrationService.pluginID, "id": HarnessIntegrationService.pluginID,
            "source": HarnessIntegrationService.pluginID, "name": "session-logbook",
            "marketplaceName": HarnessIntegrationService.marketplaceName, "marketplace": HarnessIntegrationService.marketplaceName,
            "version": "0.1.0", "enabled": true,
          ],
          [
            "pluginId": "other@foreign-marketplace", "id": "other@foreign-marketplace", "source": "other@foreign-marketplace",
            "name": "other", "marketplaceName": "foreign-marketplace", "marketplace": "foreign-marketplace", "version": 1,
          ], ["id": "different@foreign-marketplace", "enabled": 1],
        ])
      }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": expectedRoot]])
      }
      return result(json: [:])
    }
    let service = fixture.service(runner: runner)
    _ = try service.stage(.claudeCode)
    XCTAssertNoThrow(try service.install(.claudeCode), "Target metadata exemption must permit same-root target update")
    XCTAssertEqual(try service.status(for: .claudeCode), .installed(version: "0.1.0"))
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"],
        ["plugin", "update", HarnessIntegrationService.pluginID, "--scope", "user"],
        ["mcp", "remove", "session-logbook", "--scope", "user"], ["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"],
      ])
  }

  func testInstalledStatusRequiresMatchingMarketplaceRoot() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
    XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
    for location in [nil, "/cached/old-root", staged.path] as [String?] {
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] {
          return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0"]])
        }
        let entries: [[String: String]] =
          location.map { [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": $0]] } ?? []
        return result(json: ["marketplaces": entries])
      }
      XCTAssertEqual(
        try fixture.service(runner: runner).status(for: .claudeCode),
        location == staged.path ? .installed(version: "0.1.0") : .repairNeeded(version: "0.1.0"))
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"]])
    }
  }

  func testClaudeSourceIdentityIgnoresCacheAndKeepsSupportedOtherSourcesDistinct() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
    let expectedRoot = staged.path
    let sources: [([String: String], HarnessIntegrationStatus)] = [
      (["source": "directory", "path": expectedRoot, "installLocation": "/different/cache"], .installed(version: "0.1.0")),
      (["source": "directory", "path": "/different/source", "installLocation": expectedRoot], .repairNeeded(version: "0.1.0")),
      (["source": "file", "path": expectedRoot, "installLocation": expectedRoot], .repairNeeded(version: "0.1.0")),
      (["source": "github", "repo": "owner/repo", "installLocation": expectedRoot], .repairNeeded(version: "0.1.0")),
      (["source": "git", "url": "ssh://example.invalid/repo", "installLocation": expectedRoot], .repairNeeded(version: "0.1.0")),
      (["source": "url", "url": "https://example.invalid/repo", "installLocation": expectedRoot], .repairNeeded(version: "0.1.0")),
      (
        ["source": "claudeai", "marketplaceId": "id", "organizationUuid": "org", "installLocation": expectedRoot],
        .repairNeeded(version: "0.1.0")
      ),
    ]
    for (source, expected) in sources {
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] {
          return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0"]])
        }
        return result(json: [["name": HarnessIntegrationService.marketplaceName].merging(source) { _, new in new }])
      }
      XCTAssertEqual(try fixture.service(runner: runner).status(for: .claudeCode), expected, "\(source)")
    }
  }

  func testMalformedClaudeSourcesFailPreflightWithoutChangingStage() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
    let marker = staged.appendingPathComponent(".claude-plugin/marketplace.json")
    let sentinel = Data("keep staged bytes".utf8)
    try sentinel.write(to: marker)
    let invalid: [[String: Any]] = [
      ["root": staged.path], ["installLocation": staged.path], ["source": "directory"], ["source": "directory", "path": "relative"],
      ["source": "file", "path": "relative"], ["source": "github"], ["source": "git"], ["source": "url"],
      ["source": "claudeai", "marketplaceId": "id"], ["source": "unknown", "path": staged.path],
      ["source": "claudeai", "organizationUuid": "org"], ["source": "claudeai", "organizationUuid": "org", "marketplaceId": "  \t"],
    ]
    for source in invalid {
      var entry = source
      entry["name"] = HarnessIntegrationService.marketplaceName
      let bytes = try JSONSerialization.data(withJSONObject: [entry])
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--json"] { return result(json: ["installed": []]) }
        return CommandResult(status: 0, standardOutput: bytes, standardError: Data())
      }
      XCTAssertThrowsError(try fixture.service(runner: runner).install(.claudeCode)) { error in
        guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
        XCTAssertEqual(message, "Claude Code returned an unreadable marketplace location.")
      }
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"], ["plugin", "marketplace", "list", "--json"]])
      XCTAssertEqual(try Data(contentsOf: marker), sentinel)
    }
  }

  func testDisabledAndOutdatedStatusPrecedeMarketplaceRootCheck() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.claudeCode)
    for (plugin, expected) in [
      (
        ["id": HarnessIntegrationService.pluginID, "version": "0.1.0", "enabled": false] as [String: Any],
        HarnessIntegrationStatus.disabled(version: "0.1.0")
      ),
      (
        ["id": HarnessIntegrationService.pluginID, "version": "0.0.9"],
        HarnessIntegrationStatus.updateAvailable(installed: "0.0.9", bundled: "0.1.0")
      ),
    ] {
      let pluginBytes = try JSONSerialization.data(withJSONObject: [plugin])
      let runner = StubCommandRunner { _ in CommandResult(status: 0, standardOutput: pluginBytes, standardError: Data()) }
      XCTAssertEqual(try fixture.service(runner: runner).status(for: .claudeCode), expected)
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"]])
    }
  }

  func testCodexReplacesMarketplaceAtDifferentRootWithinInstallationDeadline() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(json: [["name": HarnessIntegrationService.marketplaceName, "installLocation": "/cached/old-root"]])
      }
      return result(json: [:])
    }
    try fixture.service(runner: runner).install(.codex)
    let remove = try XCTUnwrap(runner.calls.firstIndex(of: ["plugin", "marketplace", "remove", HarnessIntegrationService.marketplaceName]))
    let add = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "marketplace", "add", fixture.staging.appendingPathComponent("Codex").path]))
    XCTAssertLessThan(remove, add)
    XCTAssertEqual(runner.timeouts[remove], 120)
    XCTAssertEqual(runner.timeouts[add], 120)
  }

  func testClaudeInstallReenablesADisabledPlugin() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installedMarketplace = fixture.directory.appendingPathComponent("claude-marketplace-added")
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(
          json: FileManager.default.fileExists(atPath: installedMarketplace.path)
            ? [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": expectedRoot]] : [])
      }
      if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: installedMarketplace) }
      if arguments == ["plugin", "list", "--json"] {
        return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0", "enabled": false]])
      }
      return result(json: [:])
    }
    let service = fixture.service(runner: runner)
    _ = try service.stage(.claudeCode)
    try service.install(.claudeCode)
    XCTAssertTrue(
      runner.calls.contains(["plugin", "marketplace", "add", fixture.staging.appendingPathComponent("ClaudeCode").path, "--scope", "user"]))
    let enableIndex = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "enable", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(runner.timeouts[enableIndex], 120)
  }

  func testClaudeRepairReinstallsWhenTheApplicationPathChanged() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installedMarketplace = fixture.directory.appendingPathComponent("claude-marketplace-added")
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return result(
          json: FileManager.default.fileExists(atPath: installedMarketplace.path)
            ? [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": expectedRoot]] : [])
      }
      if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: installedMarketplace) }
      if arguments == ["plugin", "list", "--json"] {
        return result(json: [["id": HarnessIntegrationService.pluginID, "version": "0.1.0", "enabled": true]])
      }
      return result(json: [:])
    }
    try fixture.service(runner: runner).install(.claudeCode)
    let uninstallIndex = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "uninstall", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(runner.timeouts[uninstallIndex], 120)
    let installIndex = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "install", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(runner.timeouts[installIndex], 120)
  }

  func testServiceSurfacesInvalidOutputCommandFailuresAndMissingFiles() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    var runner = StubCommandRunner { _ in CommandResult(status: 0, standardOutput: Data("not-json".utf8), standardError: Data()) }
    XCTAssertThrowsError(try fixture.service(runner: runner).status(for: .codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.contains("unreadable plugin list"))
    }
    runner = StubCommandRunner { _ in CommandResult(status: 1, standardOutput: Data(), standardError: Data("CLI failed".utf8)) }
    XCTAssertThrowsError(try fixture.service(runner: runner).status(for: .codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "CLI failed")
    }

    try FileManager.default.removeItem(at: fixture.resources.appendingPathComponent("Codex"))
    XCTAssertThrowsError(try fixture.service(runner: runner).stage(.codex)) { error in
      guard case HarnessIntegrationError.missingResources = error else { return XCTFail("Wrong error: \(error)") }
    }
    let noMCP = fixture.directory.appendingPathComponent("missing-mcp")
    var service = HarnessIntegrationService(
      resourcesURL: fixture.resources, stagingURL: fixture.staging, mcpExecutableURL: noMCP, bundledVersion: "0.1.0",
      environment: ["PATH": fixture.bin.path], runner: runner, fileManager: .default)
    try FileManager.default.copyItem(
      at: shippedIntegrations.appendingPathComponent("Codex"), to: fixture.resources.appendingPathComponent("Codex"))
    XCTAssertThrowsError(try service.stage(.codex)) { error in
      guard case HarnessIntegrationError.missingMCPServer = error else { return XCTFail("Wrong error: \(error)") }
    }
    service = fixture.service(runner: runner)
    XCTAssertNotNil(service.findExecutable(named: "codex"))
    XCTAssertNil(service.findExecutable(named: "missing-harness"))
  }

  func testUnreadablePluginListDoesNotChangeAnInstallation() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] {
        return CommandResult(status: 0, standardOutput: Data("not-json".utf8), standardError: Data())
      }
      return result(json: [:])
    }

    XCTAssertThrowsError(try fixture.service(runner: runner).install(.codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.contains("unreadable plugin list"))
    }
    XCTAssertEqual(runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"]])
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.staging.path))
  }

  func testMalformedPluginListShapesFailStatusAndInstallWithoutChangingStaging() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: ["installed": []]) }).stage(.codex)
    let configuration = staged.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let invalidLists: [Any] = [
      [:], ["installed": "invalid"], ["installed": ["invalid"]], ["installed": [["name": "other"], 7]], ["invalid"],
      [["name": "other"], false], [["name": "other"]], [["pluginId": HarnessIntegrationService.pluginID, "enabled": 1]],
      [["pluginId": HarnessIntegrationService.pluginID, "enabled": "true"]],
      [["pluginId": HarnessIntegrationService.pluginID, "enabled": NSNull()]],
      [["pluginId": HarnessIntegrationService.pluginID, "version": 1]],
      [["pluginId": HarnessIntegrationService.pluginID, "version": "  "]], [["pluginId": 7]], [["pluginId": " "]],
      [["name": "other", "marketplaceName": 7]], [["pluginId": HarnessIntegrationService.pluginID, "name": 7]],
      [["pluginId": "other@session-logbook-app", "name": "session-logbook", "marketplaceName": HarnessIntegrationService.marketplaceName]],
      [["id": "other@session-logbook-app", "name": "session-logbook", "marketplaceName": HarnessIntegrationService.marketplaceName]],
      [["source": "other@session-logbook-app", "name": "session-logbook", "marketplaceName": HarnessIntegrationService.marketplaceName]],
      [["pluginId": HarnessIntegrationService.pluginID, "id": "other@session-logbook-app"]],
      [["pluginId": HarnessIntegrationService.pluginID], ["pluginId": HarnessIntegrationService.pluginID]],
    ]
    for (index, invalidList) in invalidLists.enumerated() {
      let sentinel = Data("plugin preflight sentinel \(index)".utf8)
      try sentinel.write(to: configuration)
      let invalidBytes = try JSONSerialization.data(withJSONObject: invalidList)
      let runner = StubCommandRunner { _ in CommandResult(status: 0, standardOutput: invalidBytes, standardError: Data()) }
      let service = fixture.service(runner: runner)
      for operation in [{ try service.status(for: .codex) as Any }, { try service.install(.codex) as Any }] {
        XCTAssertThrowsError(try operation()) { error in
          guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
          XCTAssertTrue(message.contains("unreadable plugin list"))
        }
      }
      XCTAssertEqual(
        runner.calls,
        [
          ["plugin", "list", "--marketplace", "session-logbook-app", "--json"],
          ["plugin", "list", "--marketplace", "session-logbook-app", "--json"],
        ])
      XCTAssertEqual(try Data(contentsOf: configuration), sentinel)
    }
  }

  func testUnreadableMarketplaceListsAndLocationsStopBeforeStagingOrPluginWrites() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: ["installed": []]) }).stage(.codex)
    let configuration = staged.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let marketplace = HarnessIntegrationService.marketplaceName
    let invalid: [(Data, String)] = [
      (Data("not-json".utf8), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: [:]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: ["marketplaces": "bad"]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: ["marketplaces": [["name": "other"], 7]]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: [["name": "other"], false]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: [["name": 7]]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: [["name": "  "]]), "unreadable marketplace list"),
      (try JSONSerialization.data(withJSONObject: [["name": marketplace]]), "unreadable marketplace location"),
      (try JSONSerialization.data(withJSONObject: [["name": marketplace, "root": 7]]), "unreadable marketplace location"),
      (
        try JSONSerialization.data(withJSONObject: ["marketplaces": [["name": marketplace, "installLocation": "  "]]]),
        "unreadable marketplace location"
      ), (try JSONSerialization.data(withJSONObject: [["name": marketplace, "root": "relative"]]), "unreadable marketplace location"),
      (try JSONSerialization.data(withJSONObject: [["name": marketplace, "root": "/bad\u{0}root"]]), "unreadable marketplace location"),
      (
        try JSONSerialization.data(withJSONObject: [["name": marketplace, "root": "/first"], ["name": marketplace, "root": "/second"]]),
        "ambiguous marketplace list"
      ),
    ]
    for (index, (bytes, expectedError)) in invalid.enumerated() {
      _ = try fixture.service(runner: StubCommandRunner { _ in result(json: []) }).stage(.codex)
      let runner = StubCommandRunner { arguments in
        if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] {
          return result(json: ["installed": [["pluginId": HarnessIntegrationService.pluginID, "version": "0.1.0"]]])
        }
        return CommandResult(status: 0, standardOutput: bytes, standardError: Data())
      }
      let service = fixture.service(runner: runner)
      XCTAssertThrowsError(try service.status(for: .codex)) { error in
        guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
        XCTAssertTrue(message.contains(expectedError), message)
      }
      let sentinel = Data("marketplace preflight sentinel \(index)".utf8)
      try sentinel.write(to: configuration)
      XCTAssertThrowsError(try service.install(.codex)) { error in
        guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
        XCTAssertTrue(message.contains(expectedError), message)
      }
      XCTAssertEqual(
        runner.calls,
        [
          ["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"],
          ["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"],
        ])
      XCTAssertEqual(try Data(contentsOf: configuration), sentinel)
    }
  }

  func testUnreadableMarketplaceListLeavesExistingStageBytesUntouchedBeforeValidation() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let staged = try fixture.service(runner: StubCommandRunner { _ in result(json: ["installed": []]) }).stage(.codex)
    let configuration = staged.appendingPathComponent("plugins/session-logbook/.mcp.json")
    let sentinel = Data("preserve prior stage until marketplace is known".utf8)
    try sentinel.write(to: configuration)
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] { return result(json: ["installed": []]) }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        return CommandResult(status: 0, standardOutput: Data("invalid-json".utf8), standardError: Data())
      }
      return result(json: [:])
    }
    XCTAssertThrowsError(try fixture.service(runner: runner).install(.codex)) { error in
      guard case HarnessIntegrationError.commandFailed(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.contains("unreadable marketplace list"))
    }
    XCTAssertEqual(
      runner.calls, [["plugin", "list", "--marketplace", "session-logbook-app", "--json"], ["plugin", "marketplace", "list", "--json"]])
    XCTAssertEqual(try Data(contentsOf: configuration), sentinel)
  }

  func testProcessRunnerCapturesOutputAndExitStatus() throws {
    let success = try ProcessCommandRunner(runtime: fixtureRuntime).run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["hello"])
    XCTAssertEqual(success.status, 0)
    XCTAssertEqual(success.outputString.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
    let failure = try ProcessCommandRunner(runtime: fixtureRuntime).run(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
    XCTAssertNotEqual(failure.status, 0)
    let streams = try ProcessCommandRunner(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf distinct-output; printf distinct-error >&2; exit 23"])
    XCTAssertEqual(streams.standardOutput, Data("distinct-output".utf8))
    XCTAssertEqual(streams.standardError, Data("distinct-error".utf8))
    XCTAssertEqual(streams.status, 23)
  }

  func testIntegrationCommandsGetInstallationDeadlineButStatusChecksStayShort() throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installedMarketplace = fixture.directory.appendingPathComponent("claude-marketplace-added")
    let expectedRoot = fixture.staging.appendingPathComponent("ClaudeCode").path
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] || arguments == ["plugin", "list", "--json"] {
        return result(json: ["installed": []])
      }
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        let entries: [[String: String]] =
          FileManager.default.fileExists(atPath: installedMarketplace.path)
          ? [["name": HarnessIntegrationService.marketplaceName, "source": "directory", "path": expectedRoot]] : []
        return result(json: ["marketplaces": entries])
      }
      if arguments == ["plugin", "marketplace", "add", expectedRoot, "--scope", "user"] { try? Data().write(to: installedMarketplace) }
      return result(json: [:])
    }
    let service = fixture.service(runner: runner)
    _ = try service.status(for: .codex)
    try service.install(.codex)
    XCTAssertEqual(runner.timeouts.count, runner.calls.count)
    for (arguments, timeout) in zip(runner.calls, runner.timeouts) {
      if arguments.contains("list") || arguments.first == "mcp" {
        XCTAssertEqual(timeout, 20, "\(arguments)")
      } else {
        XCTAssertEqual(timeout, 120, "\(arguments)")
      }
    }
    try service.install(.claudeCode)
    let claudeInstall = try XCTUnwrap(
      runner.calls.firstIndex(of: ["plugin", "install", HarnessIntegrationService.pluginID, "--scope", "user"]))
    XCTAssertEqual(runner.timeouts[claudeInstall], 120)
  }

  func testProcessRunnerHonorsInjectedDeadline() throws {
    let fixture = try makeTemporaryDirectory(prefix: "IntegrationCommandTimeout")
    defer { try? FileManager.default.removeItem(at: fixture) }
    let executable = URL(fileURLWithPath: "/bin/bash")
    // The wait is a timed read on a pipe the shell itself holds open, so the shell has no child to outlive it.
    let script = """
      printf '%s' "$$" > "$1"
      /usr/bin/mkfifo "$1.wait"
      exec 3<>"$1.wait"
      read -r -t 5 -u 3
      echo completed
      """
    for shortDeadline in [false, true] {
      let pidFile = fixture.appendingPathComponent(shortDeadline ? "timeout.pid" : "control.pid")
      let arguments = ["-c", script, "deadline-fixture", pidFile.path]
      if shortDeadline {
        XCTAssertThrowsError(
          try ProcessCommandRunner(runtime: fixtureRuntime).run(executable: executable, arguments: arguments, timeout: 3)
        ) { error in
          guard case SubprocessError.timedOut(let command) = error else { return XCTFail("Expected timedOut, got \(error)") }
          XCTAssertEqual(command, "bash")
        }
      } else {
        let output = try ProcessCommandRunner(runtime: fixtureRuntime).run(executable: executable, arguments: arguments, timeout: 10)
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.standardOutput, Data("completed\n".utf8))
        XCTAssertEqual(output.standardError, Data())
      }
      let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD, "The finite direct child must be joined")
    }
  }

  @MainActor func testIntegrationModelRefreshInstallAndReentryTransitions() async throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let installedMarketplace = fixture.directory.appendingPathComponent("installed-marketplace")
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "marketplace", "list", "--json"] {
        let entries: [[String: String]] =
          FileManager.default.fileExists(atPath: installedMarketplace.path)
          ? [["name": HarnessIntegrationService.marketplaceName, "installLocation": fixture.staging.appendingPathComponent("Codex").path]]
          : []
        return result(json: ["marketplaces": entries])
      }
      if arguments.prefix(3) == ["plugin", "marketplace", "add"] { try? Data().write(to: installedMarketplace) }
      if arguments == ["plugin", "list", "--marketplace", "session-logbook-app", "--json"] {
        return result(json: ["installed": [["pluginId": HarnessIntegrationService.pluginID, "version": "0.1.0"]]])
      }
      return result(json: [:])
    }
    let model = HarnessIntegrationModel(service: fixture.service(runner: runner))
    await model.refresh()
    XCTAssertEqual(model.status(for: .codex), .repairNeeded(version: "0.1.0"))
    model.install(.codex)
    model.install(.codex)
    try await waitUntil { model.status(for: .codex) == .installed(version: "0.1.0") }
    XCTAssertEqual(runner.calls.count { $0 == ["plugin", "add", HarnessIntegrationService.pluginID, "--json"] }, 1)
  }

  @MainActor func testIntegrationModelReportsCommandFailure() async throws {
    let fixture = try makeIntegrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = StubCommandRunner { _ in CommandResult(status: 1, standardOutput: Data(), standardError: Data("CLI unavailable".utf8)) }
    let model = HarnessIntegrationModel(service: fixture.service(runner: runner))
    await model.refresh()
    guard case .failed(let message) = model.status(for: .codex) else { return XCTFail("Expected failure status") }
    XCTAssertTrue(message.contains("CLI unavailable"))
  }

  private struct Fixture {
    let directory: URL
    let resources: URL
    let staging: URL
    let mcp: URL
    let bin: URL
    let bundledVersion: String

    func service(runner: any CommandRunning) -> HarnessIntegrationService {
      HarnessIntegrationService(
        resourcesURL: resources, stagingURL: staging, mcpExecutableURL: mcp, bundledVersion: bundledVersion,
        environment: ["PATH": bin.path], runner: runner, fileManager: .default)
    }
  }

  private func makeIntegrationFixture(mcpName: String = "session-logbook-mcp", useAssembledBundle: Bool = false) throws -> Fixture {
    let directory = try makeTemporaryDirectory(prefix: "HarnessIntegrations")
    let resources = directory.appendingPathComponent(
      useAssembledBundle ? "assembly/Session Logbook.app/Contents/Resources/Integrations" : "Resources/Integrations", isDirectory: true)
    let staging = directory.appendingPathComponent("Application Support/Integrations", isDirectory: true)
    let bin = directory.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    if useAssembledBundle {
      let assemblyRoot = directory.appendingPathComponent("assembly", isDirectory: true)
      try FileManager.default.createDirectory(at: assemblyRoot, withIntermediateDirectories: true)
      _ = try BundleFixture.assemble(at: assemblyRoot)
    } else {
      try FileManager.default.createDirectory(at: resources.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: shippedIntegrations, to: resources)
    }
    for name in ["codex", "claude", "grok"] {
      let executable = bin.appendingPathComponent(name)
      try Data("#!/bin/sh\n".utf8).write(to: executable)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }
    let mcp =
      useAssembledBundle
      ? resources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MacOS/session-logbook-mcp")
      : bin.appendingPathComponent(mcpName)
    if !useAssembledBundle {
      try Data("#!/bin/sh\n".utf8).write(to: mcp)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mcp.path)
    }
    return Fixture(
      directory: directory, resources: resources, staging: staging, mcp: mcp, bin: bin,
      bundledVersion: useAssembledBundle ? "9.8.7" : "0.1.0")
  }

  private var shippedIntegrations: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Integrations", isDirectory: true)
  }
}

private func result(json: Any, status: Int32 = 0) -> CommandResult {
  CommandResult(status: status, standardOutput: (try? JSONSerialization.data(withJSONObject: json)) ?? Data(), standardError: Data())
}
