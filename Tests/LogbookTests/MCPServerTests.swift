import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

// The lock carries the exact live MCP identity from the capture task to the joined test.
private final class WireLifecycleObservation: @unchecked Sendable {
  private let lock = NSLock()
  private var processID: pid_t?
  private var directory: URL?
  private var permitted = false
  func record(pid: pid_t, home: URL) {
    lock.withLock {
      processID = pid;
      directory = home
    }
  }
  var pid: pid_t? { lock.withLock { processID } }
  var home: URL? { lock.withLock { directory } }
  var waitPermitted: Bool { lock.withLock { permitted } }
  func permitWait() { lock.withLock { permitted = true } }
}

final class MCPServerTests: XCTestCase {
  func testNativeWireChildRejectsNULOverrideBeforeExecutingMCP() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NULWireOverride")
    defer { fixture.clean() }
    XCTAssertThrowsError(
      try MCPWireFixture.capture(
        standardInput: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8),
        databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"), environment: ["CODEX_THREAD_ID": "owner\0suffix"],
        timeout: 10)
    ) {
      XCTAssertTrue($0.localizedDescription.contains("Prepare owned MCP exec environment: a value contains NUL"), "\($0)")
      XCTAssertFalse($0.localizedDescription.contains("MCP_WIRE_EXECUTING"), "A NUL override must never be truncated and executed")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("claims.sqlite3").path))
  }

  func testWirePendingNativeOwnershipRetainsHomeUntilBackgroundReap() throws {
    let fixture = try NativeOwnershipFixture(prefix: "WirePendingOwnership")
    defer { fixture.clean() }
    let observed = WireLifecycleObservation()
    defer { observed.permitWait() }
    let database = fixture.directory.appendingPathComponent("database.sqlite3")
    try LogbookStore(runtime: fixtureRuntime, databaseURL: database).prepare()
    let blocker = try ObservationSQLiteLock(databaseURL: database)
    try blocker.execute("BEGIN IMMEDIATE")
    defer { XCTAssertNoThrow(try blocker.execute("ROLLBACK")) }
    let line =
      try jsonLine(
        request(
          id: 1, method: "tools/call",
          params: [
            "name": "register_work",
            "arguments": ["repositoryPath": fixture.directory.path, "branch": "topic", "summary": "Pending native ownership"],
          ])) + "\n"
    XCTAssertThrowsError(
      try MCPWireFixture.capture(
        standardInput: Data(line.utf8), databaseURL: database, timeout: 0.1,
        afterExec: { pid, home in observed.record(pid: pid, home: home) }, nativeWaitPermitted: { observed.waitPermitted })
    ) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, "Logbook.SubprocessCleanup")
      XCTAssertTrue(wrapped.localizedDescription.contains("is still pending"), "\(wrapped)")
    }
    let home = try XCTUnwrap(observed.home)
    XCTAssertTrue(FileManager.default.fileExists(atPath: home.path), "A fixture cannot be removed while the native MCP PID remains owned")
    observed.permitWait()
    let deadline = ContinuousClock().now.advanced(by: .seconds(3))
    while FileManager.default.fileExists(atPath: home.path), ContinuousClock().now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: home.path), "The retained home is removed only after the background native owner joins")
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(try XCTUnwrap(observed.pid), &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD)
  }

  func testWireOutputPressureAfterNativeExecJoinsMCPAndRemovesItsHome() throws {
    let fixture = try NativeOwnershipFixture(prefix: "WireOutputPressure")
    defer { fixture.clean() }
    let database = fixture.directory.appendingPathComponent("database.sqlite3")
    try LogbookStore(runtime: fixtureRuntime, databaseURL: database).prepare()
    let blocker = try ObservationSQLiteLock(databaseURL: database)
    try blocker.execute("BEGIN IMMEDIATE")
    var released = false
    defer { if !released { XCTAssertNoThrow(try blocker.execute("ROLLBACK")) } }
    let observed = WireLifecycleObservation()
    let first =
      try jsonLine(
        request(
          id: 1, method: "tools/call",
          params: [
            "name": "register_work",
            "arguments": ["repositoryPath": fixture.directory.path, "branch": "topic", "summary": "Output pressure"],
          ])) + "\n"
    let tools = try jsonLine(request(id: 2, method: "tools/list")) + "\n"
    let input = Data((first + String(repeating: tools, count: 200)).utf8)
    XCTAssertThrowsError(
      try MCPWireFixture.capture(
        standardInput: input, databaseURL: database, timeout: 10, maximumOutputBytes: 512 * 1_024,
        afterExec: { pid, home in
          observed.record(pid: pid, home: home)
          try blocker.execute("ROLLBACK")
          released = true
        })
    ) { error in
      guard case SubprocessError.outputLimit = error else {
        return XCTFail("Actual post-exec output pressure must exceed bounded capture: \(error)")
      }
    }
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(try XCTUnwrap(observed.pid), &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD)
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(observed.home).path))
  }

  func testWireOperationalFailureAndCancellationAfterNativeExecJoinTheSameMCP() async throws {
    for cancelled in [false, true] {
      let fixture = try NativeOwnershipFixture(prefix: "WireExecOwnership")
      defer { fixture.clean() }
      let database = fixture.directory.appendingPathComponent("database.sqlite3")
      try LogbookStore(runtime: fixtureRuntime, databaseURL: database).prepare()
      let blocker = try ObservationSQLiteLock(databaseURL: database)
      try blocker.execute("BEGIN IMMEDIATE")
      defer { XCTAssertNoThrow(try blocker.execute("ROLLBACK")) }
      let observed = WireLifecycleObservation()
      let expected = NSError(domain: "WireAfterNativeExec", code: 47)
      let line =
        try jsonLine(
          request(
            id: 1, method: "tools/call",
            params: [
              "name": "register_work",
              "arguments": ["repositoryPath": fixture.directory.path, "branch": "topic", "summary": "Owned lifecycle control"],
            ])) + "\n"
      // A fresh task owns cancellation so it cannot cancel the XCTest task or later cases.
      let result = Task.detached { () -> Result<Void, Error> in
        Result {
          _ = try MCPWireFixture.capture(
            standardInput: Data(line.utf8), databaseURL: database, timeout: 10,
            afterExec: { pid, home in
              observed.record(pid: pid, home: home)
              if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
              throw expected
            })
        }
      }
      switch await result.value {
      case .success: XCTFail("Post-exec interruption must not return successful output")
      case .failure(let error):
        if cancelled {
          XCTAssertTrue(error is CancellationError, "Cancellation takes precedence after actual MCP cleanup")
        } else {
          XCTAssertEqual((error as NSError).domain, expected.domain);
          XCTAssertEqual((error as NSError).code, expected.code)
        }
      }
      let pid = try XCTUnwrap(observed.pid)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD, "Outer capture must natively join the exact PID observed running MCP")
      XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(observed.home).path), "Joined MCP releases its owned home")
    }
  }

  func testMCPWireCaptureEstablishesOwnedChildHome() throws {
    if MCPFixtureChild.wire.isRunning { return try MCPWireFixture.runNativeChild() }
    let fixture = try NativeOwnershipFixture(prefix: "MCPWireIsolation")
    defer { fixture.clean() }
    do {
      let output = try MCPWireFixture.capture(
        standardInput: Data((try jsonLine(request(id: 1, method: "ping")) + "\n").utf8),
        databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
      XCTAssertEqual(output.status, 0)
      XCTAssertNotNil((try JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any])?["result"])
    } catch { XCTFail("Wire capture must establish its owned child home before fixture input: \(error)") }
  }

  func testMCPWireChildRejectsWrongHomeBeforeFixtureInput() throws {
    try MCPWireFixture.assertNativeChildRejectsWrongHome(configuration: false)
  }

  func testConfigurationChildRejectsWrongHomeBeforeStoreEnumeration() throws {
    try MCPWireFixture.assertNativeChildRejectsWrongHome(configuration: true)
  }

  func testRestrictedGitEnvironmentStripsAmbientNamesAndRetainsPathAndLocale() {
    let inherited = [
      "SL_FIXTURE": "owned", "PATH": "/owned/bin:/usr/bin", "LANG": "en_NZ.UTF-8", "LC_ALL": "C", "HOME": "/owned/home",
      "GIT_DIR": "/poison", "GIT_WORK_TREE": "/poison", "GIT_COMMON_DIR": "/poison", "GIT_INDEX_FILE": "/poison",
      "GIT_OBJECT_DIRECTORY": "/poison", "GIT_ALTERNATE_OBJECT_DIRECTORIES": "/poison", "GIT_CONFIG_COUNT": "1",
      "GIT_CONFIG_KEY_0": "core.worktree", "GIT_CONFIG_VALUE_0": "/poison", "GIT_CONFIG_PARAMETERS": "poison",
      "GIT_CONFIG_GLOBAL": "/poison", "GIT_CONFIG_SYSTEM": "/poison", "GIT_CONFIG_NOSYSTEM": "0", "GIT_UNKNOWN_OVERRIDE": "poison",
    ]
    let restricted = GitDiscoveryEnvironment.restricted(inherited: inherited)
    XCTAssertEqual(restricted.filter { !$0.key.hasPrefix("GIT_") }, inherited.filter { !$0.key.hasPrefix("GIT_") })
    for key in inherited.keys where !key.hasPrefix("GIT_") { XCTAssertEqual(restricted[key], inherited[key]) }
    XCTAssertEqual(
      restricted.filter { $0.key.hasPrefix("GIT_") },
      [
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0",
        "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1",
      ])
  }

  func testActualMCPGitRoutesIgnorePoisonedUnselectedRepositoryEnvironment() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let selected = fixture.url.appendingPathComponent("selected")
    let authorized = selected.appendingPathComponent("repo")
    let unselected = fixture.url.appendingPathComponent("unselected")
    try initializeRepository(at: authorized, branch: "feature/authorized")
    try initializeRepository(at: unselected, branch: "feature/poison")
    XCTAssertFalse(try OwnedDirectory.open(path: authorized.path).hasSameIdentity(as: try OwnedDirectory.open(path: unselected.path)))
    try Data("dirty".utf8).write(to: authorized.appendingPathComponent("README.md"))
    let database = fixture.url.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 1_000_000_000) }), databaseURL: database)
    _ = try store.addWorkspace(path: selected.path)
    let owner = try registerWork(in: store, sessionID: "authorized-owner", repositoryPath: authorized.path, branch: "feature/authorized")
    let poison = try registerWork(in: store, sessionID: "poison-owner", repositoryPath: unselected.path, branch: "feature/poison")
    let administration = unselected.appendingPathComponent(".git")
    let configuration = fixture.url.appendingPathComponent("poison.config")
    try Data("[core]\n\tworktree = \(unselected.path)\n".utf8).write(to: configuration)
    try store.writeFixtureConfiguration()
    let environment = [
      "LOGBOOK_DATABASE_PATH": database.path, "GIT_DIR": administration.path, "GIT_WORK_TREE": unselected.path,
      "GIT_COMMON_DIR": administration.path, "GIT_INDEX_FILE": administration.appendingPathComponent("index").path,
      "GIT_OBJECT_DIRECTORY": administration.appendingPathComponent("objects").path,
      "GIT_ALTERNATE_OBJECT_DIRECTORIES": administration.appendingPathComponent("objects").path, "GIT_CONFIG_COUNT": "1",
      "GIT_CONFIG_KEY_0": "core.worktree", "GIT_CONFIG_VALUE_0": unselected.path,
      "GIT_CONFIG_PARAMETERS": "'core.worktree=\(unselected.path)'", "GIT_CONFIG_GLOBAL": configuration.path,
      "GIT_CONFIG_SYSTEM": configuration.path, "GIT_CONFIG_NOSYSTEM": "0",
    ]
    let responses = try runMCP(
      lines: [
        request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]]),
        request(
          id: 2, method: "tools/call",
          params: [
            "name": "observe_activity",
            "arguments": ["sessionId": owner.sessionID, "harness": "codex", "workingDirectory": authorized.path],
          ]),
      ], databaseURL: database, environment: environment)
    XCTAssertEqual(responses.count, 2)
    for id in [1, 2] {
      let result = try result(for: id, in: responses)
      XCTAssertNotEqual(result["isError"] as? Bool, true)
      let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      XCTAssertEqual(payload as NSDictionary, textPayload as NSDictionary)
      let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
      XCTAssertEqual(payload["count"] as? Int, id == 1 ? 2 : 1, "Authorized hook must credit exactly its current owner")
      let entry = try XCTUnwrap(entries.first { $0["id"] as? String == owner.id })
      XCTAssertEqual(entry["branch"] as? String, owner.branch)
      XCTAssertEqual(entry["sessionId"] as? String, owner.sessionID)
      XCTAssertEqual(entry["repositoryPath"] as? String, owner.repositoryPath)
      if id == 1 {
        XCTAssertEqual(payload["scanComplete"] as? Bool, true, "Authorized Git discovery must complete")
        XCTAssertEqual(payload["scanDiagnostics"] as? [String], [])
        XCTAssertNotNil(entry["observedActivityAt"], "Authorized branch must receive actual Git discovery activity")
        let inert = try XCTUnwrap(entries.first { $0["id"] as? String == poison.id })
        XCTAssertNil(inert["observedActivityAt"])
        XCTAssertNil(entry["harnessActivityAt"])
      } else {
        XCTAssertEqual(entries.map { $0["id"] as? String }, [owner.id])
        XCTAssertNotNil(entry["harnessActivityAt"])
        XCTAssertNil(entry["observedActivityAt"])
        XCTAssertNil(payload["scanComplete"])
        XCTAssertNil(payload["scanDiagnostics"])
      }
    }
    var expected = owner
    expected.harnessActivityAt = try XCTUnwrap(store.item(id: owner.id).harnessActivityAt)
    XCTAssertEqual(try store.item(id: owner.id), expected)
    XCTAssertEqual(try store.item(id: poison.id), poison)
  }

  func testActualDefaultGitRoutesIgnoreOwnedHomeAndXDGConfiguration() throws {
    if MCPFixtureChild.configuration.isRunning { return try verifyGitConfigurationInNativeChild() }
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let selected = fixture.url.appendingPathComponent("selected")
    let authorized = selected.appendingPathComponent("repo")
    try initializeRepository(at: authorized, branch: "feature/authorized")
    try Data("dirty".utf8).write(to: authorized.appendingPathComponent("README.md"))
    let database = fixture.url.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: selected.path)
    let owner = try registerWork(in: store, sessionID: "owner", repositoryPath: authorized.path, branch: "feature/authorized")
    try store.writeFixtureConfiguration()
    for source in ["HOME", "XDG"] {
      let home = fixture.url.appendingPathComponent(source)
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
      let identity = try NativeDirectoryCreationIdentity(at: home)
      defer { XCTAssertNoThrow(try identity.remove(at: home)) }
      let config = home.appendingPathComponent("config")
      for path in [
        home.appendingPathComponent(".codex/sessions"), home.appendingPathComponent(".claude/projects"),
        config.appendingPathComponent("git"),
      ] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
      let poison = source == "HOME" ? home.appendingPathComponent(".gitconfig") : config.appendingPathComponent("git/config")
      try Data("[logbook]\n\tfixture = \(source)\n".utf8).write(to: poison)
      let environment = [
        "HOME": home.path, "CFFIXED_USER_HOME": home.path, "XDG_CONFIG_HOME": config.path,
        "CODEX_HOME": home.appendingPathComponent(".codex").path, "CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path,
      ]
      var inherited = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
      inherited.merge(environment) { _, new in new }
      inherited.merge([
        "LOGBOOK_TEST_CONFIG_HOME": home.path, "LOGBOOK_TEST_CONFIG_REPOSITORY": owner.repositoryPath, "LOGBOOK_TEST_CONFIG_MARKER": source,
        "LOGBOOK_TEST_CONFIG_PATH": poison.path, "LOGBOOK_TEST_CONFIG_DEVICE": String(identity.device),
        "LOGBOOK_TEST_CONFIG_INODE": String(identity.inode), "LOGBOOK_TEST_CONFIG_UID": String(identity.uid),
      ]) { _, new in new }
      let nativeChild = try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: MCPFixtureChild.configuration.arguments, timeout: 20,
        maximumOutputBytes: 256 * 1_024, environment: inherited, afterLaunch: nil)
      let childOutput = String(decoding: nativeChild.standardOutput + nativeChild.standardError, as: UTF8.self)
      XCTAssertEqual(nativeChild.status, 0, childOutput)
      XCTAssertTrue(childOutput.contains("CONFIG_DEFAULTS_VERIFIED \(source)"), childOutput)
      let responses = try runMCP(
        lines: [
          request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]]),
          request(
            id: 2, method: "tools/call",
            params: [
              "name": "observe_activity",
              "arguments": ["sessionId": owner.sessionID, "harness": "codex", "workingDirectory": authorized.path],
            ]),
        ], databaseURL: database, environment: environment)
      let listed = try XCTUnwrap(try result(for: 1, in: responses)["structuredContent"] as? [String: Any])
      XCTAssertEqual(listed["scanComplete"] as? Bool, true, "Actual GitDiscovery default must isolate owned user configuration")
      XCTAssertEqual(listed["scanDiagnostics"] as? [String], [])
      let entries = try XCTUnwrap(listed["entries"] as? [[String: Any]])
      XCTAssertEqual(entries.first?["repositoryPath"] as? String, owner.repositoryPath)
      XCTAssertNotNil(
        entries.first?["observedActivityAt"], "Actual GitDiscovery default must preserve authorized activity under owned user config")
      let observed = try XCTUnwrap(try result(for: 2, in: responses)["structuredContent"] as? [String: Any])
      XCTAssertEqual(observed["count"] as? Int, 1, "Actual GitCheckoutDiscovery default must isolate owned user configuration")
      let credited = try XCTUnwrap(observed["entries"] as? [[String: Any]])
      XCTAssertEqual(credited.first?["id"] as? String, owner.id)
      XCTAssertEqual(credited.first?["repositoryPath"] as? String, owner.repositoryPath)
      XCTAssertNotNil(credited.first?["harnessActivityAt"])
    }
  }

  private func verifyGitConfigurationInNativeChild() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let requested = environment["LOGBOOK_TEST_CONFIG_HOME"] else {
      throw LogbookError.invalid("Missing owned home for configuration child")
    }
    let home = URL(fileURLWithPath: NSHomeDirectory())
    let actual = try MCPWireFixture.sampledHomeIdentity(at: home, environment: environment, prefix: "LOGBOOK_TEST_CONFIG_")
    guard actual.canonical == canonicalPath(URL(fileURLWithPath: requested)),
      String(actual.device) == environment["LOGBOOK_TEST_CONFIG_DEVICE"], String(actual.inode) == environment["LOGBOOK_TEST_CONFIG_INODE"],
      String(actual.uid) == environment["LOGBOOK_TEST_CONFIG_UID"], actual.uid == getuid()
    else { throw LogbookError.invalid("Configuration child home does not match its owned native creation") }
    if environment["LOGBOOK_TEST_CONFIG_COMPARISON_CONTROL"] == "1" {
      print("NATIVE_HOME_COMPARISON_ACCEPTED")
      return
    }
    print("CONFIG_STORE_ENUMERATION_STARTED")
    for store in [".codex/sessions", ".claude/projects"] {
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(store).path), [])
    }
    let repository = try XCTUnwrap(environment["LOGBOOK_TEST_CONFIG_REPOSITORY"])
    let marker = try XCTUnwrap(environment["LOGBOOK_TEST_CONFIG_MARKER"])
    let poison = try XCTUnwrap(environment["LOGBOOK_TEST_CONFIG_PATH"])
    let directory = try OwnedDirectory.open(path: repository)
    let arguments = ["config", "--show-origin", "--get", "logbook.fixture"]
    let control = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", "."] + arguments, timeout: 2, maximumOutputBytes: 16 * 1_024,
      workingDirectoryDescriptor: directory.descriptor, environment: environment.filter { !$0.key.hasPrefix("GIT_") }, afterLaunch: nil)
    XCTAssertEqual(control.status, 0, "Unsanitized owned configuration control must succeed")
    XCTAssertEqual(GitOutput.line(from: control.standardOutput), "file:\(poison)\t\(marker)")
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
      environment: environment)
    let discovery = try GitDiscovery(runtime: runtime).capture(GitDiscoveryQuery(directory: directory, arguments: arguments))
    XCTAssertEqual(discovery.status, 1, "Actual GitDiscovery default must isolate owned user configuration")
    XCTAssertTrue(discovery.standardOutput.isEmpty)
    let checkout = try GitCheckoutDiscovery(runtime: runtime).capture(
      GitCheckoutQuery(ownedDirectory: directory, arguments: arguments, timeout: 2))
    XCTAssertEqual(checkout.status, 1, "Actual GitCheckoutDiscovery default must isolate owned user configuration")
    XCTAssertTrue(checkout.standardOutput.isEmpty)
    print("CONFIG_DEFAULTS_VERIFIED \(marker)")
  }

  func testListWorkUsesNormalizedRepositoryFilterWhenGrantsRemainStable() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPStableFilter")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let repository = root.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    try initializeRepository(at: repository)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    _ = try store.addWorkspace(path: root.path)
    _ = try store.addWorkspace(path: alias.path)
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "main")
    let responses = try runMCP(
      lines: [
        request(
          id: 1, method: "tools/call",
          params: ["name": "list_work", "arguments": ["repositoryPath": alias.appendingPathComponent("repo").path]])
      ], databaseURL: databaseURL)
    let result = try result(for: 1, in: responses)
    let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    XCTAssertEqual(payload["count"] as? Int, 1)
    XCTAssertEqual((payload["entries"] as? [[String: Any]])?.first?["id"] as? String, claim.id)
    let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    let jsonStart = try XCTUnwrap(content.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content[jsonStart...].utf8)) as? [String: Any])
    XCTAssertEqual(textPayload["count"] as? Int, 1)
    XCTAssertEqual((textPayload["entries"] as? [[String: Any]])?.first?["id"] as? String, claim.id)
  }

  /// Git runs a filter whenever it has to compare a file, and a file that was touched is always compared.
  private func runWithEachStatus(_ filter: URL, in repository: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: filter.path)
    try runGit(["config", "filter.probe.clean", "'\(filter.path)'"], at: repository)
    let information = repository.appendingPathComponent(".git/info")
    try FileManager.default.createDirectory(at: information, withIntermediateDirectories: true)
    try Data("README.md filter=probe\n".utf8).write(to: information.appendingPathComponent("attributes"))
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: repository.appendingPathComponent("README.md").path)
  }

  func testListWorkInvalidatesScanWhenWorkspaceChangesDuringGitInspection() throws {
    for changeAlias in [false, true] {
      let directory = try makeTemporaryDirectory(prefix: "MCPWorkspaceChange")
      defer { try? FileManager.default.removeItem(at: directory) }
      let root = directory.appendingPathComponent("root", isDirectory: true)
      let repository = root.appendingPathComponent("repo", isDirectory: true)
      let second = directory.appendingPathComponent("second", isDirectory: true)
      let alias = directory.appendingPathComponent("alias")
      try initializeRepository(at: repository)
      try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("dirty.txt"))
      try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
      let ready = directory.appendingPathComponent("ready")
      let release = directory.appendingPathComponent("release")
      let filter = directory.appendingPathComponent("filter.sh")
      let script = """
        #!/bin/sh
        touch '\(ready.path)'
        count=0
        while [ ! -e '\(release.path)' ] && [ "$count" -lt 200 ]; do
          sleep 0.01
          count=$((count + 1))
        done
        cat
        """
      try script.write(to: filter, atomically: true, encoding: .utf8)
      let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
      let clock = TestDateProvider(Date(timeIntervalSince1970: 2_000_000_000))
      let store = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: databaseURL)
      _ = try store.addWorkspace(path: root.path)
      let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "main")
      let oldAliasClaim: WorkItem?
      if changeAlias {
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        clock.set(claim.updatedAt.addingTimeInterval(1))
        oldAliasClaim = try registerWork(
          in: store, repositoryPath: alias.appendingPathComponent("repo").path, branch: "main", summary: "Alias detail")
        XCTAssertNotEqual(oldAliasClaim?.id, claim.id)
        XCTAssertGreaterThan(try XCTUnwrap(oldAliasClaim).updatedAt, claim.updatedAt)
      } else {
        oldAliasClaim = nil
      }
      let baseline = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: try store.listWorkspaces())
      XCTAssertTrue(baseline.items.contains { $0.branch == "main" && $0.isDirty && $0.detectedActivityAt != nil })
      XCTAssertNotNil(
        ActivityReconciler().merge(
          items: [claim], discoveries: baseline.items, harnessActivity: [], workspaces: try store.listWorkspaces(),
          evaluatedAt: fixtureRuntime.now()
        ).first?.observedActivityAt)
      try store.writeFixtureConfiguration()
      try runWithEachStatus(filter, in: repository)
      let arguments: [String: Any] = changeAlias ? ["repositoryPath": alias.appendingPathComponent("repo").path] : [:]
      let requestData = Data(
        (try jsonLine(request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": arguments])) + "\n").utf8)
      let captured = try MCPWireFixture.capture(
        standardInput: requestData, databaseURL: databaseURL, timeout: 4, maximumOutputBytes: 1_024 * 1_024,
        afterLaunch: {
          defer { try? Data().write(to: release) }
          let nativeClock = ContinuousClock()
          let deadline = nativeClock.now.advanced(by: .seconds(3))
          while !FileManager.default.fileExists(atPath: ready.path) && nativeClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
          guard FileManager.default.fileExists(atPath: ready.path) else {
            throw NSError(domain: "MCPServerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "The filter did not pause discovery"])
          }
          let otherStore = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: databaseURL)
          if changeAlias { _ = try otherStore.addWorkspace(path: alias.path) } else { _ = try otherStore.addWorkspace(path: second.path) }
        })
      XCTAssertEqual(captured.status, 0, String(decoding: captured.standardError, as: UTF8.self))
      let response = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.standardOutput) as? [String: Any])
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      let payload = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      XCTAssertEqual(payload["scanComplete"] as? Bool, false)
      let diagnostics = payload["scanDiagnostics"] as? [String] ?? []
      XCTAssertTrue(diagnostics.contains("Workspaces changed during local discovery; call the tool again."))
      XCTAssertEqual(payload["count"] as? Int, 1)
      XCTAssertEqual((payload["entries"] as? [[String: Any]])?.first?["id"] as? String, oldAliasClaim?.id ?? claim.id)
      if changeAlias { XCTAssertEqual((payload["entries"] as? [[String: Any]])?.first?["summary"] as? String, "Alias detail") }
      XCTAssertNil((payload["entries"] as? [[String: Any]])?.first?["observedActivityAt"])
      let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let jsonStart = try XCTUnwrap(content.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content[jsonStart...].utf8)) as? [String: Any])
      XCTAssertEqual(textPayload["count"] as? Int, 1)
      XCTAssertEqual((textPayload["entries"] as? [[String: Any]])?.first?["id"] as? String, oldAliasClaim?.id ?? claim.id)
    }
  }

  func testProtocolInitializationToolDiscoveryPingAndUnknownMethod() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPProtocol")
    defer { try? FileManager.default.removeItem(at: directory) }
    let responses = try runMCP(
      lines: [
        request(id: 1, method: "initialize", params: ["protocolVersion": "2025-06-18", "clientInfo": ["name": "Codex"]]),
        request(id: 2, method: "tools/list"), request(id: 3, method: "ping"), request(id: 4, method: "unsupported/method"),
        ["jsonrpc": "2.0", "method": "notifications/initialized"],
      ], databaseURL: directory.appendingPathComponent("logbook.sqlite3"))

    XCTAssertEqual(responses.count, 4)
    let initialize = try result(for: 1, in: responses)
    XCTAssertEqual(initialize["protocolVersion"] as? String, "2025-06-18")
    XCTAssertEqual((initialize["serverInfo"] as? [String: Any])?["name"] as? String, "logbook")
    let listed = try result(for: 2, in: responses)
    let names = (listed["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
    XCTAssertEqual(
      names,
      [
        "register_work", "update_work", "heartbeat", "observe_activity", "handoff_work", "complete_work", "list_work", "list_repositories",
        "create_worktree", "request_review", "read_review", "answer_review_comment", "read_checks", "open_inbox", "list_contacts",
        "send_message", "read_messages", "acknowledge_message", "resolve_conversation",
      ])
    XCTAssertNotNil(try result(for: 3, in: responses))
    XCTAssertEqual(((try response(for: 4, in: responses))["error"] as? [String: Any])?["code"] as? Int, -32601)
  }

  func testGeneratedMCPSessionTitleSurvivesObservedIdentityAdoption() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPAdoptedTitle")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository, branch: "topic")
    let database = directory.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: directory.path)
    let responses = try runMCP(
      lines: [
        request(
          id: 1, method: "tools/call",
          params: [
            "name": "register_work",
            "arguments": [
              "harness": "codex", "sessionTitle": "Recognizable fallback", "repositoryPath": repository.path, "branch": "topic",
              "summary": "Work",
            ],
          ]),
        request(
          id: 2, method: "tools/call",
          params: [
            "name": "observe_activity",
            "arguments": ["harness": "codex", "sessionId": "actual-owner", "workingDirectory": repository.path],
          ]),
        request(
          id: 3, method: "tools/call",
          params: [
            "name": "register_work",
            "arguments": [
              "harness": "codex", "sessionId": "actual-owner", "repositoryPath": repository.path, "branch": "another",
              "summary": "More work",
            ],
          ]),
      ], databaseURL: database)
    let initial = try XCTUnwrap(try result(for: 1, in: responses)["structuredContent"] as? [String: Any])
    XCTAssertTrue(try XCTUnwrap(initial["sessionId"] as? String).hasPrefix("mcp-"))
    for id in [1, 2, 3] {
      let response = try result(for: id, in: responses)
      XCTAssertNotEqual(response["isError"] as? Bool, true, "Request \(id) failed: \(response)")
    }
    let items = try store.snapshot().items
    XCTAssertEqual(items.map(\.sessionID), ["actual-owner", "actual-owner"])
    XCTAssertEqual(items.map(\.sessionTitle), ["Recognizable fallback", "Recognizable fallback"])
  }

  func testTitleArgumentsAreConsumedAndPublishedAcrossMCPClaims() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPTitleContract")
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appendingPathComponent("logbook.sqlite3")
    let arguments: [String: Any] = [
      "sessionId": "title-session", "harness": "codex", "sessionTitle": "First title", "repositoryPath": "/work", "branch": "topic",
      "summary": "Feature",
    ]
    let registered = try callTool("register_work", arguments: arguments, databaseURL: database)
    XCTAssertEqual(registered["sessionTitle"] as? String, "First title")
    let workID = try XCTUnwrap(registered["id"] as? String)
    let updated = try callTool("update_work", arguments: ["workId": workID, "sessionTitle": "Renamed title"], databaseURL: database)
    XCTAssertEqual(updated["sessionTitle"] as? String, "Renamed title")
    let another = try callTool(
      "register_work",
      arguments: [
        "sessionId": "title-session", "harness": "codex", "repositoryPath": "/work", "branch": "other", "summary": "Another claim",
      ], databaseURL: database)
    XCTAssertEqual(another["sessionTitle"] as? String, "Renamed title")
    XCTAssertEqual(try LogbookStore(runtime: fixtureRuntime, databaseURL: database).item(id: workID).sessionTitle, "Renamed title")
  }

  func testPublishedToolSchemasMatchTheOwnedArgumentContract() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPSchemas")
    defer { try? FileManager.default.removeItem(at: directory) }
    let responses = try runMCP(
      lines: [request(id: 1, method: "tools/list")], databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let definitions = try XCTUnwrap((try result(for: 1, in: responses))["tools"] as? [[String: Any]])
    let expected: [String: (required: Set<String>, properties: [String: String], enumerations: [String: Set<String>])] = [
      "open_inbox": (
        ["workId", "sessionId", "harness"], ["workId": "string", "sessionId": "string", "harness": "string", "delivery": "string"],
        ["delivery": ["pull", "claude-channel", "codex-queue", "grok-monitor"]]
      ), "list_contacts": ([], [:], [:]),
      "send_message": (
        ["toWorkId", "text", "requestId"], ["toWorkId": "string", "text": "string", "requestId": "string", "replyTo": "string"], [:]
      ), "read_messages": ([], ["afterMessageId": "string"], [:]), "acknowledge_message": (["messageId"], ["messageId": "string"], [:]),
      "resolve_conversation": (["messageId"], ["messageId": "string"], [:]),
      "register_work": (
        ["repositoryPath", "branch", "summary"],
        [
          "sessionId": "string", "harness": "string", "sessionTitle": "string", "theme": "string", "repositoryPath": "string",
          "branch": "string", "summary": "string", "worktreePath": "string", "pullRequestUrl": "string", "pullRequestState": "string",
          "checkStatus": "string",
        ], ["pullRequestState": ["draft", "open", "merged", "closed"], "checkStatus": ["unknown", "pending", "passing", "failing"]]
      ),
      "update_work": (
        ["workId"],
        [
          "workId": "string", "sessionTitle": "string", "status": "string", "summary": "string", "theme": "string",
          "pullRequestUrl": "string", "pullRequestState": "string", "checkStatus": "string",
        ],
        [
          "status": ["active", "waiting", "blocked", "completed", "abandoned"], "pullRequestState": ["draft", "open", "merged", "closed"],
          "checkStatus": ["unknown", "pending", "passing", "failing"],
        ]
      ), "heartbeat": (["workId"], ["workId": "string"], [:]),
      "observe_activity": (
        ["sessionId", "harness", "workingDirectory"],
        ["sessionId": "string", "harness": "string", "workingDirectory": "string", "event": "string"], [:]
      ), "handoff_work": (["workId", "toSessionId", "harness"], ["workId": "string", "toSessionId": "string", "harness": "string"], [:]),
      "complete_work": (["workId"], ["workId": "string", "outcome": "string", "abandoned": "boolean"], [:]),
      "list_work": (
        [], ["sessionId": "string", "theme": "string", "repositoryPath": "string", "status": "string", "includeClosed": "boolean"],
        ["status": ["active", "waiting", "blocked", "completed", "abandoned"]]
      ), "list_repositories": ([], ["repositoryPath": "string"], [:]),
      "create_worktree": (["repositoryPath", "branch"], ["repositoryPath": "string", "branch": "string", "startingFrom": "string"], [:]),
      "request_review": (["workId"], ["workId": "string", "note": "string"], [:]), "read_review": (["workId"], ["workId": "string"], [:]),
      "answer_review_comment": (
        ["workId", "commentId", "solved"],
        ["workId": "string", "commentId": "string", "solved": "boolean", "text": "string", "commit": "string"], [:]
      ), "read_checks": (["checkoutPath"], ["checkoutPath": "string"], [:]),
    ]
    XCTAssertEqual(Set(definitions.compactMap { $0["name"] as? String }), Set(expected.keys))
    let registration = try XCTUnwrap(definitions.first { $0["name"] as? String == "register_work" })
    let registrationSchema = try XCTUnwrap(registration["inputSchema"] as? [String: Any])
    let registrationProperties = try XCTUnwrap(registrationSchema["properties"] as? [String: [String: Any]])
    XCTAssertEqual(
      registrationProperties["pullRequestState"]?["description"] as? String,
      "Omit to preserve the current pull request state only when the effective pull request URL is unchanged; changing or clearing the URL resets it."
    )
    XCTAssertEqual(
      registrationProperties["checkStatus"]?["description"] as? String,
      "Omit to preserve the current check status when the effective pull request URL is unchanged; a URL change, including clearing a previously present URL, resets it. Pass unknown to reset it."
    )
    for definition in definitions {
      let name = try XCTUnwrap(definition["name"] as? String)
      let contract = try XCTUnwrap(expected[name])
      let schema = try XCTUnwrap(definition["inputSchema"] as? [String: Any])
      XCTAssertEqual(schema["type"] as? String, "object", name)
      XCTAssertEqual(schema["additionalProperties"] as? Bool, false, name)
      XCTAssertEqual(Set(schema["required"] as? [String] ?? []), contract.required, name)
      let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
      XCTAssertEqual(Set(properties.keys), Set(contract.properties.keys), name)
      for (key, type) in contract.properties {
        XCTAssertEqual(properties[key]?["type"] as? String, type, "\(name).\(key)")
        XCTAssertEqual(Set(properties[key]?["enum"] as? [String] ?? []), contract.enumerations[key] ?? [], "\(name).\(key)")
      }
    }
  }

  func testProtocolRejectsOversizedInvalidVersionAndMissingToolName() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPProtocolGuards")
    defer { try? FileManager.default.removeItem(at: directory) }
    let oversized = "{\"jsonrpc\":\"2.0\",\"id\":1,\"padding\":\"\(String(repeating: "x", count: 1_048_576))\"}"
    let responses = try runMCP(
      rawLines: [
        oversized, try jsonLine(["jsonrpc": "1.0", "id": 2, "method": "ping"]),
        try jsonLine(request(id: 3, method: "tools/call", params: ["arguments": [:]])),
      ], databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    XCTAssertEqual((responses[0]["error"] as? [String: Any])?["code"] as? Int, -32600)
    XCTAssertEqual((responses[0]["error"] as? [String: Any])?["message"] as? String, "Request exceeds the one-megabyte limit")
    XCTAssertEqual(((try response(for: 2, in: responses))["error"] as? [String: Any])?["code"] as? Int, -32600)
    XCTAssertEqual(((try response(for: 2, in: responses))["error"] as? [String: Any])?["message"] as? String, "Invalid JSON-RPC version")
    XCTAssertEqual(((try response(for: 3, in: responses))["error"] as? [String: Any])?["code"] as? Int, -32602)
    XCTAssertEqual(((try response(for: 3, in: responses))["error"] as? [String: Any])?["message"] as? String, "Tool name is required")
  }

  @MainActor func testListWorkAndAppAgreeOnDriftedAndStaleGitClaims() async throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPActivityParity")
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(ownedFixture.matchesCurrentPath, "Fixture identity must match before removal")
      XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      print("Owned fixture removed: \(directory.path)")
    }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    try initializeRepository(at: repository)
    try runGit(["switch", "-c", "feature/activity"], at: repository)
    try Data("new work\n".utf8).write(to: repository.appendingPathComponent("work.txt"))
    try runGit(["add", "work.txt"], at: repository)
    try fixtureGit(["commit", "-m", "Recent work"], at: repository, options: FixtureGitOptions(commitDate: "@1599999940 +0000"))

    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let oldClock = evaluatedAt.addingTimeInterval(-3 * 24 * 60 * 60)
    let store = LogbookStore(runtime: fixtureRuntime.replacingNow({ oldClock }), databaseURL: databaseURL)
    _ = try store.addWorkspace(path: workspace.path)
    let driftedClaim = try store.register(
      WorkRegistration(
        sessionID: "activity-owner", harness: "codex", repositoryPath: repository.path, branch: "feature/activity", summary: "Work"))
    let staleClaim = try store.register(
      WorkRegistration(
        sessionID: "inactive-owner", harness: "codex", repositoryPath: repository.path, branch: "feature/inactive", summary: "Old work"))
    XCTAssertEqual(
      try store.observeActivity(sessionID: driftedClaim.sessionID, harness: "codex", workingDirectory: repository.path).map(\.id),
      [driftedClaim.id])
    let persistedHook = try XCTUnwrap(store.item(id: driftedClaim.id).harnessActivityAt)
    XCTAssertEqual(persistedHook, oldClock)
    let codex = directory.appendingPathComponent("codex-sessions")
    let claude = directory.appendingPathComponent("claude-projects")
    for root in [codex, claude] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
    let harness = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store,
      discovery: GitDiscovery(runtime: fixtureRuntime.replacingNow({ evaluatedAt })), harnessActivityDiscovery: harness)
    await model.refresh()
    XCTAssertNil(model.errorMessage)
    XCTAssertTrue(model.discoveryDiagnostics.isEmpty)
    let nativeResponses = try runNativeMCP(
      lines: [request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]])], store: store, harness: harness,
      now: { evaluatedAt })
    let payload = try XCTUnwrap((try result(for: 1, in: nativeResponses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(payload["scanComplete"] as? Bool, true)
    XCTAssertEqual(payload["scanDiagnostics"] as? [String], [])
    let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
    let inferredEntry = try XCTUnwrap(entries.first { $0["id"] as? String == driftedClaim.id })
    let appActivity = try XCTUnwrap(model.workspaceFilteredItems.first { $0.id == driftedClaim.id }?.observedActivityAt)
    XCTAssertEqual(ISO8601DateFormatter().string(from: appActivity), inferredEntry["observedActivityAt"] as? String)
    XCTAssertEqual(appActivity, evaluatedAt.addingTimeInterval(-60))
    for (claim, stale, drifted) in [(driftedClaim, false, true), (staleClaim, true, false)] {
      let appItem = try XCTUnwrap(model.workspaceFilteredItems.first { $0.id == claim.id })
      let entry = try XCTUnwrap(entries.first { $0["id"] as? String == claim.id })
      XCTAssertEqual(appItem.isStale(at: evaluatedAt), stale)
      XCTAssertEqual(appItem.isDrifted(at: evaluatedAt), drifted)
      XCTAssertEqual(entry["stale"] as? Bool, appItem.isStale(at: evaluatedAt))
      XCTAssertEqual(entry["drifted"] as? Bool, appItem.isDrifted(at: evaluatedAt))
    }
    XCTAssertNotNil(inferredEntry["harnessActivityAt"])
    try store.writeFixtureConfiguration()
    let response = try runMCP(
      lines: [request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]])], databaseURL: databaseURL)
    let wireResult = try result(for: 1, in: response)
    let wirePayload = try XCTUnwrap(wireResult["structuredContent"] as? [String: Any])
    let wireDiagnostics = try XCTUnwrap(wirePayload["scanDiagnostics"] as? [String])
    XCTAssertEqual(wirePayload["scanComplete"] as? Bool, wireDiagnostics.isEmpty)
    print("Native wire scan diagnostics: \(wireDiagnostics)")
    let textContent = try XCTUnwrap((wireResult["content"] as? [[String: Any]])?.first?["text"] as? String)
    let jsonStart = try XCTUnwrap(textContent.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(textContent[jsonStart...].utf8)) as? [String: Any])
    let textEntry = try XCTUnwrap((textPayload["entries"] as? [[String: Any]])?.first { $0["id"] as? String == driftedClaim.id })
    XCTAssertEqual(textEntry["observedActivityAt"] as? String, inferredEntry["observedActivityAt"] as? String)
    XCTAssertEqual(textEntry["harnessActivityAt"] as? String, inferredEntry["harnessActivityAt"] as? String)
    XCTAssertEqual(try store.item(id: driftedClaim.id).harnessActivityAt, persistedHook)
    let writeAcknowledgement = try callTool(
      "register_work",
      arguments: [
        "sessionId": driftedClaim.sessionID, "harness": "codex", "repositoryPath": repository.path, "branch": driftedClaim.branch,
        "summary": "Work",
      ], databaseURL: databaseURL)
    XCTAssertNil(writeAcknowledgement["observedActivityAt"], "A mutation response must not wait for discovery reconciliation")
    XCTAssertEqual(writeAcknowledgement["harnessActivityAt"] as? String, inferredEntry["harnessActivityAt"] as? String)
    XCTAssertEqual(try store.item(id: driftedClaim.id).harnessActivityAt, persistedHook)
  }

  func testRegisterWorkSkipsMissingWorkspaceScanButListWorkReportsIt() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPMutationScan")
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("missing-workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    _ = try LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).addWorkspace(path: workspace.path)
    try FileManager.default.removeItem(at: workspace)

    let registration = try runMCPWithDiagnostics(
      rawLines: [
        jsonLine(
          request(
            id: 1, method: "tools/call",
            params: [
              "name": "register_work",
              "arguments": [
                "sessionId": "owner", "harness": "codex", "repositoryPath": workspace.path + "/repo", "branch": "main", "summary": "Work",
              ],
            ]))
      ], databaseURL: databaseURL)
    let registered = try result(for: 1, in: registration.responses)
    XCTAssertEqual(registered["isError"] as? Bool, nil)
    XCTAssertFalse(registration.standardError.contains("Workspace is unavailable"))

    let listing = try runMCPWithDiagnostics(
      rawLines: [jsonLine(request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]]))], databaseURL: databaseURL)
    let payload = try XCTUnwrap((try result(for: 1, in: listing.responses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(payload["scanComplete"] as? Bool, false)
    XCTAssertTrue((payload["scanDiagnostics"] as? [String] ?? []).contains { $0.contains("Workspace is unavailable") })
    XCTAssertTrue(listing.standardError.contains("Workspace is unavailable"))
  }

  func testRunningServerLoadsEachConfigurationChangeAndReportsAFileItCannotUse() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPConfiguration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("workspace/repo")
    try initializeRepository(at: repository, branch: "feature/listed")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    try registerWork(in: store, repositoryPath: repository.path, branch: "feature/listed")
    let configuration = store.fixtureConfiguration
    let responses = RequestEvaluationResponses()
    var server = MCPServer(
      store: store, environment: [:], now: fixtureRuntime.now, discovery: GitDiscovery(runtime: fixtureRuntime),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(), writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
    func call(_ name: String, _ arguments: [String: String]) throws -> [String: Any] {
      server.process(line: try jsonLine(request(id: 1, method: "tools/call", params: ["name": name, "arguments": arguments])))
      let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().last)) as? [String: Any])
      return try XCTUnwrap(try result(for: 1, in: [response])["structuredContent"] as? [String: Any])
    }
    func list() throws -> [String: Any] { try call("list_work", [:]) }
    XCTAssertEqual(try list()["scanDiagnostics"] as? [String], ["No workspaces configured; local discovery was not run."])
    try configuration.update(for: store) { _ in
      [.addWorkspace(.init(name: "w", root: repository.deletingLastPathComponent().path, repositories: [.init(name: "repo")]))]
    }
    let added = try list()
    XCTAssertEqual(added["scanComplete"] as? Bool, true)
    let entry = try XCTUnwrap((added["entries"] as? [[String: Any]])?.first { $0["branch"] as? String == "feature/listed" })
    XCTAssertNotNil(entry["observedActivityAt"], "Only a scan of the listed repository finds activity on the branch")
    XCTAssertEqual(try store.listWorkspaces().map { $0.repositories == [$0.path + "/repo"] }, [true])
    try configuration.update(for: store) { _ in [.setWorkspace("w", .name("renamed"))] }
    _ = try call("observe_activity", ["sessionId": "other", "harness": "codex", "workingDirectory": repository.path])
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["renamed"])
    try Data("version: 1\nworkspaces:\n  - nome: w\n".utf8).write(to: configuration.fileURL)
    let broken = try list()
    XCTAssertEqual(broken["scanComplete"] as? Bool, false)
    XCTAssertTrue((broken["scanDiagnostics"] as? [String])?.first?.contains("Line 3: “nome” isn’t a setting here") == true, "\(broken)")
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["renamed"])
    let observed = try call("observe_activity", ["sessionId": "session-1", "harness": "codex", "workingDirectory": repository.path])
    XCTAssertEqual(observed["count"] as? Int, 1, "A file that cannot be loaded must not stop activity from being credited: \(observed)")
    try Data("# emptied\n".utf8).write(to: configuration.fileURL)
    let emptied = try list()
    XCTAssertEqual(emptied["scanComplete"] as? Bool, false)
    XCTAssertTrue((emptied["scanDiagnostics"] as? [String])?.first?.contains("There is no configuration in") == true, "\(emptied)")
  }

  func testMutationsSkipFullWorkspaceDiscoveryWhileListWorkRunsIt() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPMutationDiscovery")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("workspace/repo")
    try initializeRepository(at: repository)
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("dirty.txt"))
    let probe = directory.appendingPathComponent("probe")
    let filter = directory.appendingPathComponent("filter.sh")
    try Data("#!/bin/sh\nprintf 'scan\\n' >> '\(probe.path)'\ncat\n".utf8).write(to: filter)
    try runWithEachStatus(filter, in: repository)
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    _ = try store.addWorkspace(path: repository.deletingLastPathComponent().path)
    try store.writeFixtureConfiguration()
    let registered = try callTool(
      "register_work",
      arguments: ["sessionId": "owner", "harness": "codex", "repositoryPath": repository.path, "branch": "main", "summary": "Work"],
      databaseURL: databaseURL)
    let workID = try XCTUnwrap(registered["id"] as? String)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "register_work scanned the workspace")
    _ = try callTool("update_work", arguments: ["workId": workID, "summary": "Updated"], databaseURL: databaseURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "update_work scanned the workspace")
    _ = try callTool("heartbeat", arguments: ["workId": workID], databaseURL: databaseURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "heartbeat scanned the workspace")
    _ = try callTool(
      "observe_activity", arguments: ["sessionId": "owner", "harness": "codex", "workingDirectory": repository.path],
      databaseURL: databaseURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "observe_activity scanned the workspace")
    _ = try callTool(
      "handoff_work", arguments: ["workId": workID, "toSessionId": "next", "harness": "claude-code"], databaseURL: databaseURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "handoff_work scanned the workspace")
    _ = try callTool("complete_work", arguments: ["workId": workID], databaseURL: databaseURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: probe.path), "complete_work scanned the workspace")
    _ = try callTool("list_work", arguments: [:], databaseURL: databaseURL)
    XCTAssertTrue(FileManager.default.fileExists(atPath: probe.path), "list_work did not exercise full workspace discovery")
  }

  func testClearingAlreadyAbsentPRURLPreservesOmittedChecksOnWire() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPAbsentClear")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("claims.sqlite3")
    let identity: [String: Any] = [
      "sessionId": "owner", "harness": "codex", "repositoryPath": "/work/Repo", "branch": "feature/work", "summary": "Work",
    ]
    let first = try callTool(
      "register_work", arguments: identity.merging(["checkStatus": "failing"]) { _, new in new }, databaseURL: databaseURL)
    let responses = try runMCP(
      lines: [
        request(
          id: 1, method: "tools/call",
          params: ["name": "register_work", "arguments": identity.merging(["pullRequestUrl": ""]) { _, new in new }])
      ], databaseURL: databaseURL)
    let response = try result(for: 1, in: responses)
    let structured = try XCTUnwrap(response["structuredContent"] as? [String: Any])
    let text = try XCTUnwrap((response["content"] as? [[String: Any]])?.first?["text"] as? String)
    let start = try XCTUnwrap(text.firstIndex(of: "{"))
    let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
    for value in [structured, decoded] {
      XCTAssertEqual(value["id"] as? String, first["id"] as? String)
      XCTAssertNil(value["pullRequestUrl"])
      XCTAssertEqual(value["checkStatus"] as? String, "failing")
    }
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).item(id: XCTUnwrap(first["id"] as? String)).checkStatus, .failing)
  }

  func testRegisterWorkPreservesOmittedMetadataAndAllowsExplicitClears() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPReregistration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let worktree = directory.appendingPathComponent("worktree").path
    let pullRequestURL = "https://github.com/acme/repo/pull/7"
    let identity: [String: Any] = [
      "sessionId": "owner", "harness": "codex", "repositoryPath": "/work/Repo", "branch": "feature/work", "summary": "First work",
    ]
    var initial = identity
    initial.merge([
      "theme": "Orchard", "worktreePath": worktree, "pullRequestUrl": pullRequestURL, "pullRequestState": "draft", "checkStatus": "pending",
    ]) { _, new in new }
    let first = try callTool("register_work", arguments: initial, databaseURL: databaseURL)
    var omitted = identity
    omitted["summary"] = "Continued work"
    let second = try callTool("register_work", arguments: omitted, databaseURL: databaseURL)
    XCTAssertEqual(second["id"] as? String, first["id"] as? String)
    let persisted = try XCTUnwrap(LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).list().first)
    for value in [
      second, try XCTUnwrap((callTool("list_work", arguments: [:], databaseURL: databaseURL)["entries"] as? [[String: Any]])?.first),
    ] {
      XCTAssertEqual(value["theme"] as? String, "Orchard")
      XCTAssertEqual(value["worktreePath"] as? String, worktree)
      XCTAssertEqual(value["pullRequestUrl"] as? String, pullRequestURL)
      XCTAssertEqual(value["pullRequestState"] as? String, "draft")
      XCTAssertEqual(value["checkStatus"] as? String, "pending")
      XCTAssertEqual(value["summary"] as? String, "Continued work")
    }
    XCTAssertEqual(persisted.theme, "Orchard")
    XCTAssertEqual(persisted.worktreePath, worktree)
    XCTAssertEqual(persisted.pullRequestURL, pullRequestURL)
    XCTAssertEqual(persisted.pullRequestState, .draft)
    XCTAssertEqual(persisted.checkStatus, .pending)

    var cleared = identity
    cleared.merge(["worktreePath": "", "pullRequestUrl": "", "checkStatus": "unknown"]) { _, new in new }
    let resetResponses = try runMCP(
      lines: [request(id: 1, method: "tools/call", params: ["name": "register_work", "arguments": cleared])], databaseURL: databaseURL)
    let resetResult = try result(for: 1, in: resetResponses)
    let reset = try XCTUnwrap(resetResult["structuredContent"] as? [String: Any])
    let resetText = try XCTUnwrap((resetResult["content"] as? [[String: Any]])?.first?["text"] as? String)
    let jsonStart = try XCTUnwrap(resetText.firstIndex(of: "{"))
    let textReset = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resetText[jsonStart...].utf8)) as? [String: Any])
    XCTAssertNil(reset["worktreePath"])
    XCTAssertNil(reset["pullRequestUrl"])
    XCTAssertNil(reset["pullRequestState"])
    XCTAssertNil(textReset["pullRequestState"])
    XCTAssertEqual(reset["checkStatus"] as? String, "unknown")
    let resetItem = try XCTUnwrap(LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).list().first)
    XCTAssertNil(resetItem.worktreePath)
    XCTAssertNil(resetItem.pullRequestURL)
    XCTAssertNil(resetItem.pullRequestState)
    XCTAssertEqual(resetItem.checkStatus, .unknown)
  }

  func testListWorkExposesIncompleteDiscoveryAndKeepsUnselectedAliasesInert() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPDiscoveryCompleteness")
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(ownedFixture.matchesCurrentPath, "Fixture identity must match before removal")
      XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      print("Owned fixture removed: \(directory.path)")
    }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    let externalAlias = directory.appendingPathComponent("external-alias")
    try initializeRepository(at: repository)
    try FileManager.default.createSymbolicLink(at: externalAlias, withDestinationURL: repository)
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    _ = try store.addWorkspace(path: workspace.path)
    let canonical = try store.register(
      WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: repository.path, branch: "main", summary: "Work"))
    let inertAlias = try callTool(
      "register_work",
      arguments: ["sessionId": "owner", "harness": "codex", "repositoryPath": externalAlias.path, "branch": "main", "summary": "Alias"],
      databaseURL: databaseURL)
    XCTAssertNotEqual(inertAlias["id"] as? String, canonical.id)
    XCTAssertEqual(inertAlias["repositoryPath"] as? String, externalAlias.standardizedFileURL.path)
    let codex = directory.appendingPathComponent("codex-sessions")
    let claude = directory.appendingPathComponent("claude-projects")
    for root in [codex, claude] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
    let harness = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    let nativeResponses = try runNativeMCP(
      lines: [request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": ["repositoryPath": externalAlias.path]])],
      store: store, harness: harness, now: fixtureRuntime.now)
    let aliasFiltered = try XCTUnwrap((try result(for: 1, in: nativeResponses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(aliasFiltered["count"] as? Int, 1)
    XCTAssertEqual((aliasFiltered["entries"] as? [[String: Any]])?.first?["id"] as? String, inertAlias["id"] as? String)
    XCTAssertEqual(aliasFiltered["scanComplete"] as? Bool, true)
    XCTAssertEqual(aliasFiltered["scanDiagnostics"] as? [String], [])

    try FileManager.default.removeItem(at: workspace)
    let incomplete = try callTool("list_work", arguments: [:], databaseURL: databaseURL)
    XCTAssertEqual(incomplete["scanComplete"] as? Bool, false)
    XCTAssertTrue((incomplete["scanDiagnostics"] as? [String] ?? []).contains { $0.contains("Workspace is unavailable") })
    XCTAssertEqual(incomplete["count"] as? Int, 2)
  }

  func testToolLifecycleAcrossIndependentMCPProcesses() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPLifecycle")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let registered = try callTool(
      "register_work",
      arguments: [
        "sessionId": "session-a", "harness": "codex", "theme": "Export", "repositoryPath": "/work/API", "branch": "feature/export",
        "summary": "Build export", "pullRequestUrl": "https://github.com/acme/api/pull/1", "pullRequestState": "draft",
        "checkStatus": "pending",
      ], databaseURL: databaseURL)
    let workID = try XCTUnwrap(registered["id"] as? String)
    XCTAssertEqual(registered["status"] as? String, "active")
    XCTAssertEqual(registered["drifted"] as? Bool, false)
    XCTAssertNil(registered["outOfSync"])

    let updated = try callTool(
      "update_work",
      arguments: [
        "workId": workID, "status": "waiting", "summary": "Awaiting review", "theme": "Exports", "pullRequestState": "open",
        "checkStatus": "passing",
      ], databaseURL: databaseURL)
    XCTAssertEqual(updated["status"] as? String, "waiting")
    XCTAssertEqual(updated["summary"] as? String, "Awaiting review")
    XCTAssertEqual(updated["checkStatus"] as? String, "passing")

    let heartbeat = try callTool("heartbeat", arguments: ["workId": workID], databaseURL: databaseURL)
    XCTAssertEqual(heartbeat["id"] as? String, workID)
    let handedOff = try callTool(
      "handoff_work", arguments: ["workId": workID, "toSessionId": "session-b", "harness": "claude-code"], databaseURL: databaseURL)
    XCTAssertEqual(handedOff["sessionId"] as? String, "session-b")
    XCTAssertEqual(handedOff["harness"] as? String, "claude-code")
    XCTAssertEqual(handedOff["status"] as? String, "active")

    let listed = try callTool(
      "list_work", arguments: ["sessionId": "session-b", "theme": "Exports", "repositoryPath": "/work/API"], databaseURL: databaseURL)
    XCTAssertEqual(listed["count"] as? Int, 1)

    let completed = try callTool(
      "complete_work", arguments: ["workId": workID, "outcome": "Merged", "abandoned": false], databaseURL: databaseURL)
    XCTAssertEqual(completed["status"] as? String, "completed")
    XCTAssertEqual(completed["summary"] as? String, "Merged")
    XCTAssertNotNil(completed["closedAt"])
    let current = try callTool("list_work", arguments: [:], databaseURL: databaseURL)
    XCTAssertEqual(current["count"] as? Int, 0)
    let historical = try callTool("list_work", arguments: ["includeClosed": true], databaseURL: databaseURL)
    XCTAssertEqual(historical["count"] as? Int, 1)
  }

  func testExplicitBlankThemeAndClearedPullRequestAreReflectedOnTheWire() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPFieldClearing")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let base: [String: Any] = [
      "sessionId": "owner", "harness": "codex", "repositoryPath": "/work/app", "branch": "feature", "summary": "Build app",
    ]
    var initial = base
    initial["theme"] = "Exports"
    initial["pullRequestUrl"] = "https://github.com/acme/app/pull/1"
    initial["pullRequestState"] = "draft"
    let registered = try callTool("register_work", arguments: initial, databaseURL: databaseURL)
    let workID = try XCTUnwrap(registered["id"] as? String)

    var resetTheme = base
    resetTheme["theme"] = ""
    let reset = try callTool("register_work", arguments: resetTheme, databaseURL: databaseURL)
    XCTAssertEqual(reset["theme"] as? String, "Unsorted")
    XCTAssertEqual(reset["pullRequestState"] as? String, "draft")

    let cleared = try callTool("update_work", arguments: ["workId": workID, "pullRequestUrl": ""], databaseURL: databaseURL)
    XCTAssertNil(cleared["pullRequestUrl"])
    XCTAssertNil(cleared["pullRequestState"])
    let listed = try callTool("list_work", arguments: ["sessionId": "owner"], databaseURL: databaseURL)
    let entry = try XCTUnwrap((listed["entries"] as? [[String: Any]])?.first)
    XCTAssertEqual(entry["theme"] as? String, "Unsorted")
    XCTAssertNil(entry["pullRequestState"])
  }

  func testAbandonmentAndExplicitStatusFiltering() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPAbandon")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let registered = try callTool(
      "register_work",
      arguments: ["sessionId": "s", "harness": "codex", "repositoryPath": "/work/App", "branch": "fix/a", "summary": "Fix"],
      databaseURL: databaseURL)
    let id = try XCTUnwrap(registered["id"] as? String)
    let abandoned = try callTool(
      "complete_work", arguments: ["workId": id, "outcome": "Superseded", "abandoned": true], databaseURL: databaseURL)
    XCTAssertEqual(abandoned["status"] as? String, "abandoned")
    let listed = try callTool("list_work", arguments: ["status": "abandoned"], databaseURL: databaseURL)
    XCTAssertEqual(listed["count"] as? Int, 1)
  }

  func testListWorkFiltersEachPredicateAgainstCompetingClaims() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPFilterPredicates")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let cases: [(session: String, theme: String, repository: String, branch: String)] = [
      ("owner", "Target", "/work/target", "one"), ("other", "Target", "/work/target", "two"), ("owner", "Other", "/work/target", "three"),
      ("owner", "Target", "/work/other", "four"), ("owner", "Target", "/work/target", "closed"),
    ]
    var ids: [String] = []
    for item in cases {
      let result = try callTool(
        "register_work",
        arguments: [
          "sessionId": item.session, "harness": "codex", "theme": item.theme, "repositoryPath": item.repository, "branch": item.branch,
          "summary": item.branch,
        ], databaseURL: databaseURL)
      ids.append(try XCTUnwrap(result["id"] as? String))
    }
    _ = try callTool("complete_work", arguments: ["workId": ids[4], "outcome": "Done"], databaseURL: databaseURL)
    func matchingIDs(_ arguments: [String: Any]) throws -> Set<String> {
      let payload = try callTool("list_work", arguments: arguments, databaseURL: databaseURL)
      let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
      return Set(entries.compactMap { $0["id"] as? String })
    }
    XCTAssertEqual(try matchingIDs(["sessionId": "owner"]), Set([ids[0], ids[2], ids[3]]))
    XCTAssertEqual(try matchingIDs(["theme": "Target"]), Set([ids[0], ids[1], ids[3]]))
    XCTAssertEqual(try matchingIDs(["repositoryPath": "/work/target"]), Set([ids[0], ids[1], ids[2]]))
    XCTAssertEqual(try matchingIDs(["status": "active"]), Set(ids.prefix(4)))
    XCTAssertEqual(try matchingIDs(["status": "completed", "includeClosed": true]), Set([ids[4]]))
    XCTAssertEqual(try matchingIDs(["includeClosed": true]), Set(ids))
  }

  func testHarnessAndSessionInferenceFromEnvironmentAndClient() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPInference")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let codex = try callTool(
      "register_work", arguments: ["repositoryPath": "/work/Codex", "branch": "main", "summary": "Work"], databaseURL: databaseURL,
      environment: ["CODEX_THREAD_ID": "thread-123"])
    XCTAssertEqual(codex["sessionId"] as? String, "thread-123")
    XCTAssertEqual(codex["harness"] as? String, "codex")

    for environment in [
      ["GROK_SESSION_ID": "grok-session", "CLAUDE_SESSION_ID": "inherited-claude"],
      ["LOGBOOK_HARNESS": "grok", "GROK_SESSION_ID": "grok-session", "CODEX_THREAD_ID": "inherited-codex"],
    ] {
      let grok = try callTool(
        "register_work", arguments: ["repositoryPath": "/work/Grok", "branch": "main", "summary": "Grok work"], databaseURL: databaseURL,
        environment: environment)
      XCTAssertEqual(grok["sessionId"] as? String, "grok-session")
      XCTAssertEqual(grok["harness"] as? String, "grok")
    }
    let inheritedClaim = try callTool(
      "register_work",
      arguments: ["repositoryPath": "/work/GrokInherited", "branch": "main", "summary": "Grok compatibility", "harness": "claude-code"],
      databaseURL: databaseURL, environment: ["GROK_SESSION_ID": "grok-inherited"])
    XCTAssertEqual(inheritedClaim["harness"] as? String, "grok")
    let isolated = try callTool(
      "register_work", arguments: ["repositoryPath": "/work/GrokFallback", "branch": "main", "summary": "Grok work"],
      databaseURL: databaseURL, environment: ["LOGBOOK_HARNESS": "grok", "CLAUDE_SESSION_ID": "inherited"])
    XCTAssertEqual(isolated["harness"] as? String, "grok")
    XCTAssertTrue((isolated["sessionId"] as? String)?.hasPrefix("mcp-") == true)

    let responses = try runMCP(
      lines: [
        request(id: 1, method: "initialize", params: ["clientInfo": ["name": "custom-harness"]]),
        request(
          id: 2, method: "tools/call",
          params: ["name": "register_work", "arguments": ["repositoryPath": "/work/Custom", "branch": "main", "summary": "Custom work"]]),
      ], databaseURL: databaseURL)
    let toolResult = try result(for: 2, in: responses)
    let custom = try XCTUnwrap(toolResult["structuredContent"] as? [String: Any])
    XCTAssertEqual(custom["harness"] as? String, "custom-harness")
    XCTAssertTrue((custom["sessionId"] as? String)?.hasPrefix("mcp-") == true)
  }

  func testGrokClientNameAloneOverridesInheritedIdentitiesAndLegacyActivityAliasesReachOwner() throws {
    let directory = try makeTemporaryDirectory(prefix: "GrokMCPCompatibility")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let database = directory.appendingPathComponent("claims.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: directory.path)
    let inferred = try runMCP(
      lines: [
        request(id: 1, method: "initialize", params: ["clientInfo": ["name": "grok-build"]]),
        request(
          id: 2, method: "tools/call",
          params: [
            "name": "register_work", "arguments": ["repositoryPath": repository.path, "branch": "main", "summary": "Client-only identity"],
          ]),
      ], databaseURL: database, environment: ["CLAUDE_SESSION_ID": "inherited-claude", "CODEX_THREAD_ID": "inherited-codex"])
    let clientOwner = try XCTUnwrap(try result(for: 2, in: inferred)["structuredContent"] as? [String: Any])
    XCTAssertEqual(clientOwner["harness"] as? String, "grok")
    XCTAssertTrue((clientOwner["sessionId"] as? String)?.hasPrefix("mcp-") == true)
    for alias in ["claude", "claude-code", "claudecode", "grok-build"] {
      let owner = try callTool(
        "register_work", arguments: ["repositoryPath": repository.path, "branch": "main", "summary": "Compatibility", "harness": alias],
        databaseURL: database, environment: ["GROK_SESSION_ID": "owner-" + alias])
      XCTAssertEqual(owner["harness"] as? String, "grok")
      let id = try XCTUnwrap(owner["id"] as? String)
      let before = try store.item(id: id)
      let observed = try callTool(
        "observe_activity",
        arguments: ["sessionId": "owner-" + alias, "harness": alias, "workingDirectory": repository.path, "event": "Bash"],
        databaseURL: database, environment: ["GROK_SESSION_ID": "owner-" + alias])
      XCTAssertEqual(observed["count"] as? Int, 1, alias)
      XCTAssertEqual(try store.item(id: id).heartbeatAt, before.heartbeatAt)
      XCTAssertNotNil(try store.item(id: id).harnessActivityAt, alias)
      XCTAssertEqual((observed["entries"] as? [[String: Any]])?.first?["id"] as? String, id)
    }
  }

  func testNativeGrokDefaultStoreWiringCreditsGrokBuildClaimOnCleanDefaultBranch() throws {
    let directory = try makeTemporaryDirectory(prefix: "GrokNativeStore")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let database = directory.appendingPathComponent("claims.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: directory.path)
    let owner = try registerWork(
      in: store, sessionID: "summary-owner", harness: "grok-build", repositoryPath: repository.path, branch: "main")
    let head = repository.appendingPathComponent(".git/HEAD")
    let resources = [head, repository.appendingPathComponent(".git")]
    let nativeDate = try resources.map { resource in
      var information = stat()
      guard lstat(resource.path, &information) == 0 else { throw LogbookError.invalid("Missing native Git evidence") }
      return max(
        OwnedDirectory.modificationDate(information),
        Date(timeIntervalSince1970: Double(information.st_ctimespec.tv_sec) + Double(information.st_ctimespec.tv_nsec) / 1_000_000_000))
    }.max()!
    let active = Date(timeIntervalSince1970: ceil(nativeDate.timeIntervalSince1970 * 1000) / 1000 + 0.001)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let input = Data((try jsonLine(request(id: 1, method: "tools/call", params: ["name": "list_work", "arguments": [:]])) + "\n").utf8)
    let output = try MCPWireFixture.capture(
      standardInput: input, databaseURL: database,
      prepareHome: { home in
        let summary = home.appendingPathComponent(".grok/sessions/encoded-cwd/summary-owner/summary.json")
        try FileManager.default.createDirectory(at: summary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
          "info": ["id": "summary-owner", "cwd": repository.path], "last_active_at": formatter.string(from: active),
        ]).write(to: summary)
      })
    XCTAssertEqual(output.status, 0, String(decoding: output.standardError, as: UTF8.self))
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: output.standardOutput) as? [String: Any])
    let payload = try XCTUnwrap((response["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
    XCTAssertEqual(payload["scanComplete"] as? Bool, true, "\(payload)")
    let entry = try XCTUnwrap((payload["entries"] as? [[String: Any]])?.first { $0["id"] as? String == owner.id })
    XCTAssertEqual(entry["observedActivityAt"] as? String, ISO8601DateFormatter().string(from: active), "\(entry)")
    XCTAssertNil(try store.item(id: owner.id).observedActivityAt)
    XCTAssertEqual(try store.item(id: owner.id).heartbeatAt, owner.heartbeatAt)
  }

  func testActivityHookAdoptsGeneratedSessionIdentityAndReportsObservation() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPActivity")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let repository = directory.appendingPathComponent("Observed")
    try initializeRepository(at: repository)
    _ = try LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).addWorkspace(path: directory.path)
    let responses = try runMCP(
      lines: [
        request(id: 1, method: "initialize", params: ["clientInfo": ["name": "codex"]]),
        request(
          id: 2, method: "tools/call",
          params: [
            "name": "register_work", "arguments": ["repositoryPath": repository.path, "branch": "main", "summary": "Observed work"],
          ]),
        request(
          id: 3, method: "tools/call",
          params: [
            "name": "observe_activity",
            "arguments": ["sessionId": "real-hook-session", "harness": "codex", "workingDirectory": repository.path, "event": "Bash"],
          ]), request(id: 4, method: "tools/call", params: ["name": "list_work", "arguments": ["sessionId": "real-hook-session"]]),
      ], databaseURL: databaseURL)

    let observation = try XCTUnwrap((try result(for: 3, in: responses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(observation["count"] as? Int, 1, "Unexpected observation: \(observation)")
    XCTAssertNil(observation["scanComplete"])
    XCTAssertNil(observation["scanDiagnostics"])
    let observationResult = try result(for: 3, in: responses)
    let observationText = try XCTUnwrap((observationResult["content"] as? [[String: Any]])?.first?["text"] as? String)
    let jsonStart = try XCTUnwrap(observationText.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(observationText[jsonStart...].utf8)) as? [String: Any])
    XCTAssertNil(textPayload["scanComplete"])
    XCTAssertNil(textPayload["scanDiagnostics"])
    let listed = try XCTUnwrap((try result(for: 4, in: responses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(listed["count"] as? Int, 1)
    let entry = try XCTUnwrap((listed["entries"] as? [[String: Any]])?.first)
    XCTAssertEqual(entry["sessionId"] as? String, "real-hook-session")
    XCTAssertNotNil(entry["harnessActivityAt"])
  }

  func testAmbiguousBranchlessHookDoesNotMarkEitherClaimActive() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPAmbiguousActivity")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let repository = directory.appendingPathComponent("app")
    try initializeRepository(at: repository)
    _ = try LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).addWorkspace(path: directory.path)
    let responses = try runMCP(
      lines: [
        request(id: 1, method: "initialize", params: ["clientInfo": ["name": "codex"]]),
        request(
          id: 2, method: "tools/call",
          params: [
            "name": "register_work",
            "arguments": [
              "sessionId": "other-owner", "harness": "codex", "repositoryPath": repository.path, "branch": "main", "summary": "Other owner",
            ],
          ]),
        request(
          id: 3, method: "tools/call",
          params: [
            "name": "register_work", "arguments": ["repositoryPath": repository.path, "branch": "main", "summary": "Generated owner"],
          ]),
        request(
          id: 4, method: "tools/call",
          params: [
            "name": "observe_activity",
            "arguments": ["sessionId": "real-unknown", "harness": "codex", "workingDirectory": repository.path],
          ]),
      ], databaseURL: databaseURL)
    let other = try XCTUnwrap((try result(for: 2, in: responses))["structuredContent"] as? [String: Any])
    let generated = try XCTUnwrap((try result(for: 3, in: responses))["structuredContent"] as? [String: Any])
    XCTAssertNotEqual(generated["id"] as? String, other["id"] as? String)
    XCTAssertNotEqual(generated["sessionId"] as? String, other["sessionId"] as? String)
    let observation = try XCTUnwrap((try result(for: 4, in: responses))["structuredContent"] as? [String: Any])
    XCTAssertEqual(observation["count"] as? Int, 0, "Unexpected observation: \(observation)")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    for (registered, expectedSession) in [(generated, generated["sessionId"] as? String), (other, "other-owner")] {
      let id = try XCTUnwrap(registered["id"] as? String)
      let committed = try store.item(id: id)
      XCTAssertEqual(committed.sessionID, expectedSession)
      XCTAssertNil(committed.harnessActivityAt)
      XCTAssertEqual(ISO8601DateFormatter().string(from: committed.heartbeatAt), registered["heartbeatAt"] as? String)
    }
    let ownerObservation = try callTool(
      "observe_activity", arguments: ["sessionId": "other-owner", "harness": "codex", "workingDirectory": repository.path],
      databaseURL: databaseURL)
    XCTAssertEqual(ownerObservation["count"] as? Int, 1)
    XCTAssertNil(try store.item(id: XCTUnwrap(generated["id"] as? String)).harnessActivityAt)
    XCTAssertNotNil(try store.item(id: XCTUnwrap(other["id"] as? String)).harnessActivityAt)
  }

  func testToolErrorsAreStructuredAndStdoutRemainsJSONOnly() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPErrors")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let responses = try runMCP(
      rawLines: [
        "not-json", jsonLine(request(id: "missing", method: "tools/call", params: ["name": "register_work", "arguments": [:]])),
        jsonLine(request(id: "unknown", method: "tools/call", params: ["name": "does_not_exist", "arguments": [:]])),
      ], databaseURL: databaseURL)
    XCTAssertEqual(responses.count, 3)
    XCTAssertEqual((responses[0]["error"] as? [String: Any])?["code"] as? Int, -32700)
    XCTAssertTrue(responses[0]["id"] is NSNull)
    for id in ["missing", "unknown"] {
      let result = try result(for: id, in: responses)
      XCTAssertEqual(result["isError"] as? Bool, true)
      XCTAssertNotNil(result["structuredContent"])
      XCTAssertNotNil(result["content"])
    }
  }

  func testToolArgumentsRejectUnknownFieldsInvalidEnumsAndWrongTypes() throws {
    let directory = try makeTemporaryDirectory(prefix: "MCPValidation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let responses = try runMCP(
      lines: [
        request(
          id: "unknown", method: "tools/call",
          params: [
            "name": "register_work", "arguments": ["repositoryPath": "/work/App", "branch": "main", "summary": "Work", "unexpected": true],
          ]), request(id: "enum", method: "tools/call", params: ["name": "list_work", "arguments": ["status": "paused"]]),
        request(id: "type", method: "tools/call", params: ["name": "complete_work", "arguments": ["workId": "id", "abandoned": "yes"]]),
      ], databaseURL: databaseURL)

    XCTAssertEqual(responses.count, 3)
    let unknown = try result(for: "unknown", in: responses)
    XCTAssertEqual(unknown["isError"] as? Bool, true)
    XCTAssertTrue(toolErrorMessage(in: unknown).contains("Unknown argument"))
    let invalidEnum = try result(for: "enum", in: responses)
    XCTAssertEqual(invalidEnum["isError"] as? Bool, true)
    XCTAssertTrue(toolErrorMessage(in: invalidEnum).contains("Invalid status"))
    let wrongType = try result(for: "type", in: responses)
    XCTAssertEqual(wrongType["isError"] as? Bool, true)
    XCTAssertTrue(toolErrorMessage(in: wrongType).contains("abandoned must be a boolean"))
  }

  func testNativeWirePreservesUnicodeWhitespaceOnlyBranchesAndRefusesASCIIPadding() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let database = fixture.directory.appendingPathComponent("claims.sqlite3")
    let branches = ["\u{0085}", "\u{2028}"]
    for branch in branches {
      try UnicodeGitFixture.git(["check-ref-format", "--branch", branch], at: fixture.repository)
      try UnicodeGitFixture.git(["branch", branch], at: fixture.repository)
    }
    let requests = (branches + [" \t\r\n"]).enumerated().map { index, branch in
      request(
        id: index, method: "tools/call",
        params: [
          "name": "register_work",
          "arguments": [
            "sessionId": "owner", "harness": "codex", "repositoryPath": fixture.repository.path, "branch": branch,
            "summary": "Literal native branch",
          ],
        ])
    }
    let responses = try runMCP(lines: requests, databaseURL: database)
    for (index, branch) in branches.enumerated() {
      let acknowledgement = try result(for: index, in: responses)
      XCTAssertNotEqual(acknowledgement["isError"] as? Bool, true)
      let structured = try XCTUnwrap(acknowledgement["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((acknowledgement["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      for payload in [structured, textPayload] { XCTAssertEqual(Data(try XCTUnwrap(payload["branch"] as? String).utf8), Data(branch.utf8)) }
      let committed = try LogbookStore(runtime: fixtureRuntime, databaseURL: database).item(id: XCTUnwrap(structured["id"] as? String))
      XCTAssertEqual(Data(committed.branch.utf8), Data(branch.utf8))
    }
    let rejected = try result(for: branches.count, in: responses)
    XCTAssertEqual(rejected["isError"] as? Bool, true)
    XCTAssertEqual(toolErrorMessage(in: rejected), "branch is required")
    XCTAssertEqual(
      Set(try LogbookStore(runtime: fixtureRuntime, databaseURL: database).list().map { Data($0.branch.utf8) }),
      Set(branches.map { Data($0.utf8) }))
  }

  private func callTool(_ name: String, arguments: [String: Any], databaseURL: URL, environment: [String: String] = [:]) throws -> [String:
    Any]
  {
    let responses = try runMCP(
      lines: [request(id: 1, method: "tools/call", params: ["name": name, "arguments": arguments])], databaseURL: databaseURL,
      environment: environment)
    let result = try result(for: 1, in: responses)
    XCTAssertNotEqual(result["isError"] as? Bool, true, "Unexpected MCP tool error: \(result)")
    return try XCTUnwrap(result["structuredContent"] as? [String: Any])
  }

  private func request(id: Any, method: String, params: [String: Any]? = nil) -> [String: Any] {
    var value: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
    if let params { value["params"] = params }
    return value
  }

  private func jsonLine(_ value: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
  }

  private func runMCP(lines: [[String: Any]], databaseURL: URL, environment: [String: String] = [:]) throws -> [[String: Any]] {
    try runMCP(rawLines: lines.map(jsonLine), databaseURL: databaseURL, environment: environment)
  }

  private func runMCP(rawLines: [String], databaseURL: URL, environment: [String: String] = [:]) throws -> [[String: Any]] {
    try runMCPWithDiagnostics(rawLines: rawLines, databaseURL: databaseURL, environment: environment).responses
  }

  private func runMCPWithDiagnostics(rawLines: [String], databaseURL: URL, environment: [String: String] = [:]) throws -> (
    responses: [[String: Any]], standardError: String
  ) {
    let executable = Bundle(for: MCPServerTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("logbook-mcp")
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path), "Missing MCP executable at \(executable.path)")
    let captured = try MCPWireFixture.capture(
      standardInput: Data((rawLines.joined(separator: "\n") + "\n").utf8), databaseURL: databaseURL, environment: environment)
    let stderr = String(decoding: captured.standardError, as: UTF8.self)
    XCTAssertEqual(captured.status, 0, "MCP failed: \(stderr)")
    let responses = try captured.standardOutput.split(separator: 10).map { line in
      let object = try JSONSerialization.jsonObject(with: Data(line))
      return try XCTUnwrap(object as? [String: Any], "Non-object JSON-RPC output: \(line)")
    }
    return (responses, stderr)
  }

  private func response(for id: AnyHashable, in responses: [[String: Any]]) throws -> [String: Any] {
    try XCTUnwrap(responses.first { ($0["id"] as? AnyHashable) == id })
  }

  private func result(for id: AnyHashable, in responses: [[String: Any]]) throws -> [String: Any] {
    try XCTUnwrap((try response(for: id, in: responses))["result"] as? [String: Any])
  }

  private func toolErrorMessage(in result: [String: Any]) -> String {
    ((result["structuredContent"] as? [String: Any])?["error"] as? String) ?? ""
  }
}
