import Foundation
import SwiftUI
import XCTest

@testable import LogbookCore
@testable import SessionLogbook
@testable import SessionLogbookMCP

// A lock owns the scripted exchange and returns immutable snapshots to the test.
private final class GrokFixtureRunner: CommandRunning, @unchecked Sendable {
  private let lock = NSLock()
  private var responses: [CommandResult]
  private var recorded: [[String]] = []
  init(_ values: [Any]) {
    responses = values.map {
      CommandResult(status: 0, standardOutput: try! JSONSerialization.data(withJSONObject: $0), standardError: Data())
    }
  }
  func run(executable _: URL, arguments: [String], timeout _: TimeInterval) throws -> CommandResult {
    try lock.withLock {
      recorded.append(arguments)
      guard !responses.isEmpty else { throw LogbookError.invalid("Unexpected Grok fixture command") }
      return responses.removeFirst()
    }
  }
  var calls: [[String]] { lock.withLock { recorded } }
  var remaining: Int { lock.withLock { responses.count } }
}

// The lock owns callback records; readers receive a copied snapshot.
private final class GrokPathRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [URL] = []
  func append(_ path: URL) { lock.withLock { paths.append(path) } }
  var values: [URL] { lock.withLock { paths } }
}

// The lock owns event storage; snapshots are copies and payload bytes stay immutable.
private final class GrokArtifactRecorder: @unchecked Sendable {
  enum Event: Equatable { case opened(URL), read(URL, Int), closed(URL) }
  private let lock = NSLock()
  private var events: [Event] = []
  func append(_ event: Event) { lock.withLock { events.append(event) } }
  var values: [Event] { lock.withLock { events } }
}

private struct GrokRecordingReader: IntegrationArtifactReading {
  let path: URL
  let payload: Data
  let recorder: GrokArtifactRecorder
  func read(upToCount count: Int) throws -> Data? {
    recorder.append(.read(path, count))
    return Data(payload.prefix(count))
  }
  func close() throws { recorder.append(.closed(path)) }
}

final class GrokIntegrationTests: XCTestCase {
  func testArtifactRecorderCopiesSnapshotsAndReaderRecordsArgumentsAndClose() throws {
    let recorder = GrokArtifactRecorder()
    let path = URL(fileURLWithPath: "/fixture/artifact")
    let payload = Data("payload".utf8)
    let reader = GrokRecordingReader(path: path, payload: payload, recorder: recorder)
    XCTAssertTrue(recorder.values.isEmpty)
    recorder.append(.opened(path))
    let snapshot = recorder.values
    XCTAssertEqual(try reader.read(upToCount: 2), Data("pa".utf8))
    XCTAssertEqual(try reader.read(upToCount: 0), Data())
    XCTAssertEqual(try reader.read(upToCount: Int.max), payload)
    try reader.close()
    try reader.close()
    XCTAssertEqual(snapshot, [.opened(path)])
    XCTAssertEqual(recorder.values, [.opened(path), .read(path, 2), .read(path, 0), .read(path, Int.max), .closed(path), .closed(path)])
  }

