import CSQLite
import Darwin
import Foundation
import Logbook
import LogbookCore
import LogbookMCP

package enum LiveDependencies {
  static var runtime: LogbookRuntime {
    LogbookRuntime(
      now: { Date() }, monotonicNow: { ContinuousClock().now }, wait: { sqlite3_sleep($0) }, sleep: { try await Task.sleep(for: $0) },
      environment: ProcessInfo.processInfo.environment)
  }

  static func databaseURL(environment: [String: String], home: URL) -> URL {
    if let override = environment["LOGBOOK_DATABASE_PATH"], !override.isEmpty {
      return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath)
    }
    return home.appendingPathComponent("Library/Application Support/Logbook/logbook.sqlite3")
  }

  static func configurationURL(environment: [String: String], home: URL) -> URL {
    if let override = environment["LOGBOOK_CONFIG_PATH"], !override.isEmpty {
      return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath)
    }
    return home.appendingPathComponent(".config/logbook/config.yml")
  }

  // One `ConfigurationStore` for the whole process, because its lock keeps the sidebar and Settings from overwriting each other’s changes.
  private static let configuration = ConfigurationStore(
    fileURL: configurationURL(environment: runtime.environment, home: FileManager.default.homeDirectoryForCurrentUser))

  static func harnessDiscovery(runtime: LogbookRuntime) -> HarnessActivityDiscovery {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return HarnessActivityDiscovery(
      runtime: runtime, codexSessionsURL: home.appendingPathComponent(".codex/sessions", isDirectory: true),
      claudeProjectsURL: home.appendingPathComponent(".claude/projects", isDirectory: true),
      grokSessionsURL: home.appendingPathComponent(".grok/sessions", isDirectory: true))
  }

  private static func makeStore(runtime: LogbookRuntime) -> LogbookStore {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return LogbookStore(
      runtime: runtime, databaseURL: databaseURL(environment: runtime.environment, home: home),
      codexTitleDirectory: home.appendingPathComponent(".codex"))
  }

  private static func gitDiscovery(runtime: LogbookRuntime) -> GitDiscovery {
    allowManyOpenFiles()
    return GitDiscovery(
      runtime: runtime,
      concurrentRepositories: GitDiscovery.concurrentRepositories(processorCount: ProcessInfo.processInfo.activeProcessorCount))
  }

  /// A scan keeps the folders of every repository open until it is done. macOS lets an app open only a few hundred files unless it asks for
  /// more, which a few dozen repositories with worktrees would use up.
  private static func allowManyOpenFiles() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    limit.rlim_cur = max(limit.rlim_cur, min(limit.rlim_max, rlim_t(OPEN_MAX)))
    setrlimit(RLIMIT_NOFILE, &limit)
  }

  @MainActor package static func makeTabs(selection: WindowTab) -> OpenedTabs {
    let runtime = runtime
    return OpenedTabs(
      runtime: runtime, reader: RepositoryReader(runtime: runtime), writer: repositoryWriter, preferences: preferences, selection: selection
    )
  }
  static var repositoryWriter: RepositoryWriter { RepositoryWriter(runtime: runtime) }

  @MainActor package static func makeModel() -> LogbookModel {
    let runtime = runtime
    let store = makeStore(runtime: runtime)
    return LogbookModel(
      runtime: runtime, store: store, discovery: gitDiscovery(runtime: runtime),
      harnessActivityDiscovery: harnessDiscovery(runtime: runtime), configuration: configuration,
      findRepositories: { try GitDiscovery(runtime: runtime).repositories(below: $0) },
      checkRunner: CheckRunner(runtime: runtime, shell: CheckRunner.userShell),
      queueCodex: { try queueCodex(sessionID: $0, notice: $1, runtime: runtime) }, reviewService: claimReviewService)
  }

  @MainActor package static func makeWorkspaceSettings(changed: @escaping @MainActor () async -> Void) -> WorkspaceSettingsModel {
    let runtime = runtime
    return WorkspaceSettingsModel(
      store: makeStore(runtime: runtime), configuration: configuration,
      findRepositories: { try GitDiscovery(runtime: runtime).repositories(below: $0) }, changed: changed)
  }

  @MainActor package static func makeMessages() -> MessagesModel {
    let runtime = runtime
    return MessagesModel(
      runtime: runtime, store: makeStore(runtime: runtime),
      startCodexDaemon: {
        guard let executable = CodexQueuePolicy.executable(isExecutable: FileManager.default.isExecutableFile(atPath:)) else {
          throw LogbookError.invalid("Install the Homebrew Codex CLI to enable automatic wake-up.")
        }
        let result = try SubprocessCapture(runtime: runtime).run(
          executable: executable, arguments: ["app-server", "daemon", "start"], timeout: 10, maximumOutputBytes: 16 * 1024)
        guard result.status == 0 else {
          throw LogbookError.invalid("Could not start the local Codex daemon. Run codex app-server daemon start to diagnose it.")
        }
      }, queueCodex: { try queueCodex(sessionID: $0, notice: $1, runtime: runtime) })
  }

  @MainActor package static func makeIntegrations() -> HarnessIntegrationModel {
    let bundle = Bundle.main
    let resources =
      bundle.resourceURL?.appendingPathComponent("Integrations", isDirectory: true) ?? URL(fileURLWithPath: "/missing-logbook-resources")
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(
      "Logbook/Integrations", isDirectory: true)
    let directory = bundle.executableURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/missing-logbook-executable")
    var environment = runtime.environment
    environment["HOME"] = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
    return HarnessIntegrationModel(
      service: HarnessIntegrationService(
        resourcesURL: resources, stagingURL: support, mcpExecutableURL: directory.appendingPathComponent("logbook-mcp"),
        bundledVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0", environment: environment,
        runner: ProcessCommandRunner(runtime: runtime), fileManager: .default))
  }

  package static var appMetadata: AppMetadata { AppMetadata(infoDictionary: Bundle.main.infoDictionary) }
  package static var preferences: UserDefaults { .standard }

  package static func runMCP() {
    let runtime = runtime
    let store = makeStore(runtime: runtime)
    if CommandLine.arguments.dropFirst().first == "--watch-grok-inbox" {
      guard CommandLine.arguments.count == 3 else { return }
      do {
        try store.monitorGrokInbox(
          sessionID: CommandLine.arguments[2],
          waitForNextCheck: {
            runtime.wait(1_000);
            return true
          }
        ) { try FileHandle.standardOutput.write(contentsOf: Data(($0 + "\n").utf8)) }
      } catch { FileHandle.standardError.write(Data("Logbook inbox monitor stopped. Reconnect your inbox to retry.\n".utf8)) }
      return
    }
    if CommandLine.arguments.dropFirst().first == "--observe-grok" {
      do {
        let input = try GrokActivityHook.readInput { try MCPInput.read(descriptor: STDIN_FILENO, maximumCount: $0) }
        _ = try GrokActivityHook.observe(input: input, environment: runtime.environment, store: store, configuration: configuration)
      } catch { FileHandle.standardError.write(Data("Logbook activity hook: \(error.localizedDescription)\n".utf8)) }
      return
    }
    let key = "CFBundleShortVersionString"
    let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()
    let bundleURL = executable?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let version =
      bundleURL.flatMap(Bundle.init(url:))?.object(forInfoDictionaryKey: key) as? String ?? Bundle.main.object(forInfoDictionaryKey: key)
      as? String ?? "0.0.0"
    var server = MCPServer(
      store: store, configuration: configuration, environment: runtime.environment, now: runtime.now,
      discovery: gitDiscovery(runtime: runtime), harnessActivityDiscovery: harnessDiscovery(runtime: runtime), writer: repositoryWriter,
      writeResponse: { FileHandle.standardOutput.write($0) }, serverVersion: version,
      channelEnabled: CommandLine.arguments.contains("--channel"), grokMonitorExecutable: executable,
      queueCodexMessage: { try queueCodex(sessionID: $0, notice: $1, runtime: runtime) })
    server.runEvents(readEvent: { try MCPInput.readEvent(descriptor: STDIN_FILENO, maximumCount: $0) })
  }
  private static func queueCodex(sessionID: String, notice: String, runtime: LogbookRuntime) throws -> Bool {
    try CodexQueuePolicy.enqueue(
      sessionID: sessionID, notice: notice, isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
      run: { executable, arguments, timeout, maximumOutputBytes in
        try SubprocessCapture(runtime: runtime).run(
          executable: executable, arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes
        ).status
      })
  }
}
