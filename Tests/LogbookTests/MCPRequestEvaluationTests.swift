import Darwin
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore
@testable import LogbookMCP

private struct RequestEvaluationDiscovery: WorkDiscovering {
  let items: [DiscoveredWork]
  let clock: TestDateProvider
  let completedAt: Date
  var diagnostics: [String] = []
  var duringScan: (@Sendable () throws -> Void)?

  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    do { try duringScan?() } catch { return DiscoveryScan(items: [], diagnostics: [error.localizedDescription]) }
    clock.set(completedAt)
    return DiscoveryScan(items: items, diagnostics: diagnostics)
  }
}

private struct RequestEvaluationHarnessDiscovery: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

// The lock owns the harness inputs captured by the request and app scan workers.
private final class CapturingRequestHarnessDiscovery: HarnessActivityDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var inputs: [([WorkspaceRoot], Date)] = []
  let items: [DetectedHarnessActivity]
  let diagnostics: [String]
  init(items: [DetectedHarnessActivity], diagnostics: [String]) {
    self.items = items
    self.diagnostics = diagnostics
  }
  var captured: [([WorkspaceRoot], Date)] { lock.withLock { inputs } }
  func scan(in workspaces: [WorkspaceRoot], since: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    lock.withLock { inputs.append((workspaces, since)) }
    return DiscoveryScan(items: items, diagnostics: diagnostics)
  }
}

// The lock owns every read and write of responses delivered through the Sendable sink.
private final class RequestEvaluationResponses: @unchecked Sendable {
  private let lock = NSLock()
  private var responses: [Data] = []
  func append(_ data: Data) { lock.withLock { responses.append(data) } }
  func snapshot() -> [Data] { lock.withLock { responses } }
}

// The lock records the largest live request buffer observed by the chunked reader.
private final class RequestBufferObservation: @unchecked Sendable {
  private let lock = NSLock()
  private var largest = 0
  func record(_ count: Int) { lock.withLock { largest = max(largest, count) } }
  var maximum: Int { lock.withLock { largest } }
}

func runNativeMCP(lines: [[String: Any]], store: LogbookStore, harness: HarnessActivityDiscovery, now: @escaping @Sendable () -> Date)
  throws -> [[String: Any]]
{
  let responses = RequestEvaluationResponses()
  var server = MCPServer(
    store: store, environment: [:], now: now, discovery: FolderDiscovery(GitDiscovery(runtime: fixtureRuntime)),
    harnessActivityDiscovery: harness, writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
  for request in lines { server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)) }
  return try responses.snapshot().map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
}