  func testGrokStatusRequestsBoundedArtifactReadsAndClosesEveryOpenedHandle() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let home = fixture.directory.appendingPathComponent("grok-home")
    let cache = home.appendingPathComponent("installed-plugins/logbook-owned")
    let environment = ["GROK_HOME": home.path, "PATH": fixture.directory.path]
    _ = try fixture.service(GrokFixtureRunner([]), environment: environment).stage(.grok)
    try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.root, to: cache)
    let paths = [fixture.root, cache].flatMap { root in
      [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md"].map {
        root.appendingPathComponent($0)
      }
    }
    let payloads = try Dictionary(uniqueKeysWithValues: paths.map { ($0, try Data(contentsOf: $0)) })
    let recorder = GrokArtifactRecorder()
    let plugin = fixture.plugin.merging(["path": cache.path]) { _, new in new }
    let runner = GrokFixtureRunner([[plugin]])
    var service = fixture.service(runner, environment: environment)
    service.openIntegrationArtifact = { path in
      let payload = try XCTUnwrap(payloads[path], "Unexpected artifact path: \(path)")
      recorder.append(.opened(path))
      return GrokRecordingReader(path: path, payload: payload, recorder: recorder)
    }
    XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
    XCTAssertEqual(
      recorder.values,
      paths.flatMap { path -> [GrokArtifactRecorder.Event] in
        [.opened(path), .read(path, HarnessIntegrationService.maximumIntegrationArtifactBytes + 1), .closed(path)]
      }, "Every stage/cache handle must request the declared bound plus sentinel and close")
    XCTAssertEqual(runner.calls, [["plugin", "list", "--json"]])
    XCTAssertEqual(runner.remaining, 0)
  }

  func testGrokStatusRejectsPresentRelativeHomeBesideIdenticalAbsoluteCacheControl() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let home = fixture.directory.appendingPathComponent("grok-home")
    let currentDirectory = FileManager.default.currentDirectoryPath
    defer { XCTAssertEqual(FileManager.default.currentDirectoryPath, currentDirectory) }
    let relative =
      String(repeating: "../", count: currentDirectory.utf8.split(separator: 0x2F).count)
      + String(decoding: home.path.utf8.dropFirst(), as: UTF8.self)
    let normalizedHome = URL(fileURLWithPath: relative).standardizedFileURL.path
    XCTAssertEqual(normalizedHome, home.path, "Relative spelling must normalize to the owned absolute home")
    guard normalizedHome == home.path else { return }
    let cache = home.appendingPathComponent("installed-plugins/logbook-owned")
    let environment = ["PATH": fixture.directory.path]
    _ = try fixture.service(GrokFixtureRunner([]), environment: environment).stage(.grok)
    try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.root, to: cache)
    let plugin = fixture.plugin.merging(["path": cache.path]) { _, new in new }
    for (configuredHome, expected) in [
      (home.path, HarnessIntegrationStatus.installed(version: "0.1.0")), (relative, .repairNeeded(version: "0.1.0")),
    ] {
      let runner = GrokFixtureRunner([[plugin]])
      XCTAssertEqual(
        try fixture.service(runner, environment: environment.merging(["GROK_HOME": configuredHome]) { _, new in new }).status(for: .grok),
        expected, configuredHome)
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"]])
      XCTAssertEqual(runner.remaining, 0)
    }
  }

  func testNativeGrokHookEntrypointStaysSilentAndCreditsOwnerAndBoundsInput() throws {
    let directory = try makeTemporaryDirectory(prefix: "NativeGrokHook")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let database = directory.appendingPathComponent("claims.sqlite3")
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: database)
    _ = try store.addWorkspace(path: directory.path)
    let owner = try registerWork(in: store, sessionID: "native-grok", harness: "grok", repositoryPath: repository.path, branch: "main")
    let input = try JSONSerialization.data(withJSONObject: ["sessionId": "native-grok", "cwd": repository.path])
    let output = try MCPWireFixture.capture(standardInput: input, databaseURL: database, arguments: ["--observe-grok"])
    XCTAssertEqual(output.status, 0)
    XCTAssertTrue(output.standardOutput.isEmpty)
    XCTAssertTrue(output.standardError.isEmpty)
    XCTAssertNotNil(try store.item(id: owner.id).harnessActivityAt)
    XCTAssertEqual(try store.item(id: owner.id).heartbeatAt, owner.heartbeatAt)
    let beforeOversized = try store.item(id: owner.id)
    let oversized = try MCPWireFixture.captureInteractive(
      databaseURL: database,
      standardInput: try paddedJSON(["sessionId": "native-grok", "cwd": repository.path], count: GrokActivityHook.maximumInputBytes + 1),
      arguments: ["--observe-grok"])
    XCTAssertEqual(oversized.status, 0)
    XCTAssertTrue(oversized.standardOutput.isEmpty)
    XCTAssertTrue(String(decoding: oversized.standardError, as: UTF8.self).contains("exceeded the read limit"))
    XCTAssertEqual(try store.item(id: owner.id), beforeOversized)
  }

  func testGrokDiscoveryReadsOnlySummariesAndUsesActivityDateRatherThanRenameTime() throws {
    let fixture = try discoveryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let root = fixture.directory.appendingPathComponent("grok")
    let recent = fixture.date.addingTimeInterval(-10)
    let stale = recent.addingTimeInterval(-7_200)
    try writeSummary(
      root.appendingPathComponent("bucket/session/summary.json"), session: "resumed", cwd: fixture.workspace.path, active: recent)
    try writeSummary(root.appendingPathComponent("bucket/old/summary.json"), session: "old", cwd: fixture.workspace.path, active: stale)
    try writeSummary(
      root.appendingPathComponent("bucket/session/subagents/child/summary.json"), session: "child", cwd: fixture.workspace.path,
      active: recent)
    try writeSummary(
      root.appendingPathComponent("bucket/session/chat_history.jsonl"), session: "conversation", cwd: fixture.workspace.path, active: recent
    )
    for file in ["bucket/session/summary.json", "bucket/old/summary.json"] {
      try FileManager.default.setAttributes([.modificationDate: fixture.date], ofItemAtPath: root.appendingPathComponent(file).path)
    }
    let discovery = fixture.discovery
    let scan = discovery.scan(in: [fixture.workspace], since: recent.addingTimeInterval(-60))
    XCTAssertEqual(scan.items.map(\.sessionID), ["resumed"])
    XCTAssertEqual(scan.items.map(\.sessionTitle), ["Grok export"])
    XCTAssertEqual(scan.items.map(\.harness), ["grok"])
    XCTAssertEqual(scan.items.map(\.activityAt), [recent])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
    let repeated = discovery.scan(in: [fixture.workspace], since: recent.addingTimeInterval(-60))
    XCTAssertEqual(repeated.items.map(\.id), scan.items.map(\.id))
  }

  func testGrokInvalidOptionalTitlesRetainValidActivity() throws {
    let fixture = try discoveryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let root = fixture.directory.appendingPathComponent("grok")
    let titles: [Any] = ["two\nlines", "embedded\u{0001}control", String(repeating: "é", count: 257), 42, "Valid"]
    for (index, title) in titles.enumerated() {
      let path = root.appendingPathComponent("bucket/title-\(index)/summary.json")
      try writeSummary(path, session: "title-\(index)", cwd: fixture.workspace.path, active: fixture.date)
      var summary = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
      summary["generated_title"] = title
      try JSONSerialization.data(withJSONObject: summary).write(to: path)
      try FileManager.default.setAttributes([.modificationDate: fixture.date], ofItemAtPath: path.path)
    }
    let scan = fixture.discovery.scan(in: [fixture.workspace], since: fixture.date.addingTimeInterval(-60))
    XCTAssertEqual(Set(scan.items.map(\.sessionID)), Set((0...4).map { "title-\($0)" }))
    for activity in scan.items { XCTAssertEqual(activity.sessionTitle, activity.sessionID == "title-4" ? "Valid" : nil) }
  }

  func testGrokDiscoveryRefusesEscapesRedirectedRootsAndMalformedOrOversizedSummaries() throws {
    let fixture = try discoveryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let root = fixture.directory.appendingPathComponent("grok")
    let summary = root.appendingPathComponent("bucket/session/summary.json")
    try writeSummary(summary, session: "outside", cwd: fixture.directory.path, active: fixture.date)
    XCTAssertTrue(fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).items.isEmpty)
    for data in [
      Data("{}".utf8),
      try paddedJSON(
        ["info": ["id": "oversized", "cwd": fixture.workspace.path], "last_active_at": ISO8601DateFormatter().string(from: fixture.date)],
        count: 2 * 1_024 * 1_024 + 1),
    ] {
      try data.write(to: summary)
      let scan = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
      XCTAssertTrue(scan.items.isEmpty)
      XCTAssertFalse(scan.diagnostics.isEmpty)
      if data.count > 2 * 1_024 * 1_024 {
        XCTAssertTrue(scan.diagnostics.contains("Harness session metadata exceeded the read limit: summary.json"))
      }
    }
    try writeSummary(summary, session: "bad-date", cwd: fixture.workspace.path, active: fixture.date)
    let badDate = "{\"info\":{\"id\":\"owner\",\"cwd\":\"\(fixture.workspace.path)\"},\"last_active_at\":\"invalid\"}"
    try Data(badDate.utf8).write(to: summary)
    XCTAssertTrue(
      fixture.discovery.scan(in: [fixture.workspace], since: .distantPast).diagnostics.contains { $0.contains("Unusable Grok") })
    let moved = fixture.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: root, to: moved)
    try FileManager.default.createSymbolicLink(at: root, withDestinationURL: moved)
    let redirected = fixture.discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertTrue(redirected.items.isEmpty)
    XCTAssertTrue(redirected.diagnostics.contains { $0.contains("Refusing redirected harness session store") })
  }

  func testGrokDepthIdentityAndFractionalActivityPreserveValidSiblingWithoutDeeperTraversal() throws {
    let fixture = try discoveryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let root = fixture.directory.appendingPathComponent("grok")
    for (path, id) in [
      ("summary.json", "shallow"), ("bucket/summary.json", "bucket"), ("bucket/session/descendant/summary.json", "deep"),
      ("bucket/empty/summary.json", ""), ("bucket/valid/summary.json", "valid"),
    ] { try writeSummary(root.appendingPathComponent(path), session: id, cwd: fixture.workspace.path, active: fixture.date) }
    let fractional = fixture.date.addingTimeInterval(-0.125)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    try JSONSerialization.data(withJSONObject: [
      "info": ["id": "valid", "cwd": fixture.workspace.path], "last_active_at": formatter.string(from: fractional),
    ]).write(to: root.appendingPathComponent("bucket/valid/summary.json"))
    var discovery = fixture.discovery
    let opened = GrokPathRecorder()
    let files = GrokPathRecorder()
    discovery.directoryOpened = { opened.append($0) }
    discovery.sessionFileOpened = { files.append($0) }
    let scan = discovery.scan(in: [fixture.workspace], since: .distantPast)
    XCTAssertEqual(scan.items.map(\.sessionID), ["valid"])
    XCTAssertEqual(scan.items.map(\.activityAt), [fractional])
    XCTAssertFalse(opened.values.contains(root.appendingPathComponent("bucket/session/descendant")))
    XCTAssertEqual(
      Set(files.values.map { $0.path }),
      Set(["bucket/empty/summary.json", "bucket/valid/summary.json"].map { root.appendingPathComponent($0).path }))
    XCTAssertTrue(scan.diagnostics.contains("Unusable Grok session metadata in summary.json"))
  }

  private func paddedJSON(_ object: [String: Any], count: Int) throws -> Data {
    var object = object
    object["padding"] = ""
    let base = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    object["padding"] = String(repeating: "x", count: count - base.count)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    XCTAssertEqual(data.count, count)
    return data
  }

  func testGrokReaderStopsAtLimitBeforeRequestingAnotherChunk() throws {
    let valid = try paddedJSON(["sessionId": "owner", "cwd": "/owned"], count: GrokActivityHook.maximumInputBytes + 1)
    var reads = 0
    XCTAssertThrowsError(
      try GrokActivityHook.readInput { maximum in
        XCTAssertEqual(maximum, 4096)
        reads += 1
        return reads <= 17 ? valid.subdata(in: ((reads - 1) * maximum)..<min(reads * maximum, valid.count)) : nil
      }
    ) { XCTAssertEqual($0.localizedDescription, "Grok hook input exceeded the read limit") }
    XCTAssertEqual(reads, 17)
    var chunks = [Data("{}".utf8), Data()]
    XCTAssertEqual(try GrokActivityHook.readInput { _ in chunks.removeFirst() }, Data("{}".utf8))
    XCTAssertTrue(chunks.isEmpty)
  }

  func testGrokHookOwnValidationAndValidOversizedJSONLeaveOwnerUnchanged() throws {
    let directory = try makeTemporaryDirectory(prefix: "GrokValidation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("claims.sqlite3"))
    _ = try store.addWorkspace(path: directory.path)
    let owner = try registerWork(in: store, sessionID: "owner", harness: "grok-build", repositoryPath: repository.path, branch: "main")
    for (id, path) in [("", repository.path), ("owner", "relative"), ("owner", repository.path + "\0suffix")] {
      let input = try JSONSerialization.data(withJSONObject: ["sessionId": id, "cwd": path])
      XCTAssertThrowsError(try GrokActivityHook.observe(input: input, environment: [:], store: store)) {
        XCTAssertEqual($0.localizedDescription, "Grok hook requires a session ID and absolute working directory")
      }
      XCTAssertEqual(try store.item(id: owner.id), owner)
    }
    let oversized = try paddedJSON(["sessionId": "owner", "cwd": repository.path], count: GrokActivityHook.maximumInputBytes + 1)
    XCTAssertThrowsError(try GrokActivityHook.observe(input: oversized, environment: [:], store: store)) {
      XCTAssertEqual($0.localizedDescription, "Grok hook input exceeded the read limit")
    }
    XCTAssertEqual(try store.item(id: owner.id), owner)
    let valid = try JSONSerialization.data(withJSONObject: ["sessionId": "owner", "cwd": repository.path])
    XCTAssertEqual(try GrokActivityHook.observe(input: valid, environment: [:], store: store).map(\.id), [owner.id])
  }

  func testGrokStageHealthRequiresEveryArtifactAndRepairRestoresInstalledStatus() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    for relative in [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md"] {
      for missing in [false, true] {
        _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
        let artifact = fixture.root.appendingPathComponent(relative)
        if missing { try FileManager.default.removeItem(at: artifact) } else { try Data("stale".utf8).write(to: artifact) }
        XCTAssertEqual(
          try fixture.service(GrokFixtureRunner([[fixture.plugin]])).status(for: .grok), .repairNeeded(version: "0.1.0"), relative)
        let repair = GrokFixtureRunner([[fixture.plugin], [:], [:], [:], [fixture.plugin], [fixture.plugin]])
        let service = fixture.service(repair)
        try service.install(.grok)
        XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
      }
    }
    for (old, new) in [("SESSIONLOGBOOK_HARNESS", "STALE_HARNESS"), ("exec", "echo")] {
      _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
      let file = fixture.root.appendingPathComponent(".mcp.json")
      try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: old, with: new).write(
        to: file, atomically: true, encoding: .utf8)
      XCTAssertEqual(try fixture.service(GrokFixtureRunner([[fixture.plugin]])).status(for: .grok), .repairNeeded(version: "0.1.0"))
    }
  }

  func testGrokCopiedNativeCacheRequiresCurrentStageAndEveryInstalledArtifact() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let home = fixture.directory.appendingPathComponent("home")
    let cache = home.appendingPathComponent(".grok/installed-plugins/logbook-owned")
    let plugin = fixture.plugin.merging(["path": cache.path]) { _, new in new }
    let environment = ["HOME": home.path, "PATH": fixture.directory.path]
    _ = try fixture.service(GrokFixtureRunner([]), environment: environment).stage(.grok)
    try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.root, to: cache)
    let service = fixture.service(GrokFixtureRunner([[plugin]]), environment: environment)
    XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
    for base in [fixture.root, cache] {
      for relative in [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json"] {
        let file = base.appendingPathComponent(relative)
        let original = try Data(contentsOf: file)
        let json = try JSONSerialization.jsonObject(with: original)
        let reformatted = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        XCTAssertNotEqual(original, reformatted)
        var changed = try XCTUnwrap(json as? [String: Any])
        changed["unexpected"] = true
        try JSONSerialization.data(withJSONObject: changed).write(to: file)
        XCTAssertEqual(
          try fixture.service(GrokFixtureRunner([[plugin]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
        try reformatted.write(to: file)
      }
    }
    XCTAssertEqual(
      try fixture.service(GrokFixtureRunner([[plugin]]), environment: environment).status(for: .grok), .installed(version: "0.1.0"))
    for base in [fixture.root, cache] {
      let file = base.appendingPathComponent(".claude-plugin/plugin.json")
      let original = try Data(contentsOf: file)
      let oversized = original + Data(repeating: 32, count: HarnessIntegrationService.maximumIntegrationArtifactBytes + 1 - original.count)
      try oversized.write(to: file)
      XCTAssertEqual(
        try fixture.service(GrokFixtureRunner([[plugin]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
      try original.write(to: file)
    }
    for base in [fixture.root, cache] {
      for relative in [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md"] {
        let file = base.appendingPathComponent(relative)
        let bytes = try Data(contentsOf: file)
        for replacement in [Data("stale".utf8), bytes + Data([0])] {
          try replacement.write(to: file)
          XCTAssertEqual(
            try fixture.service(GrokFixtureRunner([[plugin]]), environment: environment).status(for: .grok),
            .repairNeeded(version: "0.1.0"), file.path)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(
          try fixture.service(GrokFixtureRunner([[plugin]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"),
          file.path)
        try bytes.write(to: file)
      }
    }
    let foreignCache = fixture.directory.appendingPathComponent("foreign-cache")
    try FileManager.default.copyItem(at: fixture.root, to: foreignCache)
    for badPath in [
      "relative", fixture.root.path + "\0suffix", cache.path + "\0suffix", fixture.directory.appendingPathComponent("foreign-cache").path,
    ] {
      let wrong = plugin.merging(["path": badPath]) { _, new in new }
      XCTAssertEqual(
        try fixture.service(GrokFixtureRunner([[wrong]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
    }
    for key in [".", "..", "../logbook-owned", "logbook-owned\0suffix"] {
      let wrong = plugin.merging(["repo_key": key]) { _, new in new }
      XCTAssertEqual(
        try fixture.service(GrokFixtureRunner([[wrong]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
    }
    for key in [".", "..", "../escaped"] {
      let escaped = cache.deletingLastPathComponent().appendingPathComponent(key).standardizedFileURL
      for relative in [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md"] {
        let destination = escaped.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: fixture.root.appendingPathComponent(relative)).write(to: destination)
      }
      let wrong = plugin.merging(["repo_key": key, "path": escaped.path]) { _, new in new }
      XCTAssertEqual(
        try fixture.service(GrokFixtureRunner([[wrong]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
    }
    XCTAssertEqual(try fixture.service(GrokFixtureRunner([[plugin]])).status(for: .grok), .repairNeeded(version: "0.1.0"))
    let override = fixture.directory.appendingPathComponent("custom-grok")
    let overriddenCache = override.appendingPathComponent("installed-plugins/logbook-owned")
    try FileManager.default.createDirectory(at: overriddenCache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.root, to: overriddenCache)
    let overridden = plugin.merging(["path": overriddenCache.path]) { _, new in new }
    XCTAssertEqual(
      try fixture.service(
        GrokFixtureRunner([[overridden]]), environment: environment.merging(["GROK_HOME": override.path]) { _, new in new }
      ).status(for: .grok), .installed(version: "0.1.0"))
    XCTAssertEqual(
      try fixture.service(GrokFixtureRunner([[overridden]]), environment: environment).status(for: .grok), .repairNeeded(version: "0.1.0"))
  }

  func testGrokRepairRefreshesItsCopiedNativeCacheBeforeConfirmation() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let home = fixture.directory.appendingPathComponent("home")
    let cache = home.appendingPathComponent(".grok/installed-plugins/logbook-owned")
    let pluginData = try JSONSerialization.data(withJSONObject: [fixture.plugin.merging(["path": cache.path]) { _, new in new }])
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] { return CommandResult(status: 0, standardOutput: pluginData, standardError: Data()) }
      if arguments == ["plugin", "uninstall", "session-logbook-grok"] || arguments == ["plugin", "enable", "session-logbook-grok"] {
        return CommandResult(status: 0, standardOutput: Data(), standardError: Data())
      }
      if arguments == ["plugin", "install", fixture.root.path, "--trust"] {
        do {
          if FileManager.default.fileExists(atPath: cache.path) { try FileManager.default.removeItem(at: cache) }
          try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
          try FileManager.default.copyItem(at: fixture.root, to: cache)
          return CommandResult(status: 0, standardOutput: Data(), standardError: Data())
        } catch { return CommandResult(status: 1, standardOutput: Data(), standardError: Data(error.localizedDescription.utf8)) }
      }
      return CommandResult(status: 1, standardOutput: Data(), standardError: Data("Unexpected fixture command".utf8))
    }
    let service = fixture.service(runner, environment: ["HOME": home.path, "PATH": fixture.directory.path])
    _ = try service.stage(.grok)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: cache.appendingPathComponent(".mcp.json"))
    XCTAssertEqual(try service.status(for: .grok), .repairNeeded(version: "0.1.0"))
    try service.install(.grok)
    XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "list", "--json"], ["plugin", "uninstall", "session-logbook-grok"],
        ["plugin", "install", fixture.root.path, "--trust"], ["plugin", "enable", "session-logbook-grok"], ["plugin", "list", "--json"],
        ["plugin", "list", "--json"],
      ])
  }

  func testGrokHomeBinPrecedesCompetingPATHAndHarnessDisplayMappings() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let homeBin = fixture.directory.appendingPathComponent("home/.grok/bin")
    try FileManager.default.createDirectory(at: homeBin, withIntermediateDirectories: true)
    let grok = homeBin.appendingPathComponent("grok")
    try Data("#!/bin/sh\n".utf8).write(to: grok)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: grok.path)
    let service = fixture.service(
      GrokFixtureRunner([]), environment: ["HOME": fixture.directory.appendingPathComponent("home").path, "PATH": fixture.directory.path])
    XCTAssertEqual(service.findExecutable(named: "grok"), grok)
    XCTAssertEqual(HarnessKind.grok.displayName, "Grok Build")
    XCTAssertEqual(HarnessKind.grok.symbol, "asterisk")
    for (name, display, symbol, color) in [
      ("grok", "Grok Build", "asterisk", Color.purple), ("grok-build", "Grok Build", "asterisk", .purple),
      ("codex", "Codex", "terminal.fill", .green),
    ] {
      XCTAssertEqual(name.displayHarnessName, display)
      XCTAssertEqual(name.harnessSymbol, symbol)
      XCTAssertEqual(name.harnessColor, color)
    }
  }

  private struct DiscoveryFixture {
    let directory: URL
    let workspace: WorkspaceRoot
    let date: Date
    var discovery: HarnessActivityDiscovery {
      var discovery = HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("no-codex"),
        claudeProjectsURL: directory.appendingPathComponent("no-claude"), grokSessionsURL: directory.appendingPathComponent("grok"))
      let workspace = workspace
      let date = date
      discovery.activityCheckout = { path, root, _ in
        XCTAssertEqual(path, workspace.path)
        XCTAssertEqual(root, workspace.path)
        return GitCheckout(
          path: workspace.path, branch: "main", headChangedAt: date.addingTimeInterval(-10_000), verifiedAt: date.addingTimeInterval(10))
      }
      return discovery
    }
  }

  private func discoveryFixture() throws -> DiscoveryFixture {
    let directory = try makeTemporaryDirectory(prefix: "GrokDiscovery")
    let workspace = directory.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    return DiscoveryFixture(
      directory: directory,
      workspace: WorkspaceRoot(id: "selected", path: canonicalPath(workspace), name: "workspace", addedAt: fixtureRuntime.now()),
      date: fixtureRuntime.now())
  }

  private func writeSummary(_ file: URL, session: String, cwd: String, active: Date) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: [
      "info": ["id": session, "cwd": cwd], "last_active_at": ISO8601DateFormatter().string(from: active), "generated_title": "Grok export",
    ]).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: active], ofItemAtPath: file.path)
  }
  func testScriptedRunnerReturnsResponsesInOrderRejectsExhaustionAndCopiesCalls() throws {
    let paths = GrokPathRecorder()
    let path = URL(fileURLWithPath: "/fixture")
    XCTAssertTrue(paths.values.isEmpty)
    paths.append(path)
    let recordedPaths = paths.values
    paths.append(path.appendingPathComponent("child"))
    XCTAssertEqual(recordedPaths, [path])
    XCTAssertEqual(paths.values, [path, path.appendingPathComponent("child")])
    let runner = GrokFixtureRunner([["first": 1], ["second": 2]])
    XCTAssertEqual(
      String(
        decoding: try runner.run(executable: URL(fileURLWithPath: "/fixture"), arguments: ["one"], timeout: 1).standardOutput, as: UTF8.self
      ), "{\"first\":1}")
    let snapshot = runner.calls
    XCTAssertEqual(runner.remaining, 1)
    _ = try runner.run(executable: URL(fileURLWithPath: "/fixture"), arguments: ["two"], timeout: 1)
    XCTAssertEqual(snapshot, [["one"]])
    XCTAssertEqual(runner.calls, [["one"], ["two"]])
    XCTAssertEqual(runner.remaining, 0)
    XCTAssertThrowsError(try runner.run(executable: URL(fileURLWithPath: "/fixture"), arguments: [], timeout: 1)) {
      XCTAssertTrue($0.localizedDescription.contains("Unexpected Grok fixture command"))
    }
  }

  func testGrokInstallStagesShippedPluginTrustsOnlyExplicitInstallAndConfirmsResult() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = GrokFixtureRunner([[], [:], [:], [fixture.plugin]])
    let service = fixture.service(runner)
    try service.install(.grok)
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "install", fixture.root.path, "--trust"], ["plugin", "enable", "session-logbook-grok"],
        ["plugin", "list", "--json"],
      ])
    XCTAssertEqual(runner.remaining, 0)
    let manifest = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: fixture.root.appendingPathComponent(".claude-plugin/plugin.json")))
        as? [String: Any])
    XCTAssertEqual(manifest["name"] as? String, "session-logbook-grok")
    let configuration =
      try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.root.appendingPathComponent(".mcp.json"))) as! [String: Any]
    let server = ((configuration["mcpServers"] as! [String: Any])["session-logbook"] as! [String: Any])
    XCTAssertEqual(server["command"] as? String, "/bin/sh")
    let encoded = Data(fixture.mcp.path.utf8).base64EncodedString()
    let launch = "exec \"$(/usr/bin/printf '%s' '\(encoded)' | /usr/bin/base64 -D)\""
    XCTAssertEqual(server["args"] as? [String], ["-c", launch])
    let launched = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: try XCTUnwrap(server["args"] as? [String]), timeout: 5, environment: [:],
      afterLaunch: nil)
    XCTAssertEqual(launched.status, 0)
    XCTAssertEqual(String(decoding: launched.standardOutput, as: UTF8.self), fixture.mcp.path + "\n0\n")
    XCTAssertEqual(server["env"] as? [String: String], ["SESSIONLOGBOOK_HARNESS": "grok"])
    let hook = try String(contentsOf: fixture.root.appendingPathComponent("hooks/hooks.json"), encoding: .utf8)
    let hookObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(hook.utf8)) as? [String: Any])
    let events = try XCTUnwrap(hookObject["hooks"] as? [String: [[String: Any]]])
    let handler = try XCTUnwrap((events["PostToolUse"]?.first?["hooks"] as? [[String: Any]])?.first)
    XCTAssertEqual(handler["timeout"] as? Int, 5)
    let command = try XCTUnwrap(handler["command"] as? String)
    XCTAssertEqual(command, "exec \"${SESSION_LOGBOOK_MCP_EXECUTABLE:?}\" --observe-grok")
    XCTAssertEqual(handler["env"] as? [String: String], ["SESSION_LOGBOOK_MCP_EXECUTABLE": fixture.mcp.path])
    let observed = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", command], timeout: 5,
      environment: try XCTUnwrap(handler["env"] as? [String: String]), afterLaunch: nil)
    XCTAssertEqual(observed.status, 0)
    XCTAssertEqual(String(decoding: observed.standardOutput, as: UTF8.self), fixture.mcp.path + "\n1\n--observe-grok\n")
    XCTAssertFalse(hook.contains("__SESSION_LOGBOOK"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("skills/session-logbook/SKILL.md").path))
  }

  func testGrokRepairReinstallsOnlyItsOwnedPluginAndRefusesUnrelatedSourceOrSharedRepository() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
    let sentinel = fixture.root.appendingPathComponent("sentinel")
    let bytes = Data("preserve existing stage\n".utf8)
    try bytes.write(to: sentinel)
    let unreadable = "Grok Build returned an unreadable or ambiguous plugin list."
    let conflict = "A different Session Logbook plugin is installed in Grok. Remove that plugin in Grok before installing this copy."
    for (entries, error) in [
      ([fixture.plugin.merging(["source": "/another/plugin"]) { _, new in new }], conflict),
      ([fixture.plugin, fixture.plugin.merging(["name": "another-plugin"]) { _, new in new }], conflict),
      ([fixture.plugin, fixture.plugin.merging(["name": "session-logbook"]) { _, new in new }], unreadable),
      ([fixture.plugin, fixture.plugin.merging(["repo_key": "different-repository"]) { _, new in new }], unreadable),
      ([["name": "session-logbook"]], unreadable), ([fixture.plugin.merging(["name": ""]) { _, new in new }], unreadable),
      ([fixture.plugin.merging(["repo_key": ""]) { _, new in new }], unreadable),
      ([fixture.plugin.merging(["status": "available"]) { _, new in new }], unreadable),
    ] {
      let runner = GrokFixtureRunner([entries])
      XCTAssertThrowsError(try fixture.service(runner).install(.grok)) { XCTAssertEqual($0.localizedDescription, error) }
      XCTAssertEqual(runner.calls, [["plugin", "list", "--json"]])
      XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    }
    let runner = GrokFixtureRunner([[fixture.plugin], [:], [:], [:], [fixture.plugin]])
    try fixture.service(runner).install(.grok)
    XCTAssertEqual(runner.calls[1], ["plugin", "uninstall", "session-logbook-grok"])
    XCTAssertEqual(runner.calls[2], ["plugin", "install", fixture.root.path, "--trust"])
    XCTAssertEqual(runner.remaining, 0)
  }

  func testLegacyGrokInventoryNameNeedsRepairEvenWhenPluginFilesAreCurrent() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
    let legacy = fixture.plugin.merging(["name": "session-logbook"]) { _, new in new }
    let runner = GrokFixtureRunner([[fixture.plugin], [legacy]])
    let service = fixture.service(runner)
    XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
    XCTAssertEqual(try service.status(for: .grok), .repairNeeded(version: "0.1.0"))
    XCTAssertEqual(runner.calls, Array(repeating: ["plugin", "list", "--json"], count: 2))
    XCTAssertEqual(runner.remaining, 0)
  }

  func testLegacyGrokPluginNeedsRepairAndMigratesByItsInstalledName() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let legacy = fixture.plugin.merging(["name": "session-logbook"]) { _, new in new }
    let missingServer = GrokFixtureRunner([[legacy]])
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.mcp.path)
    XCTAssertThrowsError(try fixture.service(missingServer).install(.grok)) { XCTAssertTrue($0 is HarnessIntegrationError) }
    XCTAssertEqual(missingServer.calls, [["plugin", "list", "--json"]])
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.mcp.path)
    let manifestURL = fixture.root.appendingPathComponent(".claude-plugin/plugin.json")
    _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
    var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    manifest["name"] = "session-logbook"
    try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "uninstall", "session-logbook"] || arguments == ["plugin", "install", fixture.root.path, "--trust"] {
        let linkedManifest = try? JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
        XCTAssertEqual(linkedManifest?["name"] as? String, arguments[1] == "uninstall" ? "session-logbook" : "session-logbook-grok")
      }
      let linkedManifest = try? JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
      let plugin = fixture.plugin.merging(["name": linkedManifest?["name"] as? String ?? ""]) { _, new in new }
      let plugins = arguments == ["plugin", "list", "--json"] ? [plugin] : []
      return CommandResult(status: 0, standardOutput: try! JSONSerialization.data(withJSONObject: plugins), standardError: Data())
    }
    let service = fixture.service(runner)
    XCTAssertEqual(try service.status(for: .grok), .repairNeeded(version: "0.1.0"))
    try service.install(.grok)
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "list", "--json"], ["plugin", "uninstall", "session-logbook"],
        ["plugin", "install", fixture.root.path, "--trust"], ["plugin", "enable", "session-logbook-grok"], ["plugin", "list", "--json"],
      ])
    let repairedManifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    XCTAssertEqual(repairedManifest["name"] as? String, "session-logbook-grok")
  }

  func testFailedGrokUninstallPreservesStageAndRemovesPreparedReplacement() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
    let sentinel = fixture.root.appendingPathComponent("sentinel")
    try Data("preserve existing stage".utf8).write(to: sentinel)
    let paths = [".claude-plugin/plugin.json", ".mcp.json", "hooks/hooks.json", "skills/session-logbook/SKILL.md", "sentinel"].map {
      fixture.root.appendingPathComponent($0)
    }
    let previous = try paths.map { try Data(contentsOf: $0) }
    let inventory = try JSONSerialization.data(withJSONObject: [fixture.plugin])
    let runner = StubCommandRunner { arguments in
      if arguments == ["plugin", "list", "--json"] { return CommandResult(status: 0, standardOutput: inventory, standardError: Data()) }
      return CommandResult(status: 1, standardOutput: Data(), standardError: Data("fixture uninstall failed".utf8))
    }
    XCTAssertThrowsError(try fixture.service(runner).install(.grok)) { XCTAssertEqual($0.localizedDescription, "fixture uninstall failed") }
    XCTAssertEqual(runner.calls, [["plugin", "list", "--json"], ["plugin", "uninstall", "session-logbook-grok"]])
    XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, previous)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.appendingPathComponent("stage").path), ["Grok"])
  }

  func testGrokRepairPreservesUnrelatedPluginInDifferentRepository() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try fixture.service(GrokFixtureRunner([])).stage(.grok)
    let unrelated = fixture.plugin.merging([
      "name": "unrelated-plugin", "repo_key": "unrelated-repository", "source": "/unrelated/source", "path": "/unrelated/installed",
    ]) { _, new in new }
    let inventory = [fixture.plugin, unrelated]
    let runner = GrokFixtureRunner([inventory, [:], [:], [:], inventory, inventory])
    let service = fixture.service(runner)
    try service.install(.grok)
    XCTAssertEqual(try service.status(for: .grok), .installed(version: "0.1.0"))
    XCTAssertEqual(
      runner.calls,
      [
        ["plugin", "list", "--json"], ["plugin", "uninstall", "session-logbook-grok"], ["plugin", "install", fixture.root.path, "--trust"],
        ["plugin", "enable", "session-logbook-grok"], ["plugin", "list", "--json"], ["plugin", "list", "--json"],
      ])
    XCTAssertEqual(runner.remaining, 0)
  }

  func testGrokStatusDoesNotMutateAndDetectsAbsentStaleBrokenAndInstalledPlugins() throws {
    let fixture = try integrationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let runner = GrokFixtureRunner([[], [fixture.plugin]])
    let service = fixture.service(runner)
    XCTAssertEqual(try service.status(for: .grok), .notInstalled)
    XCTAssertEqual(try service.status(for: .grok), .repairNeeded(version: "0.1.0"))
    _ = try service.stage(.grok)
    for (entry, expected) in [
      (fixture.plugin, HarnessIntegrationStatus.installed(version: "0.1.0")),
      (fixture.plugin.merging(["version": "0.0.1"]) { _, new in new }, .updateAvailable(installed: "0.0.1", bundled: "0.1.0")),
      (fixture.plugin.merging(["source": "/another/plugin"]) { _, new in new }, .repairNeeded(version: "0.1.0")),
      (fixture.plugin.merging(["path": "/another/plugin"]) { _, new in new }, .repairNeeded(version: "0.1.0")),
    ] {
      let check = GrokFixtureRunner([[entry]])
      XCTAssertEqual(try fixture.service(check).status(for: .grok), expected)
      XCTAssertEqual(check.calls, [["plugin", "list", "--json"]])
    }
    let failedConfirmation = GrokFixtureRunner([[], [:], [:], []])
    XCTAssertThrowsError(try fixture.service(failedConfirmation).install(.grok)) {
      XCTAssertTrue($0.localizedDescription.contains("did not confirm"))
    }
  }

  func testGrokHookCreditsOnlyMatchingOwnerWithoutRenewingLeaseOrPersistingPayload() throws {
    let directory = try makeTemporaryDirectory(prefix: "GrokHook")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repo = directory.appendingPathComponent("repo")
    try initializeRepository(at: repo)
    let clock = TestDateProvider(fixtureRuntime.now())
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: directory.appendingPathComponent("claims.sqlite3"))
    _ = try store.addWorkspace(path: directory.path)
    let owner = try registerWork(in: store, sessionID: "grok-owner", harness: "grok", repositoryPath: repo.path, branch: "main")
    let claude = try registerWork(in: store, sessionID: "claude-owner", harness: "claude-code", repositoryPath: repo.path, branch: "main")
    clock.set(clock().addingTimeInterval(120))
    let input = try JSONSerialization.data(withJSONObject: [
      "sessionId": "grok-owner", "cwd": repo.path, "toolInput": ["secret": "not retained"],
    ])
    XCTAssertEqual(try GrokActivityHook.observe(input: input, environment: [:], store: store).map(\.id), [owner.id])
    let updated = try store.item(id: owner.id)
    XCTAssertEqual(updated.heartbeatAt, owner.heartbeatAt)
    XCTAssertEqual(updated.harnessActivityAt, clock())
    XCTAssertEqual(updated.summary, owner.summary)
    XCTAssertNil(try store.item(id: claude.id).harnessActivityAt)
    XCTAssertTrue(try GrokActivityHook.observe(input: input, environment: ["GROK_SESSION_ID": "other"], store: store).isEmpty)
    for bad in [Data("{}".utf8), Data("{\"sessionId\":1}".utf8)] {
      XCTAssertThrowsError(try GrokActivityHook.observe(input: bad, environment: [:], store: store))
    }
    let empty = Data("{}".utf8)
    XCTAssertEqual(
      try GrokActivityHook.observe(
        input: empty, environment: ["GROK_SESSION_ID": "grok-owner", "GROK_WORKSPACE_ROOT": repo.path], store: store
      ).map(\.id), [owner.id])
  }

  private struct IntegrationFixture {
    let directory: URL
    let mcp: URL
    let root: URL
    var plugin: [String: String] {
      [
        "name": "session-logbook-grok", "status": "installed", "version": "0.1.0", "source": root.path,
        "path": directory.appendingPathComponent("installed-link").path, "repo_key": "logbook-owned",
      ]
    }
    func service(_ runner: any CommandRunning, environment: [String: String]? = nil) -> HarnessIntegrationService {
      HarnessIntegrationService(
        resourcesURL: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
          .appendingPathComponent("Integrations"), stagingURL: directory.appendingPathComponent("stage"), mcpExecutableURL: mcp,
        bundledVersion: "0.1.0", environment: environment ?? ["PATH": directory.path], runner: runner, fileManager: .default)
    }
  }

  private func integrationFixture() throws -> IntegrationFixture {
    let directory = try makeTemporaryDirectory(prefix: "GrokIntegration")
    let mcp = directory.appendingPathComponent("mcp with ' quote $HOME ${UNSET}")
    for file in [mcp, directory.appendingPathComponent("grok")] {
      try Data("#!/bin/sh\nprintf '%s\\n' \"$0\" \"$#\"\nfor argument do printf '%s\\n' \"$argument\"; done\n".utf8).write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent("installed-link"),
      withDestinationURL: directory.appendingPathComponent("stage/Grok/plugins/session-logbook"))
    return IntegrationFixture(directory: directory, mcp: mcp, root: directory.appendingPathComponent("stage/Grok/plugins/session-logbook"))
  }
}