@MainActor final class MCPRequestEvaluationTests: XCTestCase {
  func testScanFreeRegistrationDefersClaudeTitleChoiceUntilReconciledRead() throws {
    for discovered: String? in ["Discovered chat", nil] {
      let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      _ = try store.addWorkspace(path: directory.path)
      let date = fixtureRuntime.now()
      let harness = CapturingRequestHarnessDiscovery(
        items: [
          DetectedHarnessActivity(
            sessionID: "owner", harness: "claude-code", workingDirectory: directory.path, activityAt: date,
            verifiedCheckout: GitCheckout(
              path: directory.path, branch: "topic", headChangedAt: date.addingTimeInterval(-60), verifiedAt: date),
            sessionTitle: discovered)
        ], diagnostics: [])
      let responses = RequestEvaluationResponses()
      var server = MCPServer(
        store: store, environment: [:], now: fixtureRuntime.now, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: harness,
        writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
      func call(_ name: String, _ arguments: [String: Any]) throws -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().last)) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertNotEqual(result["isError"] as? Bool, true)
        return try XCTUnwrap(result["structuredContent"] as? [String: Any])
      }
      let registered = try call(
        "register_work",
        ["sessionId": "owner", "harness": "claude-code", "repositoryPath": directory.path, "branch": "topic", "summary": "Feature"])
      let id = try XCTUnwrap(registered["id"] as? String)
      XCTAssertNil(registered["sessionTitle"])
      XCTAssertTrue(harness.captured.isEmpty, "Registration must remain scan-free")
      let listed = try call("list_work", ["sessionId": "owner"])
      let entries = try XCTUnwrap(listed["entries"] as? [[String: Any]])
      let matched = try XCTUnwrap(entries.first { $0["id"] as? String == id })
      XCTAssertEqual(matched["sessionTitle"] as? String, discovered)
      XCTAssertEqual(harness.captured.count, 1)
      XCTAssertNil(try store.item(id: id).sessionTitle, "Discovery remains read-only")
      if discovered == nil {
        let updated = try call("update_work", ["workId": id, "sessionTitle": "Fallback"])
        XCTAssertEqual(updated["sessionTitle"] as? String, "Fallback")
        XCTAssertEqual(try store.item(id: id).sessionTitle, "Fallback")
      }
    }
  }

  func testInitializeReportsInjectedVersion() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let responses = RequestEvaluationResponses()
    var server = MCPServer(
      store: store, environment: [:], now: fixtureRuntime.now, discovery: FixtureEmptyDiscovery(),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(), writeResponse: { responses.append($0) }, serverVersion: "7.8.9-fixture")
    server.process(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().first)) as? [String: Any])
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    XCTAssertEqual((result["serverInfo"] as? [String: Any])?["version"] as? String, "7.8.9-fixture")
  }

  func testHeartbeatAcknowledgementRenewsBothClocksAndCommitsWithoutDiscovery() throws {
    let registeredAt = Date(timeIntervalSince1970: 1_600_000_000)
    let renewedAt = registeredAt.addingTimeInterval(120)
    let clock = TestDateProvider(registeredAt)
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let original = try registerWork(in: store, repositoryPath: directory.path)
    XCTAssertEqual(original.heartbeatAt, registeredAt)
    XCTAssertEqual(original.updatedAt, registeredAt)
    clock.set(renewedAt)
    let responses = RequestEvaluationResponses()
    let harness = CapturingRequestHarnessDiscovery(items: [], diagnostics: [])
    var server = MCPServer(
      store: store, environment: [:], now: clock.callAsFunction,
      discovery: RequestEvaluationDiscovery(
        items: [], clock: clock, completedAt: renewedAt, duringScan: { XCTFail("Heartbeat acknowledgement must not invoke discovery") }),
      harnessActivityDiscovery: harness, writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
    let request: [String: Any] = [
      "jsonrpc": "2.0", "id": 47, "method": "tools/call", "params": ["name": "heartbeat", "arguments": ["workId": original.id]],
    ]
    server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
    XCTAssertTrue(harness.captured.isEmpty)
    XCTAssertEqual(responses.snapshot().count, 1)
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().first)) as? [String: Any])
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    XCTAssertNil(result["isError"])
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    let start = try XCTUnwrap(text.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
    for payload in [structured, textPayload] {
      XCTAssertEqual(payload["id"] as? String, original.id)
      XCTAssertEqual(payload["createdAt"] as? String, ISO8601DateFormatter().string(from: registeredAt))
      XCTAssertEqual(payload["heartbeatAt"] as? String, ISO8601DateFormatter().string(from: renewedAt))
      XCTAssertEqual(payload["updatedAt"] as? String, ISO8601DateFormatter().string(from: renewedAt))
    }
    let committed = try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).item(id: original.id)
    XCTAssertEqual(committed.createdAt, registeredAt)
    XCTAssertEqual(committed.heartbeatAt, renewedAt, "Acknowledged renewal must be independently committed")
    XCTAssertEqual(committed.updatedAt, renewedAt, "Acknowledged edit clock must be independently committed")
  }

  func testProductionDefaultChildExchangesTwoShortRequestsWhileStdinRemainsOpen() throws {
    let fixture = try NativeOwnershipFixture(prefix: "MCPInteractiveDatabase")
    defer { fixture.clean() }
    let output = try MCPWireFixture.captureInteractive(databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    XCTAssertEqual(output.status, 0)
    XCTAssertTrue(output.standardError.isEmpty)
    let values = try output.standardOutput.split(separator: 10).map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
    }
    XCTAssertEqual(values.compactMap { $0["id"] as? Int }, [1, 2])
    XCTAssertTrue(values.allSatisfy { $0["result"] != nil && $0["error"] == nil })
  }

  func testNativeInputPipeExchangesTwoShortRequestsBeforeEOF() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = Pipe()
    let descriptor = input.fileHandleForReading.fileDescriptor
    let responses = RequestEvaluationResponses()
    let responded = DispatchSemaphore(value: 0)
    let joined = DispatchGroup()
    joined.enter()
    DispatchQueue.global(qos: .utility).async {
      defer { joined.leave() }
      var server = MCPServer(
        store: store, environment: [:], now: { Date(timeIntervalSince1970: 100) }, discovery: FixtureEmptyDiscovery(),
        harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
        writeResponse: {
          responses.append($0)
          responded.signal()
        }, serverVersion: "0.0.0")
      server.run { try MCPInput.read(descriptor: descriptor, maximumCount: $0) }
    }
    defer {
      input.fileHandleForWriting.closeFile()
      XCTAssertEqual(joined.wait(timeout: .now() + 5), .success, "EOF must join the actual server reader before fixture removal")
      input.fileHandleForReading.closeFile()
    }
    for id in [1, 2] {
      let request = Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}\n".utf8)
      try input.fileHandleForWriting.write(contentsOf: request)
      XCTAssertEqual(responded.wait(timeout: .now() + 2), .success, "Short request \(id) must respond while stdin remains open")
      XCTAssertGreaterThanOrEqual(fcntl(input.fileHandleForWriting.fileDescriptor, F_GETFD), 0)
    }
    let values = try responses.snapshot().map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    XCTAssertEqual(values.compactMap { $0["id"] as? Int }, [1, 2])
    XCTAssertTrue(values.allSatisfy { $0["result"] != nil && $0["error"] == nil })
  }

  func testNativeInputRejectsInvalidCapacitiesBeforeNativeRead() throws {
    for capacity in [-1, 0, 16_385] {
      var calls = 0
      XCTAssertThrowsError(
        try MCPInput.read(descriptor: -1, maximumCount: capacity) { _, _, _ in
          calls += 1
          return 0
        }
      ) { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected invalid capacity, got \(error)") }
        XCTAssertEqual(message, "Invalid MCP input read capacity")
      }
      XCTAssertEqual(calls, 0, "Invalid capacity \(capacity) must refuse before native I/O")
    }
  }

  func testNativeInputAcceptsBothCapacityBoundsWithExactBoundedBytes() throws {
    for capacity in [1, 16_384] {
      var calls = 0
      let bytes = try MCPInput.read(descriptor: -1, maximumCount: capacity) { descriptor, buffer, count in
        calls += 1
        XCTAssertEqual(descriptor, -1)
        XCTAssertEqual(count, capacity)
        XCTAssertNotNil(buffer)
        buffer?.initializeMemory(as: UInt8.self, repeating: 0x61, count: count)
        return count
      }
      XCTAssertEqual(calls, 1)
      XCTAssertEqual(bytes, Data(repeating: 0x61, count: capacity))
      XCTAssertLessThanOrEqual(try XCTUnwrap(bytes).count, 16_384)
    }
  }

  func testNativeInputRetriesInterruptedReadAndPreservesPOSIXFailure() throws {
    let input = Pipe()
    defer {
      input.fileHandleForWriting.closeFile()
      input.fileHandleForReading.closeFile()
    }
    try input.fileHandleForWriting.write(contentsOf: Data("short\n".utf8))
    var calls = 0
    let bytes = try MCPInput.read(descriptor: input.fileHandleForReading.fileDescriptor, maximumCount: 16 * 1_024) {
      descriptor, buffer, count in
      calls += 1
      if calls == 1 {
        errno = EINTR
        return -1
      }
      return Darwin.read(descriptor, buffer, count)
    }
    XCTAssertEqual(bytes, Data("short\n".utf8))
    XCTAssertEqual(calls, 2)
    XCTAssertThrowsError(try MCPInput.read(descriptor: -1, maximumCount: 16 * 1_024)) {
      assertNativePOSIXRefusal($0, code: EBADF, operation: "Read MCP stdin")
    }
  }

  func testChunkedFramingBoundsMalformedAndOversizedRecordsThenRecovers() throws {
    let ping = Data(#"{"jsonrpc":"2.0","id":19,"method":"ping"}"#.utf8)
    let exactLimit = ping + Data(repeating: 0x20, count: 1_048_576 - ping.count)
    let input = Data([0xC3, 0x28, 0x0A]) + Data(repeating: 0x20, count: 1_048_577) + Data([0x0A]) + exactLimit + Data([0x0A]) + ping
    let responses = try framedResponses(input)
    XCTAssertEqual(responses.count, 4, "Malformed and oversized records each respond once, then valid framing recovers")
    XCTAssertEqual((responses[0]["error"] as? [String: Any])?["code"] as? Int, -32700)
    XCTAssertEqual((responses[1]["error"] as? [String: Any])?["code"] as? Int, -32600)
    for response in responses.suffix(2) {
      XCTAssertEqual(response["id"] as? Int, 19, "Both the exact-limit and unterminated final request remain usable")
      XCTAssertNotNil(response["result"])
      XCTAssertNil(response["error"])
    }
  }

  func testChunkedFramingIgnoresBoundedBlankButRejectsOversizedEOFRecord() throws {
    XCTAssertTrue(try framedResponses(Data(repeating: 0x20, count: 1_048_576) + Data([0x0A])).isEmpty)
    let responses = try framedResponses(Data(repeating: 0x20, count: 1_048_577))
    XCTAssertEqual(responses.count, 1)
    XCTAssertEqual((responses.first?["error"] as? [String: Any])?["code"] as? Int, -32600)
  }

  private func framedResponses(_ input: Data) throws -> [[String: Any]] {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let responses = RequestEvaluationResponses()
    var server = MCPServer(
      store: store, environment: [:], now: { Date(timeIntervalSince1970: 1_600_000_000) }, discovery: FixtureEmptyDiscovery(),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(), writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
    let buffered = RequestBufferObservation()
    server.inputBufferObserved = { buffered.record($0) }
    var offset = 0
    server.run { maximumCount in
      XCTAssertEqual(maximumCount, 16 * 1_024, "The input adapter must never ask for an unbounded record")
      guard offset < input.count else { return nil }
      let end = min(input.count, offset + min(maximumCount, 4_093))
      defer { offset = end }
      return input.subdata(in: offset..<end)
    }
    XCTAssertLessThanOrEqual(
      buffered.maximum, 1_048_576, "The live record allocation must stay bounded even before parsing an oversized record")
    return try responses.snapshot().map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
  }

  func testSessionPredicateReturnsOnlyLiteralOwnerInBothEncodedPayloads() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let ownedFixture = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(ownedFixture.matchesCurrentPath, "Fixture identity must match before removal")
      XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      print("Owned fixture removed: \(directory.path)")
    }
    let composed = try registerWork(in: store, sessionID: "caf\u{00E9}")
    let decomposed = try registerWork(in: store, sessionID: "cafe\u{0301}")
    XCTAssertNotEqual(composed.id, decomposed.id)
    let codex = directory.appendingPathComponent("codex-sessions")
    let claude = directory.appendingPathComponent("claude-projects")
    for root in [codex, claude] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
    let harness = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    for owners in [[composed], [decomposed], [composed, decomposed]] {
      let arguments: [String: Any] = owners.count == 1 ? ["sessionId": owners[0].sessionID] : [:]
      let responses = try runNativeMCP(
        lines: [["jsonrpc": "2.0", "id": 46, "method": "tools/call", "params": ["name": "list_work", "arguments": arguments]]],
        store: store, harness: harness, now: fixtureRuntime.now)
      let response = try XCTUnwrap(responses.first)
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      XCTAssertNil(result["isError"])
      let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      for payload in [structured, textPayload] {
        let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
        XCTAssertEqual(payload["count"] as? Int, owners.count)
        XCTAssertEqual(Set(entries.compactMap { $0["id"] as? String }), Set(owners.map(\.id)), "MCP session filter selects literal IDs")
        XCTAssertEqual(
          Set(try entries.map { Data(try XCTUnwrap($0["sessionId"] as? String).utf8) }), Set(owners.map { Data($0.sessionID.utf8) }),
          "MCP session filter preserves literal owner bytes")
        for owner in owners {
          let entry = try XCTUnwrap(entries.first { $0["id"] as? String == owner.id })
          XCTAssertEqual(Data(try XCTUnwrap(entry["sessionId"] as? String).utf8), Data(owner.sessionID.utf8))
        }
      }
    }
  }

  func testGrantChangeFallbackReturnsFreshCommittedRowsAndNormalizedRepositoryInBothEncodedPayloads() throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    for selectAlias in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
      defer { try? FileManager.default.removeItem(at: directory) }
      let root = directory.appendingPathComponent("root")
      let repository = root.appendingPathComponent("repo")
      let second = directory.appendingPathComponent("second")
      let alias = directory.appendingPathComponent("alias")
      for url in [repository, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
      let workspace = try store.addWorkspace(path: root.path)
      let claim = try registerWork(in: store, repositoryPath: repository.path, summary: "Old snapshot detail")
      _ = try registerWork(in: store, sessionID: "competitor", repositoryPath: second.path)
      let filter = selectAlias ? alias.appendingPathComponent("repo").path : repository.path
      let oldSnapshot = try store.snapshot(repositoryPath: filter)
      XCTAssertEqual(oldSnapshot.repositoryPath, selectAlias ? filter : claim.repositoryPath)
      XCTAssertEqual(oldSnapshot.items.first { $0.id == claim.id }?.summary, "Old snapshot detail")
      XCTAssertEqual(oldSnapshot.items.first { $0.id == claim.id }?.status, .active)
      let discoveries = [
        DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: claim.branch,
          lastCommitSubject: "Recent activity", lastCommitAt: evaluatedAt)
      ]
      XCTAssertNotNil(
        ActivityReconciler().merge(
          items: [claim], discoveries: discoveries, harnessActivity: [], workspaces: oldSnapshot.workspaces, evaluatedAt: evaluatedAt
        ).first?.observedActivityAt)
      let discovery = RequestEvaluationDiscovery(
        items: discoveries, clock: TestDateProvider(evaluatedAt), completedAt: evaluatedAt,
        duringScan: {
          let writer = LogbookStore(runtime: fixtureRuntime.replacingNow({ evaluatedAt }), databaseURL: store.databaseURL)
          _ = try writer.update(id: claim.id, status: .waiting, summary: "Fresh committed detail")
          _ = try writer.addWorkspace(path: selectAlias ? alias.path : second.path)
        })
      let responses = RequestEvaluationResponses()
      var server = MCPServer(
        store: store, environment: [:], now: { evaluatedAt }, discovery: discovery,
        harnessActivityDiscovery: RequestEvaluationHarnessDiscovery(), writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
      let request: [String: Any] = [
        "jsonrpc": "2.0", "id": 44, "method": "tools/call", "params": ["name": "list_work", "arguments": ["repositoryPath": filter]],
      ]
      server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
      let freshSnapshot = try store.snapshot(repositoryPath: filter)
      XCTAssertNotEqual(discoveryRootIdentity(oldSnapshot.workspaces), discoveryRootIdentity(freshSnapshot.workspaces))
      XCTAssertEqual(freshSnapshot.repositoryPath, claim.repositoryPath)
      let freshClaim = try XCTUnwrap(freshSnapshot.items.first { $0.id == claim.id })
      XCTAssertEqual(freshClaim.summary, "Fresh committed detail")
      XCTAssertEqual(freshClaim.status, .waiting)
      XCTAssertEqual(responses.snapshot().count, 1)
      let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().first)) as? [String: Any])
      XCTAssertEqual(response["id"] as? Int, 44)
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      XCTAssertNil(result["isError"])
      let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      let timestamp = ISO8601DateFormatter().string(from: evaluatedAt)
      let expectedEntry: [String: Any] = [
        "id": claim.id, "sessionId": "session-1", "harness": "codex", "theme": "Theme", "repositoryPath": claim.repositoryPath,
        "repositoryName": "repo", "branch": "feature/work", "summary": "Fresh committed detail", "checkStatus": "unknown",
        "status": "waiting", "createdAt": timestamp, "updatedAt": timestamp, "heartbeatAt": timestamp, "stale": false, "drifted": false,
      ]
      let expected: [String: Any] = [
        "count": 1, "entries": [expectedEntry], "scanComplete": false,
        "scanDiagnostics": ["Workspaces changed during local discovery; retry list_work."],
      ]
      for payload in [structured, textPayload] {
        XCTAssertEqual(payload as NSDictionary, expected as NSDictionary, "Fresh fallback payload for selectAlias=\(selectAlias)")
      }
    }
  }

  func testGitOnlyDiagnosticAndCleanScanAreExactInBothEncodedPayloads() throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, repositoryPath: directory.path)
    for diagnostics in [[], ["Git-only omission"]] {
      let responses = RequestEvaluationResponses()
      let harness = CapturingRequestHarnessDiscovery(items: [], diagnostics: [])
      var server = MCPServer(
        store: store, environment: [:], now: { evaluatedAt },
        discovery: RequestEvaluationDiscovery(
          items: [], clock: TestDateProvider(evaluatedAt), completedAt: evaluatedAt, diagnostics: diagnostics),
        harnessActivityDiscovery: harness, writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
      server.process(line: #"{"jsonrpc":"2.0","id":45,"method":"tools/call","params":{"name":"list_work","arguments":{}}}"#)
      XCTAssertEqual(harness.captured.count, 1)
      XCTAssertEqual(harness.captured.first?.0, [workspace])
      XCTAssertEqual(harness.captured.first?.1, evaluatedAt.addingTimeInterval(-WorkItem.staleInterval))
      XCTAssertEqual(responses.snapshot().count, 1)
      let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().first)) as? [String: Any])
      XCTAssertEqual(response["id"] as? Int, 45)
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      XCTAssertNil(result["isError"])
      let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      XCTAssertEqual(structured as NSDictionary, textPayload as NSDictionary)
      for payload in [structured, textPayload] {
        XCTAssertEqual(payload["scanComplete"] as? Bool, diagnostics.isEmpty)
        XCTAssertEqual(payload["scanDiagnostics"] as? [String], diagnostics)
        XCTAssertEqual(payload["count"] as? Int, 1)
        let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?["id"] as? String, claim.id)
        XCTAssertEqual(entries.first?["repositoryPath"] as? String, claim.repositoryPath)
      }
    }
  }

  func testHarnessOnlyCompositionCapturesRequestCutoffAndGrantsInBothEncodedPayloads() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let heartbeat = evaluatedAt.addingTimeInterval(-WorkItem.staleInterval - 100)
    let validAt = evaluatedAt.addingTimeInterval(-WorkItem.staleInterval + 30)
    let futureAt = evaluatedAt.addingTimeInterval(30)
    let completedAt = evaluatedAt.addingTimeInterval(60)
    let (store, directory) = try makeTemporaryStore(now: { heartbeat })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("selected")
    let otherRoot = directory.appendingPathComponent("other")
    for url in [root, otherRoot] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    _ = try store.addWorkspace(path: root.path)
    _ = try store.addWorkspace(path: otherRoot.path)
    let alias = directory.appendingPathComponent("selected-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    _ = try store.addWorkspace(path: alias.path)
    var claims: [WorkItem] = []
    for name in ["valid", "future", "nonfinite"] {
      let repository = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
      claims.append(try registerWork(in: store, sessionID: name, repositoryPath: repository.path, branch: "feature/\(name)"))
    }
    let hookAt = heartbeat.addingTimeInterval(1)
    try runSQLite(databaseURL: store.databaseURL, sql: "UPDATE work_items SET harness_activity_at = \(hookAt.timeIntervalSince1970);")
    let durableBefore = try store.list()
    let observations = zip(
      claims,
      [
        [validAt, futureAt, Date(timeIntervalSince1970: .infinity)], [futureAt],
        [Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: .nan)],
      ]
    ).flatMap { claim, dates in
      dates.map { date in
        DetectedHarnessActivity(
          sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, branch: claim.branch,
          activityAt: date,
          verifiedCheckout: GitCheckout(
            path: claim.repositoryPath, branch: claim.branch, headChangedAt: heartbeat,
            verifiedAt: date.timeIntervalSince1970.isFinite ? completedAt : Date(timeIntervalSince1970: .infinity)))
      }
    }
    for diagnostics in [[], ["Harness-only omission"]] {
      let grants = try store.listWorkspaces()
      let clock = TestDateProvider(evaluatedAt)
      let harness = CapturingRequestHarnessDiscovery(items: observations, diagnostics: diagnostics)
      let responses = RequestEvaluationResponses()
      var server = MCPServer(
        store: store, environment: [:], now: clock.callAsFunction,
        discovery: RequestEvaluationDiscovery(items: [], clock: clock, completedAt: completedAt), harnessActivityDiscovery: harness,
        writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
      server.process(line: #"{"jsonrpc":"2.0","id":43,"method":"tools/call","params":{"name":"list_work","arguments":{}}}"#)
      XCTAssertEqual(clock(), completedAt)
      XCTAssertEqual(harness.captured.count, 1)
      XCTAssertEqual(harness.captured.first?.0, grants, "Harness must receive the selected grants and aliases")
      XCTAssertEqual(harness.captured.first?.1, evaluatedAt.addingTimeInterval(-WorkItem.staleInterval), "Cutoff belongs to request T")
      XCTAssertEqual(responses.snapshot().count, 1)
      let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.snapshot().first)) as? [String: Any])
      let result = try XCTUnwrap(response["result"] as? [String: Any])
      XCTAssertNil(result["isError"])
      let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
      let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
      let start = try XCTUnwrap(text.firstIndex(of: "{"))
      let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
      let appHarness = CapturingRequestHarnessDiscovery(items: observations, diagnostics: diagnostics)
      let model = LogbookModel(
        runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store,
        discovery: RequestEvaluationDiscovery(items: [], clock: TestDateProvider(evaluatedAt), completedAt: completedAt),
        harnessActivityDiscovery: appHarness)
      await model.refresh()
      for payload in [structured, textPayload] {
        XCTAssertEqual(payload["scanComplete"] as? Bool, diagnostics.isEmpty)
        XCTAssertEqual(payload["scanDiagnostics"] as? [String], diagnostics)
        XCTAssertEqual(payload["count"] as? Int, claims.count)
        let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
        for claim in claims {
          let entry = try XCTUnwrap(entries.first { $0["id"] as? String == claim.id })
          let appItem = try XCTUnwrap(model.workspaceFilteredItems.first { $0.id == claim.id })
          let expected = claim.id == claims[0].id ? validAt : nil
          XCTAssertEqual(appItem.observedActivityAt, expected)
          if expected != nil {
            XCTAssertEqual(appItem.activityState(at: evaluatedAt), .drifted)
            XCTAssertEqual(appItem.activityState(at: completedAt), .stale)
          }
          XCTAssertEqual(entry["observedActivityAt"] as? String, expected.map { ISO8601DateFormatter().string(from: $0) })
          XCTAssertEqual(entry["stale"] as? Bool, expected == nil)
          XCTAssertEqual(entry["drifted"] as? Bool, expected != nil)
          XCTAssertEqual(entry["stale"] as? Bool, appItem.isStale(at: evaluatedAt))
          XCTAssertEqual(entry["drifted"] as? Bool, appItem.isDrifted(at: evaluatedAt))
          XCTAssertEqual(entry["heartbeatAt"] as? String, ISO8601DateFormatter().string(from: heartbeat))
          XCTAssertEqual(entry["harnessActivityAt"] as? String, ISO8601DateFormatter().string(from: hookAt))
        }
      }
      XCTAssertEqual(try store.list(), durableBefore, "Read composition must preserve hook and heartbeat fields")
    }
  }

  func testListWorkWithholdsActivityAfterRequestEvaluationInBothEncodedPayloads() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 1_600_000_000)
    let candidate = evaluatedAt.addingTimeInterval(30)
    let completedAt = evaluatedAt.addingTimeInterval(60)
    let heartbeat = evaluatedAt.addingTimeInterval(-WorkItem.staleInterval - 100)
    let storeClock = TestDateProvider(heartbeat)
    let (store, directory) = try makeTemporaryStore(now: { storeClock() })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let repository = directory.appendingPathComponent("repository")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let stale = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/stale")
    let drifted = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/drifted")
    storeClock.set(evaluatedAt)
    let current = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/current")
    let discoveries = [
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: stale.repositoryPath, repositoryName: "repository", branch: stale.branch,
        lastCommitSubject: "Future at request evaluation", lastCommitAt: candidate),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: drifted.repositoryPath, repositoryName: "repository", branch: drifted.branch,
        lastCommitSubject: "Valid older activity", lastCommitAt: evaluatedAt.addingTimeInterval(-30), workingTreeActivityAt: candidate),
    ]
    let requestClock = TestDateProvider(evaluatedAt)
    let responses = RequestEvaluationResponses()
    var server = MCPServer(
      store: store, environment: [:], now: { requestClock() },
      discovery: RequestEvaluationDiscovery(items: discoveries, clock: requestClock, completedAt: completedAt),
      harnessActivityDiscovery: RequestEvaluationHarnessDiscovery(), writeResponse: { responses.append($0) }, serverVersion: "0.0.0")
    server.process(line: #"{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"list_work","arguments":{}}}"#)
    XCTAssertGreaterThan(candidate, evaluatedAt)
    XCTAssertLessThan(candidate, requestClock())
    XCTAssertEqual(requestClock(), completedAt)
    let emitted = responses.snapshot()
    XCTAssertEqual(emitted.count, 1)
    let encoded = try XCTUnwrap(emitted.first)
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertEqual(response["id"] as? Int, 42)
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    XCTAssertNil(result["isError"])
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    let start = try XCTUnwrap(text.firstIndex(of: "{"))
    let textPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start...].utf8)) as? [String: Any])
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store,
      discovery: RequestEvaluationDiscovery(items: discoveries, clock: TestDateProvider(evaluatedAt), completedAt: completedAt),
      harnessActivityDiscovery: RequestEvaluationHarnessDiscovery())
    await model.refresh()
    for payload in [structured, textPayload] {
      XCTAssertEqual(payload["scanComplete"] as? Bool, true)
      XCTAssertEqual(payload["count"] as? Int, 3)
      let entries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
      for claim in [stale, drifted, current] {
        let entry = try XCTUnwrap(entries.first { $0["id"] as? String == claim.id })
        let appItem = try XCTUnwrap(model.workspaceFilteredItems.first { $0.id == claim.id })
        XCTAssertEqual(entry["stale"] as? Bool, appItem.isStale(at: evaluatedAt))
        XCTAssertEqual(entry["drifted"] as? Bool, appItem.isDrifted(at: evaluatedAt))
        XCTAssertEqual(entry["heartbeatAt"] as? String, ISO8601DateFormatter().string(from: claim.heartbeatAt))
        XCTAssertNil(entry["harnessActivityAt"])
        if claim.id == drifted.id {
          XCTAssertEqual(entry["observedActivityAt"] as? String, ISO8601DateFormatter().string(from: evaluatedAt.addingTimeInterval(-30)))
          XCTAssertEqual(entry["drifted"] as? Bool, true)
          XCTAssertEqual(entry["stale"] as? Bool, false)
        } else {
          XCTAssertNil(entry["observedActivityAt"])
          XCTAssertEqual(entry["stale"] as? Bool, claim.id == stale.id)
          XCTAssertEqual(entry["drifted"] as? Bool, false)
        }
      }
    }
    let stored = try store.list()
    for claim in [stale, drifted, current] {
      let durable = try XCTUnwrap(stored.first { $0.id == claim.id })
      XCTAssertEqual(durable.heartbeatAt, claim.heartbeatAt)
      XCTAssertNil(durable.observedActivityAt)
      XCTAssertNil(durable.harnessActivityAt)
    }
  }
}
