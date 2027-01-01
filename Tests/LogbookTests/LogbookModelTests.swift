import CSQLite
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

private struct PausedDiscovery: WorkDiscovering {
  let item: DiscoveredWork
  let resume = DispatchSemaphore(value: 0)

  func scan(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    resume.wait()
    return DiscoveryScan(items: [item])
  }
}

// The lock protects the scan history while scans wait for the test to change and verify the selected alias.
private final class AliasChangeDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var scannedRoots: [[WorkspaceRoot]] = []
  let resume = DispatchSemaphore(value: 0)
  let workspaceID: String
  let repositoryPath: String
  let pauseReplacement: Bool

  init(workspaceID: String, repositoryPath: String, pauseReplacement: Bool = false) {
    self.workspaceID = workspaceID
    self.repositoryPath = repositoryPath
    self.pauseReplacement = pauseReplacement
  }

  var roots: [[WorkspaceRoot]] { lock.withLock { scannedRoots } }

  func scan(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let count = lock.withLock { () -> Int in
      scannedRoots.append(workspaces)
      return scannedRoots.count
    }
    if pauseReplacement && count <= 2 { _ = resume.wait(timeout: .now() + 10) } else if count == 1 { resume.wait() }
    return DiscoveryScan(items: [
      DiscoveredWork(
        workspaceID: workspaceID, repositoryPath: repositoryPath, repositoryName: "repo",
        branch: count == 1 ? "feature/old" : "feature/new", lastCommitSubject: "Work")
    ])
  }
}

private struct StubDiscovery: WorkDiscovering {
  let items: [DiscoveredWork]
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: items) }
}

// The lock protects the count read by the main actor after detached scans finish.
private final class CountingPersistenceDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var scans = 0
  let item: DiscoveredWork
  init(item: DiscoveredWork) { self.item = item }
  var count: Int { lock.withLock { scans } }
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    lock.withLock { scans += 1 }
    return DiscoveryScan(items: [item])
  }
}

// The connection callback runs on the detached persistence task; the lock protects its one-shot gate.
final class StoreConnectionGate: @unchecked Sendable {
  private let lock = NSLock()
  private var armed = false
  private var entered = false
  private var cancellationObserved = false
  private let runtime: LogbookRuntime
  let observeCancellationWhileHeld: Bool
  let resume = DispatchSemaphore(value: 0)
  init(runtime: LogbookRuntime, observeCancellationWhileHeld: Bool = false) {
    self.runtime = runtime
    self.observeCancellationWhileHeld = observeCancellationWhileHeld
  }
  func arm() { lock.withLock { armed = true } }
  func pauseIfArmed() {
    let shouldPause = lock.withLock { () -> Bool in
      guard armed && !entered else { return false }
      entered = true
      return true
    }
    if shouldPause {
      let deadline = runtime.monotonicNow().advanced(by: .seconds(5))
      while resume.wait(timeout: .now() + 0.01) == .timedOut && runtime.monotonicNow() < deadline {
        if observeCancellationWhileHeld { lock.withLock { cancellationObserved = Task.isCancelled } }
      }
      lock.withLock { cancellationObserved = Task.isCancelled }
    }
  }
  var didEnter: Bool { lock.withLock { entered } }
  var wasCancelled: Bool { lock.withLock { cancellationObserved } }
}

// The lock protects observations made by the detached scan and the main actor test.
private final class CancellationProbeDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var entered = false
  private var sawCancellation = false
  var didEnter: Bool { lock.withLock { entered } }
  var wasCancelled: Bool { lock.withLock { sawCancellation } }

  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    lock.withLock { entered = true }
    let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(2))
    while !Task.isCancelled && fixtureRuntime.monotonicNow() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    lock.withLock { sawCancellation = Task.isCancelled }
    return DiscoveryScan(items: [])
  }
}

// The lock tracks scan entry while the second scan waits; the timeout bounds a failed test's detached worker.
private final class PausedSecondDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var scanCount = 0
  let resume = DispatchSemaphore(value: 0)
  let item: DiscoveredWork
  let secondItem: DiscoveredWork?
  let secondDiagnostics: [String]
  let pausedScanNumber: Int

  init(item: DiscoveredWork, secondItem: DiscoveredWork? = nil, secondDiagnostics: [String] = [], pausedScanNumber: Int = 2) {
    self.item = item
    self.secondItem = secondItem
    self.secondDiagnostics = secondDiagnostics
    self.pausedScanNumber = pausedScanNumber
  }
  var count: Int { lock.withLock { scanCount } }

  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let count = lock.withLock { () -> Int in
      scanCount += 1
      return scanCount
    }
    if count == pausedScanNumber { _ = resume.wait(timeout: .now() + 10) }
    return DiscoveryScan(items: [count == 2 ? secondItem ?? item : item], diagnostics: count == pausedScanNumber ? secondDiagnostics : [])
  }
}

// The lock owns scan numbering; the gate observes cancellation in the actual held worker.
private final class HeldDiagnosticDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var scans = 0
  let gate = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
  let holdScan: Int
  let issues: [ScanDiagnostic]
  init(holdScan: Int = 2, issues: [ScanDiagnostic] = []) {
    self.holdScan = holdScan
    self.issues = issues
    gate.arm()
  }
  var count: Int { lock.withLock { scans } }
  func scan(in roots: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let number = lock.withLock {
      scans += 1;
      return scans
    }
    if number == holdScan { gate.pauseIfArmed() }
    return DiscoveryScan(
      items: [
        DiscoveredWork(
          workspaceID: roots[0].id, repositoryPath: roots[0].path, repositoryName: "repo", branch: number == 1 ? "old" : "late",
          lastCommitSubject: "Work")
      ], issues: number == 1 ? issues : [])
  }
}

private struct StubHarnessActivityDiscovery: HarnessActivityDiscovering {
  var activities: [DetectedHarnessActivity] = []
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: activities) }
}

// The lock protects the snapshot callback count written off the main actor.
private final class SnapshotReadCount: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = 0
  func increment() { lock.withLock { stored += 1 } }
  var value: Int { lock.withLock { stored } }
}

private struct DiagnosticDiscovery: WorkDiscovering {
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    DiscoveryScan(items: [], diagnostics: ["Git inspection failed in a repository"])
  }
}

private struct DiagnosticHarnessDiscovery: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    DiscoveryScan(items: [], diagnostics: ["Harness metadata unavailable"])
  }
}

private struct ScanRetentionDiscovery: WorkDiscovering, HarnessActivityDiscovering {
  let clock: TestDateProvider
  let workspaceID: String
  let repositoryPath: String

  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let phase = Int(clock().timeIntervalSince1970)
    return DiscoveryScan(
      items: [
        DiscoveredWork(
          workspaceID: workspaceID, repositoryPath: repositoryPath, repositoryName: "repo", branch: "phase/\(phase)",
          lastCommitSubject: "Work")
      ], diagnostics: phase == 2_000 ? ["Git partial inventory"] : [])
  }

  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    DiscoveryScan(items: [], diagnostics: clock().timeIntervalSince1970 == 3_000 ? ["Harness partial inventory"] : [])
  }
}

// The lock protects the scan history read by the test after detached discovery completes.
private final class WorkspaceIdentityDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var scannedRoots: [[WorkspaceRoot]] = []
  var roots: [[WorkspaceRoot]] { lock.withLock { scannedRoots } }

  func scan(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    lock.withLock { scannedRoots.append(workspaces) }
    return DiscoveryScan(
      items: workspaces.map { workspace in
        DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: workspace.path + "/repo", repositoryName: "repo",
          branch: workspace.aliases.isEmpty ? "root" : "alias", lastCommitSubject: "Work")
      })
  }
}

// The lock guards the only mutable stored value; discovered items are immutable.
private final class CountingDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var storedCount = 0
  let items: [DiscoveredWork]

  init(items: [DiscoveredWork]) { self.items = items }
  var count: Int { lock.withLock { storedCount } }
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    lock.withLock { storedCount += 1 }
    return DiscoveryScan(items: items)
  }
}

// The lock guards the only mutable stored value.
private final class CountingHarnessActivityDiscovery: HarnessActivityDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var storedCount = 0
  var count: Int { lock.withLock { storedCount } }

  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    lock.withLock { storedCount += 1 }
    return DiscoveryScan(items: [])
  }
}

@MainActor final class LogbookModelTests: XCTestCase {
  func testEarlierSuccessfulReorderPreservesIndependentErrorUntilLatestSuccess() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    for name in ["first", "second", "third"] {
      let path = directory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      _ = try seed.addWorkspace(path: path.path)
    }
    try seed.writeFixtureConfiguration()
    let earlier = StoreConnectionGate(runtime: fixtureRuntime)
    let latest = StoreConnectionGate(runtime: fixtureRuntime)
    let writes = SnapshotReadCount()
    let armed = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in
        guard armed.wait(timeout: .now()) == .success else { return }
        armed.signal()
        writes.increment()
        // The connections in order: the first reorder's check, the failing action, the first reorder's load, the second reorder's check.
        switch writes.value {
        case 1: earlier.pauseIfArmed()
        case 4: latest.pauseIfArmed()
        default: break
        }
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let claim = try registerWork(in: seed)
    let missing = WorkItem(
      id: "missing", sessionID: claim.sessionID, harness: claim.harness, theme: claim.theme, repositoryPath: claim.repositoryPath,
      repositoryName: claim.repositoryName, branch: claim.branch, summary: claim.summary, worktreePath: nil, pullRequestURL: nil,
      pullRequestState: nil, checkStatus: claim.checkStatus, status: claim.status, createdAt: claim.createdAt, updatedAt: claim.updatedAt,
      heartbeatAt: claim.heartbeatAt, closedAt: nil)
    earlier.arm()
    latest.arm()
    armed.signal()
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
    do {
      try await waitUntil { earlier.didEnter }
      model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
      model.setStatus(.completed, for: missing)
      try await waitUntil { model.errorMessage != nil }
      let independentError = model.errorMessage
      XCTAssertEqual(writes.value, 2)
      earlier.resume.signal()
      try await waitUntil { latest.didEnter }
      XCTAssertEqual(model.errorMessage, independentError, "An obsolete success must preserve another action's error")
      latest.resume.signal()
      try await waitUntil { model.errorMessage == nil }
      await model.cancelActions()
      XCTAssertEqual(try seed.listWorkspaces().map(\.id), model.workspaces.map(\.id))
    } catch {
      earlier.resume.signal()
      latest.resume.signal()
      await model.cancelActions()
      throw error
    }
  }

  func testCancelledReorderJoinsOperationalFailureWithoutErrorOrRecoveryRead() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    for name in ["first", "second"] {
      let path = directory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      _ = try seed.addWorkspace(path: path.path)
    }
    try seed.writeFixtureConfiguration()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    let failOnce = DispatchSemaphore(value: 0)
    let reads = SnapshotReadCount()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(
        snapshotRootsRead: { reads.increment() },
        connectionPrepared: { database in
          guard failOnce.wait(timeout: .now()) == .success else { return }
          gate.pauseIfArmed()
          XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
        }))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let baseline = reads.value
    let durableOrder = try seed.listWorkspaces().map(\.id)
    gate.arm()
    failOnce.signal()
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    var joined = false
    do {
      try await waitUntil { gate.didEnter }
      let cancellation = Task {
        await model.cancelActions()
        joined = true
      }
      for _ in 0..<20 { await Task.yield() }
      XCTAssertFalse(joined)
      gate.resume.signal()
      await cancellation.value
      XCTAssertTrue(gate.wasCancelled)
      XCTAssertTrue(joined)
      XCTAssertNil(model.errorMessage)
      XCTAssertNil(model.refusedChange)
      XCTAssertEqual(reads.value, baseline, "Cancelled failed reorder must not issue a recovery read")
      XCTAssertEqual(try seed.listWorkspaces().map(\.id), durableOrder, "The actual readonly write must fail")
    } catch {
      gate.resume.signal()
      await model.cancelActions()
      throw error
    }
  }

  func testEarlierFailedReorderCannotRecoverOverQueuedLatestOrder() async throws {
    try await proveFailedReorderSupersession(phase: .beforeRecovery)
  }

  func testReorderRecoveryRechecksLatestOwnershipAfterAwait() async throws {
    try await proveFailedReorderSupersession(phase: .duringRecovery)
  }

  private enum ReorderFailurePhase { case beforeRecovery, duringRecovery }

  private func proveFailedReorderSupersession(phase: ReorderFailurePhase) async throws {
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    let (seed, directory) = try makeTemporaryStore(now: { date })
    defer { try? FileManager.default.removeItem(at: directory) }
    let roots = try ["first", "second", "third"].map { name in
      let path = directory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      return try seed.addWorkspace(path: path.path)
    }
    try seed.writeFixtureConfiguration()
    let writeGate = StoreConnectionGate(runtime: fixtureRuntime)
    let recoveryGate = StoreConnectionGate(runtime: fixtureRuntime)
    let failOnce = DispatchSemaphore(value: 0)
    let snapshotReads = SnapshotReadCount()
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ date }), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(
        snapshotRootsRead: {
          snapshotReads.increment()
          recoveryGate.pauseIfArmed()
        },
        connectionPrepared: { database in
          guard failOnce.wait(timeout: .now()) == .success else { return }
          writeGate.pauseIfArmed()
          XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
        }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ date }), store: store, discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let baselineReads = snapshotReads.value
    let latestOrder = [roots[2].id, roots[0].id, roots[1].id]
    writeGate.arm()
    if phase == .duringRecovery { recoveryGate.arm() }
    failOnce.signal()
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
    do {
      try await waitUntil { writeGate.didEnter }
      if phase == .duringRecovery {
        writeGate.resume.signal()
        try await waitUntil { recoveryGate.didEnter }
        XCTAssertTrue(model.refusedChange?.contains("readonly") == true, "The actual SQLite write must fail before recovery")
      }
      model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
      XCTAssertEqual(model.workspaces.map(\.id), latestOrder)
      writeGate.resume.signal()
      recoveryGate.resume.signal()
      try await waitUntil { (try? seed.listWorkspaces().map(\.id)) == latestOrder && model.errorMessage == nil }
      await model.cancelActions()
      XCTAssertEqual(try seed.listWorkspaces().map(\.id), latestOrder)
      XCTAssertEqual(model.workspaces.map(\.id), latestOrder, "An obsolete recovery must not replace the latest optimistic order")
      if phase == .beforeRecovery {
        XCTAssertNil(model.refusedChange, "An obsolete failed reorder must not be reported")
        XCTAssertEqual(snapshotReads.value, baselineReads, "An obsolete failed reorder must not issue any recovery read")
      }
    } catch {
      writeGate.resume.signal()
      recoveryGate.resume.signal()
      await model.cancelActions()
      throw error
    }
  }

  func testQueuedWorkspaceReordersPersistLatestOrderAfterHeldEarlierWrite() async throws {
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    let (seed, directory) = try makeTemporaryStore(now: { date })
    defer { try? FileManager.default.removeItem(at: directory) }
    let roots = try ["first", "second", "third"].map { name in
      let path = directory.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
      return try seed.addWorkspace(path: path.path)
    }
    try seed.writeFixtureConfiguration()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    let entries = SnapshotReadCount()
    let earlyConnection = expectation(description: "Later reorder must not enter storage while its predecessor is held")
    earlyConnection.isInverted = true
    let observeEarlyConnection = DispatchSemaphore(value: 0)
    func stopObservingEarlyConnection() { _ = observeEarlyConnection.wait(timeout: .now()) }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ date }), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in
        entries.increment()
        if observeEarlyConnection.wait(timeout: .now()) == .success { earlyConnection.fulfill() }
        gate.pauseIfArmed()
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ date }), store: store, discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let baseline = entries.value
    gate.arm()
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
    do {
      try await waitUntil { gate.didEnter }
      observeEarlyConnection.signal()
      model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 3)
      await fulfillment(of: [earlyConnection], timeout: 0.2)
      stopObservingEarlyConnection()
      XCTAssertEqual(entries.value, baseline + 1, "The later reorder must not acquire a store connection while its predecessor is held")
      XCTAssertEqual(model.workspaces.map(\.id), [roots[2].id, roots[0].id, roots[1].id])
    } catch {
      gate.resume.signal()
      await model.cancelActions()
      throw error
    }
    gate.resume.signal()
    try await waitUntil { entries.value >= baseline + 2 }
    try await waitUntil { (try? seed.listWorkspaces().map(\.id)) == model.workspaces.map(\.id) }
    await model.cancelActions()
    XCTAssertEqual(try seed.listWorkspaces().map(\.id), [roots[2].id, roots[0].id, roots[1].id])
    XCTAssertNil(model.errorMessage)
    XCTAssertNil(model.refusedChange)
  }

  func testActionCancellationJoinsEveryStoreWorkerAndWithholdsLatePublication() async throws {
    for action in ["add", "remove", "reorder", "status", "failure"] {
      let (seed, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
      defer { try? FileManager.default.removeItem(at: directory) }
      let roots = ["first", "second", "third"].map { directory.appendingPathComponent($0) }
      for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
      let first = try seed.addWorkspace(path: roots[0].path)
      let second = try seed.addWorkspace(path: roots[1].path)
      try seed.writeFixtureConfiguration()
      let claim = try registerWork(in: seed, repositoryPath: roots[0].path)
      let gate = StoreConnectionGate(runtime: fixtureRuntime)
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: seed.databaseURL,
        testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in gate.pauseIfArmed() }))
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery()
      )
      await model.refresh()
      let publishedItems = model.items
      gate.arm()
      switch action {
      case "add": model.addWorkspaces([roots[2]])
      case "remove": model.removeWorkspace(first)
      case "reorder": model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 2)
      case "status": model.setStatus(.completed, for: claim)
      default:
        let missing = WorkItem(
          id: "missing-action-target", sessionID: claim.sessionID, harness: claim.harness, theme: claim.theme,
          repositoryPath: claim.repositoryPath, repositoryName: claim.repositoryName, branch: claim.branch, summary: claim.summary,
          worktreePath: nil, pullRequestURL: nil, pullRequestState: nil, checkStatus: claim.checkStatus, status: claim.status,
          createdAt: claim.createdAt, updatedAt: claim.updatedAt, heartbeatAt: claim.heartbeatAt, closedAt: nil)
        model.setStatus(.completed, for: missing)
      }
      var cancellationJoined = false
      var cleanup: Task<Void, Never>?
      do {
        try await waitUntil { gate.didEnter }
        cleanup = Task {
          await model.cancelActions();
          cancellationJoined = true
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(cancellationJoined, "\(action): cancellation must await the still-held native store worker")
      } catch {
        gate.resume.signal()
        await model.cancelActions()
        throw error
      }
      gate.resume.signal()
      await cleanup?.value
      XCTAssertTrue(cancellationJoined, "\(action): all owned actions must finish before lifecycle cleanup returns")
      XCTAssertTrue(gate.wasCancelled, "\(action): cancellation must reach the actual store worker")
      XCTAssertEqual(model.items, publishedItems, "\(action): cancelled actions must not publish late rows")
      XCTAssertNil(model.errorMessage, "\(action): cancellation must not publish a late generic failure")
      XCTAssertNil(model.refusedChange, "\(action): cancellation must not publish a late refusal")
      let snapshot = try seed.snapshot()
      switch action {
      case "add": XCTAssertEqual(Set(snapshot.workspaces.map { macOSRootAlias($0.path) }), Set(roots.map { canonicalPath($0) }))
      case "remove": XCTAssertEqual(snapshot.workspaces.map(\.id), [second.id])
      case "reorder": XCTAssertEqual(snapshot.workspaces.map(\.id), [second.id, first.id])
      case "status":
        XCTAssertEqual(try seed.item(id: claim.id).status, .completed, "A mutation already committed is not rolled back by UI cancellation")
        XCTAssertEqual(try seed.item(id: claim.id).heartbeatAt, claim.heartbeatAt)
      default: XCTAssertEqual(snapshot.items, publishedItems)
      }
    }
  }

  func testRefreshConsumesCoherentSnapshotDuringConcurrentAliasSelection() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (setup, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
    _ = try setup.addWorkspace(path: selected.path)
    let canonical = try registerWork(in: setup, sessionID: "owner", repositoryPath: repository.path, summary: "Canonical")
    clock.set(Date(timeIntervalSince1970: 2_000))
    let oldAlias = try registerWork(
      in: setup, sessionID: "owner", repositoryPath: alias.appendingPathComponent("repo").path, summary: "Alias")
    XCTAssertNotEqual(canonical.id, oldAlias.id)
    let writer = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: setup.databaseURL)
    let invocations = SnapshotReadCount()
    let reader = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(snapshotRootsRead: {
        invocations.increment()
        if invocations.value == 1 { _ = try writer.addWorkspace(path: alias.path) }
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: reader, discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(invocations.value, 1)
    XCTAssertEqual(Set(model.items.map(\.id)), Set([canonical.id, oldAlias.id]))
    XCTAssertEqual(model.workspaces.first?.aliases, [])
    await model.refresh()
    XCTAssertEqual(invocations.value, 2)
    XCTAssertEqual(model.items.count, 1)
    XCTAssertEqual(model.items.first?.summary, "Alias")
    XCTAssertEqual(model.workspaces.first?.aliases, [alias.path])
  }

  func testAddWorkspacePublishesClosedAliasSurvivorBeforePausedRescanWithoutRefresh() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 2_000_000_000))
    let (store, directory) = try makeTemporaryStore(now: { clock() })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let repository = root.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let workspace = try store.addWorkspace(path: root.path)
    let canonical = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, summary: "Canonical")
    clock.set(clock().addingTimeInterval(1))
    let aliased = try registerWork(
      in: store, sessionID: "owner", repositoryPath: alias.appendingPathComponent("repo").path, summary: "Closed alias")
    _ = try store.update(id: aliased.id, status: .completed, heartbeatPolicy: .preserve)
    XCTAssertNotEqual(canonical.id, aliased.id)
    let discovery = PausedSecondDiscovery(
      item: DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: canonical.branch,
        lastCommitSubject: "Work"))
    defer { discovery.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ clock() }), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(Set(model.items.map(\.id)), Set([canonical.id, aliased.id]))
    XCTAssertEqual(model.currentCount, 1)
    try store.changeFixtureRoot(to: alias)
    model.loadConfigurationAgain()
    try await waitUntil { discovery.count == 2 }
    XCTAssertTrue(model.isDiscovering)
    XCTAssertEqual(model.workspaces.map(\.id), [workspace.id])
    XCTAssertEqual(model.workspaces.first?.aliases, [alias.path])
    XCTAssertEqual(model.items.map(\.id), [aliased.id])
    XCTAssertEqual(model.items.first?.status, .completed)
    XCTAssertEqual(model.items.first?.summary, "Closed alias")
    XCTAssertEqual(model.items.first?.repositoryPath, canonicalPath(repository))
    XCTAssertNil(model.items.first?.worktreePath)
    XCTAssertEqual(model.currentCount, 0)
    XCTAssertEqual(model.allWorkspaceWorkCount, 0)
    XCTAssertEqual(model.workCount(in: try XCTUnwrap(model.workspaces.first)), 0)
    discovery.resume.signal()
    try await waitUntil { !model.isDiscovering }
    XCTAssertEqual(model.items.map(\.id), [aliased.id])
    XCTAssertEqual(model.items.first?.status, .completed)
    XCTAssertEqual(model.currentCount, 1)
    XCTAssertEqual(model.unclaimedCount, 1)
    XCTAssertEqual(model.allWorkspaceWorkCount, 1)
    XCTAssertEqual(model.workCount(in: try XCTUnwrap(model.workspaces.first)), 1)
    XCTAssertEqual(discovery.count, 2)
  }

  func testSelectedWorkspaceRetainsClaimsButWithholdsDiscoveriesAfterStoredRootRedirects() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let outside = directory.appendingPathComponent("outside")
    let repository = selected.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("repo"), withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: selected.path)
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "feature")
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "other", lastCommitSubject: "Work")
    try FileManager.default.removeItem(at: selected)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: outside)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: [discovery]),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(model.items.map(\.id), [claim.id])
    XCTAssertEqual(model.workspaceFilteredItems.map(\.id), [claim.id])
    XCTAssertEqual(model.visibleItems.map(\.id), [claim.id])
    XCTAssertNil(model.visibleItems.first?.observedActivityAt)
    XCTAssertTrue(model.workspaceFilteredDiscoveries.isEmpty)
    XCTAssertEqual(model.workCount(in: workspace), 1)
    XCTAssertEqual(model.currentCount, 1)
  }

  func testMissingFixedRootRetainsLexicalClaimsAndRestorationReenablesDiscovery() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("selected")
    let repository = root.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("selected-alias")
    let unselectedAlias = directory.appendingPathComponent("unselected-alias")
    let sibling = directory.appendingPathComponent("selected-sibling")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: root)
    let workspace = try store.addWorkspace(path: root.path)
    _ = try store.addWorkspace(path: alias.path)
    let rootClaim = try registerWork(in: store, sessionID: "root", repositoryPath: repository.path, branch: "feature")
    let aliasClaim = try registerWork(
      in: store, sessionID: "alias", repositoryPath: alias.appendingPathComponent("repo").path, branch: "feature")
    _ = try registerWork(
      in: store, sessionID: "unselected", repositoryPath: unselectedAlias.appendingPathComponent("repo").path, branch: "feature")
    _ = try registerWork(in: store, sessionID: "sibling", repositoryPath: sibling.appendingPathComponent("repo").path)
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: repository.path, repositoryName: "repo", branch: "feature", lastCommitSubject: "Work",
      lastCommitAt: evaluatedAt.addingTimeInterval(-30))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: [discovery]),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [rootClaim.id, aliasClaim.id])
    XCTAssertEqual(model.visibleDiscoveries.count, 0)
    XCTAssertNotNil(model.visibleItems.first { $0.id == rootClaim.id }?.observedActivityAt)
    try FileManager.default.removeItem(at: alias)
    try FileManager.default.removeItem(at: unselectedAlias)
    try FileManager.default.removeItem(at: root)
    await model.refresh()
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [rootClaim.id, aliasClaim.id])
    XCTAssertEqual(model.workCount(in: workspace), 2)
    XCTAssertEqual(model.currentCount, 2)
    XCTAssertTrue(model.workspaceFilteredDiscoveries.isEmpty)
    XCTAssertTrue(model.visibleItems.allSatisfy { $0.observedActivityAt == nil })
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: root)
    await model.refresh()
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [rootClaim.id, aliasClaim.id])
    XCTAssertEqual(model.workCount(in: workspace), 2)
    XCTAssertNotNil(model.visibleItems.first { $0.id == rootClaim.id }?.observedActivityAt)
  }

  func testSelectedLegacyFilesystemRootCannotFilterInRootMetadata() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: "INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('legacy-root', '/', 'root', 1, 0);")
    let claim = try registerWork(in: store, repositoryPath: "/", branch: "feature")
    let discovery = DiscoveredWork(
      workspaceID: "legacy-root", repositoryPath: "/", repositoryName: "root", branch: "other", lastCommitSubject: "Work")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: [discovery]),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = "legacy-root"
    XCTAssertEqual(model.items.map(\.id), [claim.id])
    XCTAssertTrue(model.workspaceFilteredItems.isEmpty)
    XCTAssertTrue(model.workspaceFilteredDiscoveries.isEmpty)
  }

  func testMissingChildUnderStableRootRetainsDurableClaimsAcrossScopesAndLensesWithoutInferredActivity() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt.addingTimeInterval(-60) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("selected")
    let child = root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: root.path)
    let open = try registerWork(in: store, sessionID: "open", theme: "Open", repositoryPath: child.path, branch: "feature/open")
    let completed = try registerWork(
      in: store, sessionID: "completed", theme: "Completed", repositoryPath: child.path, branch: "feature/closed")
    let closed = try store.update(id: completed.id, status: .completed, heartbeatPolicy: .preserve)
    try FileManager.default.removeItem(at: child)
    XCTAssertTrue(workspace.hasStablePath)
    XCTAssertFalse(FileManager.default.fileExists(atPath: child.path))
    let claims = [open, closed]
    let discoveries = claims.map { claim in
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: claim.branch,
        lastCommitSubject: "Matching injected metadata", lastCommitAt: evaluatedAt)
    }
    let activities = claims.map { claim in
      DetectedHarnessActivity(
        sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, branch: claim.branch,
        activityAt: evaluatedAt,
        verifiedCheckout: verifiedCheckout(path: claim.repositoryPath, branch: claim.branch, activityAt: evaluatedAt))
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: activities))
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(model.discoveredWork.count, 2)
    XCTAssertEqual(model.detectedHarnessActivity.count, 2)
    XCTAssertEqual(Set(model.workspaceFilteredItems.map(\.id)), Set(claims.map(\.id)))
    XCTAssertTrue(model.workspaceFilteredItems.allSatisfy { $0.observedActivityAt == nil })
    XCTAssertTrue(model.workspaceFilteredDiscoveries.isEmpty)
    for (scope, expected) in [(EntryScope.current, [open]), (.archived, [closed]), (.all, claims)] {
      model.selectedScope = scope
      let expectedIDs = Set(expected.map(\.id))
      for lens in WorkspaceLens.allCases {
        model.selectedLens = lens
        XCTAssertEqual(Set(model.visibleItems.map(\.id)), expectedIDs, "\(scope) / \(lens)")
        XCTAssertTrue(model.visibleDiscoveries.isEmpty)
        XCTAssertTrue(model.visibleItems.allSatisfy { $0.observedActivityAt == nil })
        XCTAssertEqual(Set(model.themeGroups.flatMap(\.items).map(\.id)), expectedIDs)
        XCTAssertEqual(Set(model.sessionGroups.flatMap(\.items).map(\.id)), expectedIDs)
        XCTAssertEqual(Set(model.repositoryInventories.flatMap(\.claims).map(\.id)), expectedIDs)
        XCTAssertTrue(model.repositoryInventories.allSatisfy { $0.discoveries.isEmpty })
        XCTAssertEqual(model.count(for: .themes), expected.count)
        XCTAssertEqual(model.count(for: .sessions), expected.count)
        XCTAssertEqual(model.count(for: .repositories), 1)
        XCTAssertTrue(model.hasVisibleContent)
        XCTAssertEqual(model.currentCount, 1)
        XCTAssertEqual(model.workCount(in: workspace), 1)
        XCTAssertEqual(model.unclaimedCount, 0)
        XCTAssertEqual(model.driftedCount, 0)
        XCTAssertEqual(model.staleCount, 0)
      }
    }
    XCTAssertEqual(try store.list(), model.items)
    XCTAssertTrue(model.items.allSatisfy { $0.observedActivityAt == nil })
  }

  func testRefreshLoadsAChangedFileAndReportsOneItCannotUseUntilItIsCorrected() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let roots = ["first", "second", "third"].map { directory.appendingPathComponent($0) }
    for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    let first = try store.addWorkspace(path: roots[0].path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    let file = store.fixtureConfiguration.fileURL
    try store.fixtureConfiguration.update(for: store) { _ in [.addWorkspace(.init(name: "added", root: roots[1].path))] }
    let changed = try Data(contentsOf: file)
    await model.refresh()
    XCTAssertEqual(model.workspaces.map(\.name), [first.name, "added"])

    try Data("version: 1\nworkspaces: nope\n".utf8).write(to: file)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .configurationError("Line 2: “workspaces” must be a list."))
    XCTAssertEqual(model.workspaces.map(\.name), [first.name, "added"])

    try changed.write(to: file)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .ready)

    try FileManager.default.removeItem(at: file)
    model.addWorkspaces([roots[2]])
    try await waitUntil { model.refusedChange != nil }
    XCTAssertNil(model.errorMessage)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "A change must not start a file without the other workspaces")
    await model.refresh()
    guard case .configurationError(let missing) = model.sidebarScanStatus else { return XCTFail("\(model.sidebarScanStatus)") }
    XCTAssertTrue(missing.hasPrefix("There is no configuration in "), missing)
    XCTAssertEqual(model.refusedChange, missing, "Refreshing must not take the reason away before it was read")
    XCTAssertEqual(model.workspaces.map(\.name), [first.name, "added"])

    model.refusedChange = nil
    model.moveWorkspaces(fromOffsets: [1], toOffset: 0)
    try await waitUntil { model.refusedChange != nil && model.workspaces.map(\.name) == [first.name, "added"] }
    XCTAssertEqual(model.refusedChange, missing)
    XCTAssertNil(model.errorMessage)

    try changed.write(to: file)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .ready)
  }

  func testOnlyAChangeThatWasNotSavedIsReportedAsRefused() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let roots = ["first", "second"].map { directory.appendingPathComponent($0) }
    for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    try seed.addWorkspace(path: roots[0].path)
    let file = seed.fixtureConfiguration.fileURL
    let failOnce = DispatchSemaphore(value: 0)
    failOnce.signal()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
        // Only the first connection after the new workspace is in the file fails, and that is the one that loads it.
        guard (try? String(contentsOf: file, encoding: .utf8))?.contains("second") == true, failOnce.wait(timeout: .now()) == .success
        else { return }
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let saved = try Data(contentsOf: file)
    let stored = try seed.listWorkspaces()

    model.addWorkspaces([directory.appendingPathComponent("absent")])
    try await waitUntil { model.refusedChange != nil }
    XCTAssertEqual(try Data(contentsOf: file), saved)
    model.refusedChange = nil

    let dotfiles = directory.appendingPathComponent("dotfiles")
    try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: false)
    try FileManager.default.moveItem(at: file, to: dotfiles.appendingPathComponent("config.yml"))
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: dotfiles.appendingPathComponent("config.yml"))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dotfiles.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotfiles.path) }
    model.removeWorkspace(model.workspaces[0])
    try await waitUntil { model.refusedChange != nil }
    XCTAssertTrue(model.refusedChange?.contains("config.yml") == true, model.refusedChange ?? "")
    XCTAssertEqual(try Data(contentsOf: file), saved)
    XCTAssertEqual(try seed.listWorkspaces(), stored)
    XCTAssertNil(model.errorMessage)
    model.refusedChange = nil
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dotfiles.path)

    model.addWorkspaces([roots[1]])
    try await waitUntil { model.errorMessage != nil }
    XCTAssertTrue(model.errorMessage?.contains("readonly") == true, model.errorMessage ?? "")
    XCTAssertNil(model.refusedChange, "The workspace is in the file")
    XCTAssertEqual(try seed.fixtureConfiguration.read()?.configuration.workspaces.map(\.root), roots.map(\.path))
    await model.cancelActions()
  }

  func testUngrantedLegacyWorkspaceCannotClaimLexicalMetadata() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("legacy")
    let repository = root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try store.prepare()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql:
        "INSERT INTO workspaces (id, path, name, added_at, sort_order, requires_reselection) VALUES ('legacy', '\(root.path)', 'legacy', 1, 0, 1);"
    )
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "feature")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    try FileManager.default.removeItem(at: store.fixtureConfiguration.fileURL)
    await model.refresh()
    model.selectedWorkspaceID = "legacy"
    XCTAssertEqual(model.items.map(\.id), [claim.id])
    XCTAssertTrue(model.workspaceFilteredItems.isEmpty)
    XCTAssertEqual(model.workCount(in: try XCTUnwrap(model.selectedWorkspace)), 0)
  }

  func testAvailableFixedRootKeepsEscapingClaimOutOfWorkspaceDisplay() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("selected")
    let outside = directory.appendingPathComponent("outside")
    let escaped = root.appendingPathComponent("escaped")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("repo"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: escaped, withDestinationURL: outside)
    let workspace = try store.addWorkspace(path: root.path)
    let claim = try registerWork(in: store, repositoryPath: escaped.appendingPathComponent("repo").path, branch: "feature")
    XCTAssertEqual(claim.repositoryPath, escaped.appendingPathComponent("repo").path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(model.items.map(\.id), [claim.id])
    XCTAssertTrue(model.visibleItems.isEmpty)
    XCTAssertEqual(model.workCount(in: workspace), 0)
  }

  func testScopeAttentionAndLensCounts() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = fixture.model

    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [fixture.stale.id, fixture.fresh.id])
    XCTAssertEqual(Set(model.visibleDiscoveries.map(\.branch)), ["feature/unclaimed-a", "feature/unclaimed-b"])
    XCTAssertEqual(model.currentCount, 4)
    XCTAssertEqual(model.staleCount, 1)
    XCTAssertEqual(model.driftedCount, 0)
    XCTAssertEqual(model.unclaimedCount, 2)
    XCTAssertEqual(model.count(for: .themes), 3)
    XCTAssertEqual(model.count(for: .sessions), 3)
    XCTAssertEqual(model.count(for: .repositories), 4)

    model.selectedScope = .archived
    XCTAssertEqual(model.visibleItems.map(\.id), [fixture.closed.id])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)

    model.toggleAttention(.stale)
    XCTAssertEqual(model.selectedScope, .current)
    XCTAssertEqual(model.visibleItems.map(\.id), [fixture.stale.id])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    model.toggleAttention(.stale)
    XCTAssertNil(model.selectedAttention)

    model.selectedLens = .sessions
    model.toggleAttention(.unclaimed)
    XCTAssertEqual(model.selectedLens, .sessions)
    XCTAssertTrue(model.visibleItems.isEmpty)
    XCTAssertEqual(model.visibleDiscoveries.count, 2)
    XCTAssertTrue(model.hasVisibleContent)
    XCTAssertEqual(model.count(for: .sessions), 1)

    model.selectedLens = .themes
    XCTAssertEqual(model.selectedAttention, .unclaimed)
    XCTAssertEqual(model.count(for: .themes), 1)
  }

  func testDriftedAttentionShowsHarnessActivityWithoutUnclaimedDiscoveries() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try initializeRepository(at: URL(fileURLWithPath: fixture.stale.repositoryPath), branch: fixture.stale.branch)
    _ = try fixture.store.observeActivity(
      sessionID: fixture.stale.sessionID, harness: fixture.stale.harness, workingDirectory: fixture.stale.repositoryPath)
    await fixture.model.refresh()

    XCTAssertEqual(fixture.model.staleCount, 0)
    XCTAssertEqual(fixture.model.driftedCount, 1)
    fixture.model.toggleAttention(.drifted)
    XCTAssertEqual(fixture.model.visibleItems.map(\.id), [fixture.stale.id])
    XCTAssertTrue(fixture.model.visibleDiscoveries.isEmpty)
    fixture.model.searchText = "drifted"
    XCTAssertEqual(fixture.model.visibleItems.map(\.id), [fixture.stale.id])
  }

  func testGitScanMarksWorkAfterTheLogbookHeartbeatAsDrifted() async throws {
    let fixture = try await makeFixture(staleDetectedActivityAt: Date(timeIntervalSince1970: 1_700_000_000))
    defer { try? FileManager.default.removeItem(at: fixture.directory) }

    XCTAssertEqual(fixture.model.driftedCount, 1)
    fixture.model.toggleAttention(.drifted)
    XCTAssertEqual(fixture.model.visibleItems.map(\.id), [fixture.stale.id])
    XCTAssertNotNil(fixture.model.visibleItems.first?.observedActivityAt)
  }

  func testModelEvaluationClockFiltersFutureGitCandidateAndAttentionState() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt.addingTimeInterval(-3 * 24 * 60 * 60) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let dirtyPath = directory.appendingPathComponent("dirty")
    let futurePath = directory.appendingPathComponent("future")
    try FileManager.default.createDirectory(at: dirtyPath, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: futurePath, withIntermediateDirectories: true)
    let dirty = try registerWork(in: store, sessionID: "dirty", repositoryPath: dirtyPath.path, branch: "feature")
    let future = try registerWork(in: store, sessionID: "future", repositoryPath: futurePath.path, branch: "feature")
    let validDate = evaluatedAt.addingTimeInterval(-30)
    let invalidDate = evaluatedAt.addingTimeInterval(1)
    let discoveries = [
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: dirtyPath.path, repositoryName: "dirty", branch: "feature",
        lastCommitSubject: "Future commit", lastCommitAt: invalidDate, workingTreeActivityAt: validDate, isDirty: true),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: futurePath.path, repositoryName: "future", branch: "feature",
        lastCommitSubject: "Future only", lastCommitAt: invalidDate),
    ]
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let items = model.workspaceFilteredItems
    XCTAssertEqual(items.first { $0.id == dirty.id }?.observedActivityAt, validDate)
    XCTAssertNil(items.first { $0.id == future.id }?.observedActivityAt)
    XCTAssertEqual(model.driftedCount, 1)
    XCTAssertEqual(model.staleCount, 1)
    model.toggleAttention(.drifted)
    XCTAssertEqual(model.visibleItems.map(\.id), [dirty.id])
    model.toggleAttention(.stale)
    XCTAssertEqual(model.visibleItems.map(\.id), [future.id])
  }

  func testHarnessScanMarksExistingMatchingSessionAsDrifted() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let activity = DetectedHarnessActivity(
      sessionID: fixture.stale.sessionID, harness: "codex", workingDirectory: fixture.stale.repositoryPath, activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: fixture.stale.repositoryPath, branch: fixture.stale.branch, activityAt: fixture.now))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: StubDiscovery(items: fixture.discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [activity]))

    await model.refresh()

    XCTAssertEqual(model.driftedCount, 1)
    XCTAssertEqual(model.workspaceFilteredItems.first { $0.id == fixture.stale.id }?.observedActivityAt, fixture.now)
  }

  func testHarnessScanUsesPathAndBranchButRejectsAnotherBranch() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let matching = DetectedHarnessActivity(
      sessionID: "pre-integration-task", harness: "codex", workingDirectory: fixture.stale.repositoryPath, branch: fixture.stale.branch,
      activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: fixture.stale.repositoryPath, branch: fixture.stale.branch, activityAt: fixture.now))
    var model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: StubDiscovery(items: fixture.discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [matching]))
    await model.refresh()
    XCTAssertEqual(model.driftedCount, 1)

    let wrongBranch = DetectedHarnessActivity(
      sessionID: "pre-integration-task", harness: "codex", workingDirectory: fixture.stale.repositoryPath, branch: "feature/something-else",
      activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: fixture.stale.repositoryPath, branch: fixture.stale.branch, activityAt: fixture.now))
    model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: StubDiscovery(items: fixture.discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [wrongBranch]))
    await model.refresh()
    XCTAssertEqual(model.driftedCount, 0)
    XCTAssertEqual(model.staleCount, 1)
  }

  func testCodexActivityWithoutBranchRequiresMatchingVerifiedCheckoutWithoutDiscovery() async throws {
    let oldCommit = Date(timeIntervalSince1970: 1_700_000_000).addingTimeInterval(-(4 * 24 * 60 * 60))
    let fixture = try await makeFixture(refresh: false, staleDetectedActivityAt: oldCommit)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let activity = DetectedHarnessActivity(
      sessionID: "pre-integration-codex-task", harness: "codex", workingDirectory: fixture.stale.repositoryPath, activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: fixture.stale.repositoryPath, branch: fixture.stale.branch, activityAt: fixture.now))
    for (checkout, expectedActivity) in [
      (activity.verifiedCheckout, fixture.now),
      (verifiedCheckout(path: fixture.stale.repositoryPath, branch: "feature/wrong", activityAt: fixture.now), nil), (nil, nil),
    ] {
      let candidate = DetectedHarnessActivity(
        sessionID: activity.sessionID, harness: activity.harness, workingDirectory: activity.workingDirectory,
        activityAt: activity.activityAt, verifiedCheckout: checkout)
      let model = LogbookModel(
        runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: StubDiscovery(items: []),
        harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [candidate]))
      await model.refresh()
      XCTAssertEqual(model.workspaceFilteredItems.first { $0.id == fixture.stale.id }?.observedActivityAt, expectedActivity)
      XCTAssertEqual(model.driftedCount, expectedActivity == nil ? 0 : 1)
    }
  }

  func testBranchlessHarnessActivityDoesNotGuessBetweenClaimsInTheSameDirectory() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    _ = try registerWork(
      in: fixture.store, sessionID: "another-session", repositoryPath: fixture.stale.repositoryPath, branch: fixture.stale.branch,
      summary: "Another claim")
    let activity = DetectedHarnessActivity(
      sessionID: "pre-integration-codex-task", harness: "codex", workingDirectory: fixture.stale.repositoryPath, activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: fixture.stale.repositoryPath, branch: fixture.stale.branch, activityAt: fixture.now))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: StubDiscovery(items: fixture.discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [activity]))

    await model.refresh()

    XCTAssertNil(model.workspaceFilteredItems.first { $0.id == fixture.stale.id }?.observedActivityAt)
    XCTAssertEqual(model.staleCount, 1)
  }

  func testSharedSessionActivityDoesNotCrossRepositoryOrBranch() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try FileManager.default.createDirectory(atPath: fixture.secondRoot.path + "/different-repository", withIntermediateDirectories: true)
    let other = try registerWork(
      in: fixture.store, sessionID: fixture.stale.sessionID, repositoryPath: fixture.secondRoot.path + "/different-repository",
      branch: "feature/other")
    let activity = DetectedHarnessActivity(
      sessionID: fixture.stale.sessionID, harness: "codex", workingDirectory: other.repositoryPath, branch: other.branch,
      activityAt: fixture.now, verifiedCheckout: verifiedCheckout(path: other.repositoryPath, branch: other.branch, activityAt: fixture.now)
    )
    let merged = ActivityReconciler().merge(
      items: [fixture.stale, other], discoveries: [], harnessActivity: [activity], workspaces: [fixture.firstRoot, fixture.secondRoot],
      evaluatedAt: fixture.now)
    XCTAssertNil(merged.first { $0.id == fixture.stale.id }?.observedActivityAt)
    XCTAssertEqual(merged.first { $0.id == other.id }?.observedActivityAt, fixture.now)
  }

  func testClosedClaimDoesNotAccumulateLaterActivity() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let closed = try fixture.store.item(id: fixture.closed.id)
    let open = try registerWork(
      in: fixture.store, sessionID: "open-control", repositoryPath: closed.repositoryPath, branch: closed.branch, summary: "Open control")
    let activity = DetectedHarnessActivity(
      sessionID: open.sessionID, harness: open.harness, workingDirectory: open.repositoryPath, branch: open.branch, activityAt: fixture.now,
      verifiedCheckout: verifiedCheckout(path: closed.repositoryPath, branch: closed.branch, activityAt: fixture.now))
    let discovery = DiscoveredWork(
      workspaceID: fixture.secondRoot.id, repositoryPath: closed.repositoryPath, repositoryName: closed.repositoryName,
      branch: closed.branch, lastCommitSubject: "Later commit", lastCommitAt: activity.activityAt)
    let merged = ActivityReconciler().merge(
      items: [closed, open], discoveries: [discovery], harnessActivity: [activity], workspaces: [fixture.firstRoot, fixture.secondRoot],
      evaluatedAt: fixture.now)
    XCTAssertNil(merged.first { $0.id == closed.id }?.observedActivityAt)
    XCTAssertEqual(merged.first { $0.id == open.id }?.observedActivityAt, fixture.now)
  }

  func testWorkspaceFilteringIncludesClaimsAndMatchingWorktrees() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = fixture.model

    model.selectedWorkspaceID = fixture.firstRoot.id
    XCTAssertEqual(model.allWorkspaceWorkCount, 4)
    XCTAssertEqual(Set(model.workspaceFilteredItems.map(\.id)), [fixture.stale.id, fixture.fresh.id])
    XCTAssertEqual(Set(model.workspaceFilteredDiscoveries.map(\.branch)), ["feature/fresh", "feature/unclaimed-a"])
    XCTAssertEqual(model.unclaimedDiscoveries.map(\.branch), ["feature/unclaimed-a"])
    XCTAssertEqual(model.workCount(in: fixture.firstRoot), 3)

    model.selectedWorkspaceID = fixture.secondRoot.id
    XCTAssertEqual(model.allWorkspaceWorkCount, 4)
    XCTAssertEqual(model.workspaceFilteredItems.map(\.id), [fixture.closed.id])
    XCTAssertEqual(model.unclaimedDiscoveries.map(\.branch), ["feature/unclaimed-b"])
  }

  func testOverlappingWorkspaceKeepsEveryContainingRootsDiscoveries() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let parent = try fixture.store.addWorkspace(path: fixture.directory.path)
    await fixture.model.refresh()
    fixture.model.selectedWorkspaceID = parent.id
    XCTAssertEqual(
      Set(fixture.model.workspaceFilteredDiscoveries.map(\.branch)), ["feature/fresh", "feature/unclaimed-a", "feature/unclaimed-b"])
    XCTAssertEqual(fixture.model.workCount(in: parent), 4)
    fixture.model.selectedWorkspaceID = fixture.firstRoot.id
    XCTAssertEqual(Set(fixture.model.workspaceFilteredDiscoveries.map(\.branch)), ["feature/fresh", "feature/unclaimed-a"])
  }

  func testRemovingOverlappingWorkspaceHidesRetainedDiscoveryUntilRemainingRootScanCompletes() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let nested = directory.appendingPathComponent("nested", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let parent = try store.addWorkspace(path: directory.path)
    let child = try store.addWorkspace(path: nested.path)
    try store.writeFixtureConfiguration()
    let discovery = DiscoveredWork(
      workspaceID: parent.id, repositoryPath: nested.appendingPathComponent("repo").path, repositoryName: "repo",
      branch: "feature/retained", lastCommitSubject: "Work")
    try FileManager.default.createDirectory(atPath: discovery.repositoryPath, withIntermediateDirectories: true)
    let pausedDiscovery = PausedSecondDiscovery(item: discovery)
    defer { pausedDiscovery.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: pausedDiscovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/retained"])
    model.removeWorkspace(parent)
    try await waitUntil { model.workspaces.map(\.id) == [child.id] && pausedDiscovery.count == 2 }
    model.selectedWorkspaceID = child.id
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/retained"])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    XCTAssertEqual(model.workCount(in: child), 0)
    pausedDiscovery.resume.signal()
    try await waitUntil { !model.isDiscovering }
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["feature/retained"])
    XCTAssertEqual(model.workCount(in: child), 1)
  }

  func testClaimRegisteredBeforeAliasSelectionAppearsOnlyInAuthorizedWorkspace() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt.addingTimeInterval(-3 * 24 * 60 * 60) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root", isDirectory: true)
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    let selectedAlias = directory.appendingPathComponent("selected-alias")
    let unselectedAlias = directory.appendingPathComponent("unselected-alias")
    let escapedAlias = root.appendingPathComponent("escaped")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("repo"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("repo"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: escapedAlias, withDestinationURL: outside)
    let selectedClaim = try registerWork(
      in: store, sessionID: "selected", repositoryPath: selectedAlias.appendingPathComponent("repo").path)
    let unselectedClaim = try registerWork(
      in: store, sessionID: "unselected", repositoryPath: unselectedAlias.appendingPathComponent("repo").path)
    let escapedClaim = try registerWork(in: store, sessionID: "escaped", repositoryPath: escapedAlias.appendingPathComponent("repo").path)
    let workspace = try store.addWorkspace(path: root.path)
    _ = try store.addWorkspace(path: selectedAlias.path)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(model.visibleItems.map(\.id), [selectedClaim.id])
    XCTAssertEqual(model.workCount(in: try XCTUnwrap(model.selectedWorkspace)), 1)
    XCTAssertEqual(model.currentCount, 1)
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    XCTAssertFalse(model.visibleItems.contains { $0.id == unselectedClaim.id || $0.id == escapedClaim.id })
    model.toggleAttention(.stale)
    XCTAssertEqual(model.visibleItems.map(\.id), [selectedClaim.id])
  }

  func testRestoredSelectedAliasRecoversInferredOwnershipWithoutChangingDurableClaims() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let root = fixture.url.appendingPathComponent("root")
    let repository = root.appendingPathComponent("repo")
    let outside = fixture.url.appendingPathComponent("outside")
    let selectedAlias = fixture.url.appendingPathComponent("selected-alias")
    let unselectedAlias = fixture.url.appendingPathComponent("unselected-alias")
    let escaping = root.appendingPathComponent("escaping")
    for path in [repository, outside] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: outside)
    let lease = Date(timeIntervalSince1970: 1_000)
    let evaluatedAt = Date(timeIntervalSince1970: 2_000)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ lease }), databaseURL: fixture.url.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: selectedAlias.path)
    try FileManager.default.removeItem(at: selectedAlias)
    let alias = try registerWork(in: store, sessionID: "alias-owner", repositoryPath: selectedAlias.appendingPathComponent("repo").path)
    let canonical = try registerWork(in: store, sessionID: "canonical-owner", repositoryPath: repository.path)
    let unselected = try registerWork(
      in: store, sessionID: "unselected", repositoryPath: unselectedAlias.appendingPathComponent("repo").path)
    let escaped = try registerWork(in: store, sessionID: "escaped", repositoryPath: escaping.path)
    let before = try store.list()
    XCTAssertEqual(alias.repositoryPath, selectedAlias.appendingPathComponent("repo").path)
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: root)
    let grants = try store.listWorkspaces()
    XCTAssertTrue(try XCTUnwrap(grants.first).hasStablePath)
    XCTAssertTrue(try XCTUnwrap(grants.first).aliases.contains(selectedAlias.path))
    let checkoutPath = canonicalPath(repository)
    let discovery = DiscoveredWork(
      workspaceID: try XCTUnwrap(grants.first).id, repositoryPath: checkoutPath, repositoryName: "repo", branch: alias.branch,
      worktreePath: checkoutPath, lastCommitSubject: "Work", lastCommitAt: evaluatedAt)
    let reconciler = ActivityReconciler()
    XCTAssertEqual(
      reconciler.merge(items: [alias], discoveries: [discovery], harnessActivity: [], workspaces: grants, evaluatedAt: evaluatedAt).first?
        .observedActivityAt, evaluatedAt, "Restored selected alias must recover inferred Git matching")
    let explicit = DetectedHarnessActivity(
      sessionID: alias.sessionID, harness: alias.harness, workingDirectory: checkoutPath, activityAt: evaluatedAt,
      verifiedCheckout: verifiedCheckout(path: checkoutPath, branch: alias.branch, activityAt: evaluatedAt))
    let recovered = reconciler.merge(
      items: before, discoveries: [], harnessActivity: [explicit], workspaces: grants, evaluatedAt: evaluatedAt)
    XCTAssertEqual(recovered.first { $0.id == alias.id }?.observedActivityAt, evaluatedAt, "Explicit same-owner alias recovery")
    XCTAssertNil(recovered.first { $0.id == canonical.id }?.observedActivityAt, "Explicit alias owner must not credit its competitor")
    let unknown = DetectedHarnessActivity(
      sessionID: "unknown", harness: alias.harness, workingDirectory: checkoutPath, activityAt: evaluatedAt,
      verifiedCheckout: verifiedCheckout(path: checkoutPath, branch: alias.branch, activityAt: evaluatedAt))
    let ambiguous = reconciler.merge(
      items: before, discoveries: [], harnessActivity: [unknown], workspaces: grants, evaluatedAt: evaluatedAt)
    XCTAssertTrue(ambiguous.allSatisfy { $0.observedActivityAt == nil }, "Canonical and restored alias owners must remain ambiguous")
    for inert in [unselected, escaped] {
      XCTAssertFalse(reconciler.claimMatches(inert, discovery: discovery, workspaces: grants))
      let activity = DetectedHarnessActivity(
        sessionID: inert.sessionID, harness: inert.harness, workingDirectory: checkoutPath, activityAt: evaluatedAt,
        verifiedCheckout: verifiedCheckout(path: checkoutPath, branch: inert.branch, activityAt: evaluatedAt))
      XCTAssertNil(
        reconciler.merge(
          items: [inert], discoveries: [discovery], harnessActivity: [activity], workspaces: grants, evaluatedAt: evaluatedAt
        ).first?.observedActivityAt, "Unselected or escaping aliases must remain inert")
    }
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).list(), before,
      "Inferred recovery must preserve durable IDs and leases")
    XCTAssertTrue(recovered.allSatisfy { $0.heartbeatAt == lease })
  }

  func testRestoredSelectedAliasMatchesEveryModelClaimConsumer() async throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let root = fixture.url.appendingPathComponent("root")
    let repository = root.appendingPathComponent("repo")
    let nested = root.appendingPathComponent("linked")
    let checkout = nested.appendingPathComponent("checkout")
    let alias = fixture.url.appendingPathComponent("selected-alias")
    for path in [repository, checkout] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let lease = Date(timeIntervalSince1970: 1_000)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ lease }), databaseURL: fixture.url.appendingPathComponent("logbook.sqlite3"))
    let workspace = try store.addWorkspace(path: alias.path)
    let nestedWorkspace = try store.addWorkspace(path: nested.path)
    try FileManager.default.removeItem(at: alias)
    let claim = try registerWork(in: store, repositoryPath: alias.appendingPathComponent("repo").path)
    XCTAssertEqual(claim.repositoryPath, alias.appendingPathComponent("repo").path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: canonicalPath(repository), repositoryName: "repo", branch: claim.branch,
      worktreePath: canonicalPath(checkout), lastCommitSubject: "Work")
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ lease }), store: store, discovery: StubDiscovery(items: [discovery]),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertTrue(model.unclaimedDiscoveries.isEmpty, "Unclaimed route must match restored selected alias")
    XCTAssertEqual(model.workCount(in: workspace), 1, "Workspace count route must not double-count restored alias")
    XCTAssertEqual(model.allWorkspaceWorkCount, 1, "All-workspace route must not double-count restored alias")
    model.selectedWorkspaceID = nestedWorkspace.id
    XCTAssertEqual(model.workspaceFilteredItems.map(\.id), [claim.id], "Nested claim selection route requires resolved alias matching")
    XCTAssertEqual(model.visibleItems.map(\.id), [claim.id])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    XCTAssertEqual(model.currentCount, 1)
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).item(id: claim.id), claim,
      "Model matching must preserve durable ID and lease")
  }

  func testWorkspaceCountIncludesClaimsMatchedThroughAnInRootWorktree() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selectedRoot = directory.appendingPathComponent("selected", isDirectory: true)
    let worktree = selectedRoot.appendingPathComponent("worktree", isDirectory: true)
    let centralRepository = directory.appendingPathComponent("central", isDirectory: true)
    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: centralRepository, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: selectedRoot.path)
    _ = try registerWork(in: store, sessionID: "first", repositoryPath: centralRepository.path, branch: "feature")
    _ = try registerWork(in: store, sessionID: "second", repositoryPath: centralRepository.path, branch: "feature")
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: centralRepository.path, repositoryName: "central", branch: "feature",
      worktreePath: worktree.path, lastCommitSubject: "Work")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: [discovery]),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id

    XCTAssertEqual(model.visibleItems.count, 2)
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    XCTAssertEqual(model.workCount(in: workspace), 2)
    XCTAssertEqual(model.allWorkspaceWorkCount, 2)
  }

  func testScanDiagnosticsAreVisibleAsIncompleteInventory() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: DiagnosticDiscovery(),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.discoveryDiagnostics, ["Git inspection failed in a repository"])
    XCTAssertEqual(model.sidebarScanStatus.title, "Scan incomplete")
    XCTAssertEqual(model.sidebarScanStatus.help, "Git inspection failed in a repository")
    XCTAssertNil(model.workspaces.first?.lastScannedAt, "A partial scan must not replace the last successful scan time")
  }

  func testHarnessOnlyDiagnosticKeepsTheScanIncomplete() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: DiagnosticHarnessDiscovery())
    await model.refresh()
    XCTAssertEqual(model.discoveryDiagnostics, ["Harness metadata unavailable"])
    XCTAssertEqual(model.sidebarScanStatus, .incomplete(["Harness metadata unavailable"]))
    XCTAssertNil(model.workspaces.first?.lastScannedAt)
  }

  func testDiagnosticPartialScansRetainTheEarlierSuccessfulTimestampWhilePublishingNewInventory() async throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: fixture.url.appendingPathComponent("logbook.sqlite3"))
    let workspace = try store.addWorkspace(path: fixture.url.path)
    let repository = fixture.url.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    let discovery = ScanRetentionDiscovery(clock: clock, workspaceID: workspace.id, repositoryPath: repository.path)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery, harnessActivityDiscovery: discovery)
    await model.refresh()
    let successfulAt = try XCTUnwrap(model.workspaces.first?.lastScannedAt)
    XCTAssertEqual(successfulAt, clock())
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    for (phase, diagnostic) in [(2_000, "Git partial inventory"), (3_000, "Harness partial inventory")] {
      clock.set(Date(timeIntervalSince1970: Double(phase)))
      await model.rescan()
      XCTAssertEqual(model.discoveredWork.map(\.branch), ["phase/\(phase)"], "New partial inventory must publish")
      XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["phase/\(phase)"])
      XCTAssertEqual(model.discoveryDiagnostics, [diagnostic])
      XCTAssertEqual(model.sidebarScanStatus, .incomplete([diagnostic]))
      XCTAssertEqual(model.workspaces.first?.lastScannedAt, successfulAt, "Partial scan must retain earlier nonnil model timestamp")
      XCTAssertEqual(
        try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces().first?.lastScannedAt, successfulAt,
        "Partial scan must retain earlier nonnil durable timestamp")
    }
  }

  func testPublishedScanInvalidatesWhenAnotherStoreAddsWorkspaceOrAlias() async throws {
    for addAlias in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      let root = directory.appendingPathComponent("root", isDirectory: true)
      let second = directory.appendingPathComponent("second", isDirectory: true)
      let alias = directory.appendingPathComponent("alias")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
      let firstWorkspace = try store.addWorkspace(path: root.path)
      let discovery = WorkspaceIdentityDiscovery()
      let clock = TestDateProvider(Date(timeIntervalSince1970: 2_000_000_000))
      let model = LogbookModel(
        runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
        harnessActivityDiscovery: StubHarnessActivityDiscovery())
      await model.refresh()
      XCTAssertEqual(model.sidebarScanStatus, .ready)
      XCTAssertEqual(model.discoveredWork.map(\.branch), ["root"])
      let otherStore = LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL)
      if addAlias {
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        _ = try otherStore.addWorkspace(path: alias.path)
      } else {
        _ = try otherStore.addWorkspace(path: second.path)
      }
      await model.refresh()
      XCTAssertEqual(discovery.roots.count, 2)
      XCTAssertEqual(model.sidebarScanStatus, .ready)
      if addAlias {
        XCTAssertEqual(model.workspaces.first?.id, firstWorkspace.id)
        XCTAssertEqual(model.workspaces.first?.aliases, [alias.path])
        XCTAssertEqual(model.discoveredWork.map(\.branch), ["alias"])
      } else {
        XCTAssertEqual(Set(model.discoveredWork.map(\.workspaceID)).count, 2)
      }
    }
  }

  func testSelectedDiscoveryRequiresResolvedContainmentAndAllowsSelectedAlias() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root", isDirectory: true)
    let outside = directory.appendingPathComponent("outside", isDirectory: true)
    let escaped = root.appendingPathComponent("escaped")
    let selectedAlias = directory.appendingPathComponent("selected-alias")
    let unselectedAlias = directory.appendingPathComponent("unselected-alias")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("from-alias"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inside"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("unselected"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: escaped, withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: root)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: root)
    let workspace = try store.addWorkspace(path: root.path)
    _ = try store.addWorkspace(path: selectedAlias.path)
    let discoveries = [
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: escaped.path, repositoryName: "escaped", branch: "escape", lastCommitSubject: "External"),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("inside").path, repositoryName: "inside", branch: "inside",
        lastCommitSubject: "Internal"),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: selectedAlias.appendingPathComponent("from-alias").path, repositoryName: "from-alias",
        branch: "alias", lastCommitSubject: "Selected alias"),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: unselectedAlias.appendingPathComponent("unselected").path, repositoryName: "unselected",
        branch: "unselected", lastCommitSubject: "Unselected alias"),
    ]
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    model.selectedWorkspaceID = workspace.id
    XCTAssertEqual(Set(model.workspaceFilteredDiscoveries.map(\.branch)), ["inside", "alias"])
    XCTAssertEqual(Set(model.visibleDiscoveries.map(\.branch)), ["inside", "alias"])
    XCTAssertEqual(model.unclaimedCount, 2)
    XCTAssertEqual(model.workCount(in: try XCTUnwrap(model.workspaces.first)), 2)
    XCTAssertEqual(model.allWorkspaceWorkCount, 4)
    XCTAssertEqual(model.workspaces.first?.aliases, [selectedAlias.path])
  }

  func testSidebarScanStatusTitlesAndHelpCoverEveryState() {
    let cases: [(SidebarScanStatus, String, String)] = [
      (.unconfigured, "Add a workspace", "Add a workspace to discover local branches and worktrees"), (.ready, "Ready", "Logbook is ready"),
      (.scanning, "Scanning…", "Scanning configured workspaces and recent harness activity"),
      (.incomplete(["Git failed", "Harness unavailable"]), "Scan incomplete", "Git failed\nHarness unavailable"),
      (.activityLimited(["Date unavailable"]), "Activity limited", "Date unavailable"),
      (.storageError("Database unavailable"), "Storage error", "Database unavailable"),
    ]
    for (status, title, help) in cases {
      XCTAssertEqual(status.title, title)
      XCTAssertEqual(status.help, help)
    }
  }

  func testInitialLaunchWithoutWorkspacesDoesNotReportReadyOrScanHarnessStores() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let discovery = CountingDiscovery(items: [])
    let harness = CountingHarnessActivityDiscovery()
    let model = LogbookModel(runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: harness)
    await model.refresh()
    await model.rescan()
    XCTAssertEqual(model.sidebarScanStatus, .unconfigured)
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertEqual(discovery.count, 0)
    XCTAssertEqual(harness.count, 0)
  }

  func testRemovingLastWorkspaceClearsDiscoveryAndShowsUnconfiguredStatus() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    try store.writeFixtureConfiguration()
    let discovery = CountingDiscovery(items: [
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: directory.path, repositoryName: "repo", branch: "main", lastCommitSubject: "Work")
    ])
    let harness = CountingHarnessActivityDiscovery()
    let model = LogbookModel(runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: harness)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    XCTAssertEqual(model.discoveredWork.count, 1)
    model.removeWorkspace(workspace)
    try await waitUntil { model.workspaces.isEmpty && model.lastDiscoveryAt == nil }
    XCTAssertEqual(model.sidebarScanStatus, .unconfigured)
    XCTAssertTrue(model.discoveredWork.isEmpty)
    XCTAssertTrue(model.detectedHarnessActivity.isEmpty)
    XCTAssertEqual(discovery.count, 1)
    XCTAssertEqual(harness.count, 1)
  }

  func testRemovingLastWorkspaceDuringScanDoesNotRestoreItsResults() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    try store.writeFixtureConfiguration()
    let discovery = PausedDiscovery(
      item: DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: directory.path, repositoryName: "repo", branch: "main", lastCommitSubject: "Work"))
    defer { discovery.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    let refresh = Task { await model.refresh() }
    try await waitUntil { model.isDiscovering }
    model.removeWorkspace(workspace)
    try await waitUntil { model.workspaces.isEmpty }
    discovery.resume.signal()
    await refresh.value
    XCTAssertEqual(model.sidebarScanStatus, .unconfigured)
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertTrue(model.discoveredWork.isEmpty)
    XCTAssertTrue(model.detectedHarnessActivity.isEmpty)
  }

  func testRefreshClearsPriorInventoryWhenAnotherWriterRemovesTheLastWorkspace() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store,
      discovery: StubDiscovery(items: [
        DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: directory.path, repositoryName: "repo", branch: "main", lastCommitSubject: "Work")
      ]), harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.discoveredWork.count, 1)
    try store.removeWorkspace(id: workspace.id)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .unconfigured)
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertTrue(model.discoveredWork.isEmpty)
  }

  func testSearchMatchesClaimsAndDiscoveryMetadataAcrossTerms() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = fixture.model

    model.searchText = "resume CODEX"
    XCTAssertEqual(model.visibleItems.map(\.id), [fixture.fresh.id])
    XCTAssertTrue(model.visibleDiscoveries.isEmpty)
    XCTAssertTrue(model.isSearching)

    model.searchText = "outside dirty"
    XCTAssertTrue(model.visibleItems.isEmpty)
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["feature/unclaimed-b"])

    model.searchText = "pull request passing"
    XCTAssertEqual(model.visibleItems.map(\.id), [fixture.fresh.id])

    model.searchText = "   "
    XCTAssertFalse(model.isSearching)
  }

  func testRepositoryInventoriesJoinClaimsToDiscoveredRepositories() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let inventories = fixture.model.repositoryInventories

    XCTAssertEqual(inventories.count, 4)
    let active = try XCTUnwrap(inventories.first { $0.name == "active-repo" })
    XCTAssertEqual(active.claims.map(\.id), [fixture.fresh.id])
    XCTAssertTrue(active.discoveries.isEmpty)
    XCTAssertTrue(inventories.contains { $0.name == "unclaimed-a" && $0.claims.isEmpty })
    XCTAssertTrue(inventories.contains { $0.name == "stale-repo" && $0.discoveries.isEmpty })
  }

  func testRepositoryDefaultOrderUsesObservedActivityInsteadOfMetadataEdit() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let editingStore = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixture.now.addingTimeInterval(100) }), databaseURL: fixture.store.databaseURL)
    _ = try editingStore.update(id: fixture.stale.id, summary: "Edited description", heartbeatPolicy: .preserve)
    await fixture.model.refresh()
    let inventories = fixture.model.repositoryInventories
    XCTAssertEqual(inventories.first?.name, "active-repo")
    let stale = try XCTUnwrap(inventories.first { $0.name == "stale-repo" })
    let active = try XCTUnwrap(inventories.first { $0.name == "active-repo" })
    XCTAssertGreaterThan(stale.claims[0].updatedAt, active.claims[0].updatedAt)
    XCTAssertLessThan(stale.claims[0].lastActivityAt, active.claims[0].lastActivityAt)
  }

  func testDiscoveryOnlyRepositoryOrderUsesEachObservedActivityMaximum() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 5_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let names = ["oldest", "middle", "newest", "recent"]
    for name in names {
      try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let discoveries = names.enumerated().map { index, name in
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent(name).path, repositoryName: name,
        branch: "feature/\(name)", lastCommitSubject: "Work", lastCommitAt: Date(timeIntervalSince1970: Double(index + 1) * 1_000))
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.repositoryInventories.map(\.name), ["recent", "newest", "middle", "oldest"])
  }

  func testModelRepositoryActivitySortBoundsEachUnclaimedDateAtInjectedTime() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 200)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    for name in ["alternate", "baseline", "invalid"] {
      try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    for invalid in [
      Date(timeIntervalSince1970: 201), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -.infinity),
      Date(timeIntervalSince1970: .nan),
    ] {
      for commitIsInvalid in [false, true] {
        let discoveries = [
          DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("alternate").path, repositoryName: "alternate",
            branch: "feature", lastCommitSubject: "Work", lastCommitAt: commitIsInvalid ? invalid : Date(timeIntervalSince1970: 150),
            workingTreeActivityAt: commitIsInvalid ? Date(timeIntervalSince1970: 150) : invalid),
          DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("baseline").path, repositoryName: "baseline",
            branch: "feature", lastCommitSubject: "Work", lastCommitAt: Date(timeIntervalSince1970: 100)),
          DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("invalid").path, repositoryName: "invalid",
            branch: "feature", lastCommitSubject: "Work", lastCommitAt: invalid, workingTreeActivityAt: invalid),
        ]
        let model = LogbookModel(
          runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: discoveries),
          harnessActivityDiscovery: StubHarnessActivityDiscovery())
        await model.refresh()
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertEqual(model.unclaimedDiscoveries.count, 3)
        XCTAssertEqual(model.repositoryInventories.map(\.name), ["alternate", "baseline", "invalid"], "model bounded order")
      }
    }
  }

  func testRepositoryOrderUsesMaximumAcrossSeparatedDiscoveries() async throws {
    let evaluatedAt = Date(timeIntervalSince1970: 5_000)
    let (store, directory) = try makeTemporaryStore(now: { evaluatedAt })
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let firstPath = directory.appendingPathComponent("first").path
    let otherPath = directory.appendingPathComponent("other").path
    let discoveries = [
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: firstPath, repositoryName: "first", branch: "feature/old", lastCommitSubject: "Old",
        lastCommitAt: Date(timeIntervalSince1970: 1_000)),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: otherPath, repositoryName: "other", branch: "feature/middle",
        lastCommitSubject: "Middle", lastCommitAt: Date(timeIntervalSince1970: 2_000)),
      DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: firstPath, repositoryName: "first", branch: "feature/new", lastCommitSubject: "New",
        lastCommitAt: Date(timeIntervalSince1970: 3_000)),
    ]
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.repositoryInventories.map(\.name), ["first", "other"])
  }

  func testOlderPreparedStoreSnapshotCannotReplaceNewerPublication() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = fixture.model
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    defer { gate.resume.signal() }
    model.inventoryPrepared = { if $0 == .store { gate.pauseIfArmed() } }
    let refresh = Task { await model.refresh() }
    do {
      try await waitUntil { gate.didEnter }
      _ = try fixture.store.update(id: fixture.fresh.id, status: .completed)
      model.setThemeArchived("Unrelated", archived: true)
      try await waitUntil {
        model.items.first(where: { $0.id == fixture.fresh.id })?.status == .completed && model.archivedThemes.contains("Unrelated")
      }
      gate.resume.signal()
      await refresh.value
    } catch {
      gate.resume.signal()
      refresh.cancel()
      await refresh.value
      await model.cancelActions()
      throw error
    }
    XCTAssertEqual(model.items.map(\.id), try fixture.store.list().map(\.id))
    XCTAssertEqual(model.items.first(where: { $0.id == fixture.fresh.id })?.status, .completed)
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [fixture.stale.id])
    XCTAssertEqual(Set(model.visibleDiscoveries.map(\.branch)), Set(fixture.discoveries.map(\.branch)))
    XCTAssertEqual(model.discoveredWork, fixture.discoveries)
    XCTAssertTrue(model.workspaceFilteredItems.allSatisfy { $0.observedActivityAt == nil && $0.harnessActivityAt == nil })
    XCTAssertEqual(model.allWorkspaceWorkCount, 4)
    XCTAssertEqual(model.workCount(in: fixture.firstRoot), 3)
    XCTAssertEqual(model.workCount(in: fixture.secondRoot), 1)
  }

  func testStorePreparationRetriesWhenScanPublishesNewDiscoveries() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let first = fixture.discoveries[0]
    let second = fixture.discoveries[1]
    let discovery = PausedSecondDiscovery(item: first, secondItem: second, pausedScanNumber: 99)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: fixture.store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    defer { gate.resume.signal() }
    model.inventoryPrepared = { if $0 == .store { gate.pauseIfArmed() } }
    let refresh = Task { await model.refresh() }
    do {
      try await waitUntil { gate.didEnter }
      await model.rescan()
      XCTAssertEqual(model.discoveredWork, [second])
      gate.resume.signal()
      await refresh.value
    } catch {
      gate.resume.signal()
      refresh.cancel()
      await refresh.value
      throw error
    }
    XCTAssertEqual(discovery.count, 2)
    XCTAssertEqual(model.items.map(\.id), try fixture.store.list().map(\.id))
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [fixture.stale.id, fixture.fresh.id])
    XCTAssertEqual(model.discoveredWork, [second])
    XCTAssertEqual(model.visibleDiscoveries, [second])
    XCTAssertEqual(model.workspaceFilteredItems.first(where: { $0.id == fixture.fresh.id })?.observedActivityAt, nil)
    XCTAssertEqual(model.allWorkspaceWorkCount, 3)
    XCTAssertEqual(model.workCount(in: fixture.firstRoot), 3)
    XCTAssertEqual(model.workCount(in: fixture.secondRoot), 0)
  }

  func testScanPreparationRetriesWhenStatusRefreshPublishes() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let model = fixture.model
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    defer { gate.resume.signal() }
    model.inventoryPrepared = { if $0 == .scan { gate.pauseIfArmed() } }
    let scan = Task { await model.rescan() }
    do {
      try await waitUntil { gate.didEnter }
      model.setStatus(.completed, for: fixture.fresh)
      try await waitUntil { model.items.first(where: { $0.id == fixture.fresh.id })?.status == .completed && !model.isRefreshing }
      gate.resume.signal()
      await scan.value
    } catch {
      gate.resume.signal()
      scan.cancel()
      await scan.value
      await model.cancelActions()
      throw error
    }
    XCTAssertEqual(model.items.map(\.id), try fixture.store.list().map(\.id))
    XCTAssertEqual(model.items.first(where: { $0.id == fixture.fresh.id })?.status, .completed)
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [fixture.stale.id])
    XCTAssertEqual(model.discoveredWork, fixture.discoveries)
    XCTAssertTrue(model.workspaceFilteredItems.allSatisfy { $0.observedActivityAt == nil && $0.harnessActivityAt == nil })
    XCTAssertEqual(Set(model.visibleDiscoveries.map(\.branch)), Set(fixture.discoveries.map(\.branch)))
    XCTAssertEqual(model.allWorkspaceWorkCount, 4)
    XCTAssertEqual(model.workCount(in: fixture.firstRoot), 3)
    XCTAssertEqual(model.workCount(in: fixture.secondRoot), 1)
  }

  func testGrantChangeAfterScanPreparationRequiresAnotherDiscoveryScan() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("repo"), withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: root.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let discovery = WorkspaceIdentityDiscovery()
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    defer { gate.resume.signal() }
    model.inventoryPrepared = { if $0 == .scan { gate.pauseIfArmed() } }
    let scan = Task { await model.rescan() }
    do {
      try await waitUntil { gate.didEnter }
      try store.changeFixtureRoot(to: alias)
      model.loadConfigurationAgain()
      try await waitUntil { model.workspaces.first?.aliases.contains(alias.path) == true }
      XCTAssertEqual(model.visibleDiscoveries, [])
      XCTAssertEqual(model.allWorkspaceWorkCount, 0)
      XCTAssertEqual(model.workCount(in: workspace), 0)
      gate.resume.signal()
      await scan.value
    } catch {
      gate.resume.signal()
      scan.cancel()
      await scan.value
      await model.cancelActions()
      throw error
    }
    XCTAssertEqual(discovery.roots.count, 3)
    XCTAssertEqual(discovery.roots.last?.first?.aliases, [alias.path])
    XCTAssertEqual(model.items, [])
    XCTAssertEqual(model.workspaceFilteredItems, [])
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["alias"])
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["alias"])
    XCTAssertEqual(model.allWorkspaceWorkCount, 1)
    XCTAssertEqual(model.workCount(in: workspace), 1)
  }

  func testFailedReorderRecoveryInvalidatesInventoryForChangedGrants() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try fixture.store.writeFixtureConfiguration()
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    defer { gate.resume.signal() }
    let failOnce = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: fixture.store.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
        guard failOnce.wait(timeout: .now()) == .success else { return }
        gate.pauseIfArmed()
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil), SQLITE_OK)
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ fixture.now }), store: store, discovery: StubDiscovery(items: fixture.discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    gate.arm()
    failOnce.signal()
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    do {
      try await waitUntil { gate.didEnter }
      try fixture.store.removeWorkspace(id: fixture.firstRoot.id)
      _ = try fixture.store.update(id: fixture.fresh.id, status: .completed)
      gate.resume.signal()
      try await waitUntil { model.workspaces.map(\.id) == [fixture.secondRoot.id] }
    } catch {
      gate.resume.signal()
      await model.cancelActions()
      throw error
    }
    XCTAssertTrue(model.refusedChange?.contains("readonly") == true, model.refusedChange ?? "")
    XCTAssertEqual(model.items.map(\.id), try fixture.store.list().map(\.id))
    XCTAssertEqual(model.items.first(where: { $0.id == fixture.fresh.id })?.status, .completed)
    XCTAssertEqual(model.discoveredWork, fixture.discoveries, "Retain raw scan without publishing incompatible derived state")
    XCTAssertEqual(model.visibleDiscoveries, [])
    XCTAssertEqual(Set(model.visibleItems.map(\.id)), [fixture.stale.id])
    XCTAssertTrue(model.workspaceFilteredItems.allSatisfy { $0.observedActivityAt == nil && $0.harnessActivityAt == nil })
    XCTAssertEqual(model.allWorkspaceWorkCount, 1)
    XCTAssertEqual(model.workCount(in: fixture.firstRoot), 0)
    XCTAssertEqual(model.workCount(in: fixture.secondRoot), 0)
  }

  func testRefreshDebouncesDiscoveryUntilAFullMinutePasses() async throws {
    let fixture = try await makeFixture(refresh: false)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let clock = TestDateProvider(fixture.now)
    let discovery = CountingDiscovery(items: fixture.discoveries)
    let harnessActivityDiscovery = CountingHarnessActivityDiscovery()
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: fixture.store, discovery: discovery,
      harnessActivityDiscovery: harnessActivityDiscovery)

    let completion = fixture.now.addingTimeInterval(120)
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    defer { gate.resume.signal() }
    model.inventoryPrepared = { if $0 == .scan { gate.pauseIfArmed() } }
    let refresh = Task { await model.refresh() }
    do {
      try await waitUntil { gate.didEnter }
      clock.set(completion)
      gate.resume.signal()
      await refresh.value
    } catch {
      gate.resume.signal()
      refresh.cancel()
      await refresh.value
      throw error
    }
    XCTAssertEqual(try fixture.store.listWorkspaces().map(\.lastScannedAt), [fixture.now, fixture.now])
    XCTAssertEqual(model.lastDiscoveryAt, completion)
    clock.set(completion.addingTimeInterval(59))
    await model.refresh()
    XCTAssertEqual(discovery.count, 1)
    XCTAssertEqual(harnessActivityDiscovery.count, 1)
    clock.set(completion.addingTimeInterval(60))
    await model.refresh()
    XCTAssertEqual(discovery.count, 2)
    XCTAssertEqual(harnessActivityDiscovery.count, 2)
  }

  func testWorkspaceMutationsPersistAndCleanSelection() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try fixture.store.writeFixtureConfiguration()
    let model = fixture.model
    let third = fixture.directory.appendingPathComponent("third", isDirectory: true)
    try FileManager.default.createDirectory(at: third.appendingPathComponent("repo/.git"), withIntermediateDirectories: true)

    model.addWorkspaces([third])
    try await waitUntil { model.workspaces.count == 3 }
    let added = try XCTUnwrap(model.workspaces.first { $0.path == third.path })
    XCTAssertEqual(added.repositories, [added.path + "/repo"])
    model.selectedWorkspaceID = added.id
    model.removeSelectedWorkspace()
    try await waitUntil { model.workspaces.count == 2 }
    XCTAssertNil(model.selectedWorkspaceID)
    XCTAssertFalse(try fixture.store.listWorkspaces().contains { $0.id == added.id })

    XCTAssertTrue(model.moveWorkspace(id: fixture.secondRoot.id, onto: fixture.firstRoot.id))
    try await waitUntil { (try? fixture.store.listWorkspaces().first?.id) == fixture.secondRoot.id }
    XCTAssertEqual(model.workspaces.map(\.id), [fixture.secondRoot.id, fixture.firstRoot.id])
    XCTAssertFalse(model.moveWorkspace(id: "missing", onto: fixture.firstRoot.id))
    XCTAssertFalse(model.moveWorkspace(id: fixture.firstRoot.id, onto: fixture.firstRoot.id))
  }

  func testAddingAFolderDoesNotHoldTheConfigurationFileWhileItLooksForRepositories() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let folders = ["added", "other"].map { directory.appendingPathComponent($0) }
    for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
    let configuration = store.fixtureConfiguration
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: StubHarnessActivityDiscovery(),
      configuration: configuration,
      findRepositories: { _ in
        gate.pauseIfArmed()
        return ["repo"]
      })
    model.addWorkspaces([folders[0]])
    do {
      try await waitUntil { gate.didEnter }
      let isEdited = expectation(description: "The file can be changed during the search")
      let edit = Task.detached {
        _ = try configuration.edit(.addWorkspace(.init(name: "other", root: folders[1].path)), of: nil, for: store)
        isEdited.fulfill()
      }
      // Shorter than the gate holds, so the change cannot pass by waiting for the search to end.
      await fulfillment(of: [isEdited], timeout: 3)
      gate.resume.signal()
      try await edit.value
      try await waitUntil { model.workspaces.count == 2 }
      let saved = try XCTUnwrap(try configuration.read()).configuration.workspaces
      XCTAssertEqual(saved.map(\.name), ["other", "added"])
      XCTAssertEqual(saved.last?.repositories.map(\.name), ["repo"])
      await model.cancelActions()
    } catch {
      gate.resume.signal()
      await model.cancelActions()
      throw error
    }
  }

  func testAddingAliasToSameWorkspaceIDInvalidatesInFlightDiscovery() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "PrePersistenceAliasChange")
    defer { fixture.clean() }
    let directory = fixture.directory
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let root = directory.appendingPathComponent("root", isDirectory: true)
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: root.path)
    try store.markWorkspaceScanned(id: workspace.id, at: Date(timeIntervalSince1970: 1_000))
    let previousScan = try XCTUnwrap(store.listWorkspaces().first?.lastScannedAt)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let discovery = AliasChangeDiscovery(
      workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path, pauseReplacement: true)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000) }), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    let scan = Task { await model.refresh() }
    do {
      try await waitUntil { discovery.roots.count == 1 }
      try store.changeFixtureRoot(to: alias)
      model.loadConfigurationAgain()
      try await waitUntil { model.workspaces.first?.aliases.contains(alias.path) == true }
      discovery.resume.signal()
      try await waitUntil { discovery.roots.count == 2 }
      XCTAssertEqual(
        try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces().first?.lastScannedAt, previousScan,
        "Pre-persistence alias guard must retain the previous durable scan date while replacement discovery is held")
      discovery.resume.signal()
    } catch {
      scan.cancel()
      discovery.resume.signal()
      discovery.resume.signal()
      await scan.value
      throw error
    }
    await scan.value

    XCTAssertEqual(model.workspaces.map(\.id), [workspace.id])
    XCTAssertEqual(discovery.roots.count, 2)
    XCTAssertTrue(try XCTUnwrap(discovery.roots.dropFirst().first?.first).aliases.contains(alias.path))
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/new"])
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces().first?.lastScannedAt,
      Date(timeIntervalSince1970: 2_000))
  }

  func testReloadCancellationReachesHeldSecondScanAndJoinsWithoutLatePublication() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let discovery = HeldDiagnosticDiscovery()
    defer { discovery.gate.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let priorDate = try XCTUnwrap(model.lastDiscoveryAt)
    let priorPersisted = try XCTUnwrap(store.listWorkspaces().first?.lastScannedAt)
    clock.set(Date(timeIntervalSince1970: 2_000))
    model.reloadScan()
    try await waitUntil { discovery.gate.didEnter }
    var joined = false
    let cleanup = Task {
      await model.cancelActions();
      joined = true
    }
    try await waitUntil { discovery.gate.wasCancelled || joined }
    XCTAssertTrue(discovery.gate.wasCancelled, "Cancellation must reach the held reload worker")
    XCTAssertFalse(joined, "The action join must wait for the held worker to be released")
    discovery.gate.resume.signal()
    await cleanup.value
    try await waitUntil { !model.isDiscovering }
    XCTAssertEqual(discovery.count, 2)
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["old"])
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["old"])
    XCTAssertEqual(model.lastDiscoveryAt, priorDate)
    XCTAssertEqual(try store.listWorkspaces().first?.lastScannedAt, priorPersisted)
    XCTAssertNil(model.errorMessage)
  }

  func testConfiguredUnscannedDiagnosticsProjectOnlySyntheticRetryIssue() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let discovery = HeldDiagnosticDiscovery(holdScan: 1)
    defer { discovery.gate.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    let refresh = Task { await model.refresh() }
    try await waitUntil { discovery.gate.didEnter }
    let retry = ScanDiagnostic(message: "No completed scan for the current workspaces; reload to retry.")
    XCTAssertEqual(model.currentScanIssues, [retry])
    refresh.cancel()
    discovery.gate.resume.signal()
    await refresh.value
    XCTAssertEqual(model.currentScanIssues, [retry])
    XCTAssertEqual(model.sidebarScanStatus, .incomplete([retry.message]))
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertNil(model.errorMessage)
  }

  func testChangedRootOrAliasDiagnosticsWithholdOldLocationsDuringCancelledReplacement() async throws {
    for aliasChange in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      let root = directory.appendingPathComponent("root")
      let selected = directory.appendingPathComponent("selected")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      _ = try store.addWorkspace(path: root.path)
      let old = ScanDiagnostic(
        message: "Identifiable old issue", kind: .activity, scope: .repository(root.appendingPathComponent("old-repo").path))
      let discovery = HeldDiagnosticDiscovery(issues: [old])
      defer { discovery.gate.resume.signal() }
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
      await model.refresh()
      XCTAssertEqual(model.currentScanIssues, [old])
      if aliasChange {
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: root)
      } else {
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
      }
      _ = try store.addWorkspace(path: selected.path)
      let refresh = Task { await model.refresh() }
      try await waitUntil { discovery.gate.didEnter }
      let retry = ScanDiagnostic(message: "No completed scan for the current workspaces; reload to retry.")
      XCTAssertEqual(model.currentScanIssues, [retry])
      XCTAssertEqual(ScanDiagnosticGroup.groups(issues: model.currentScanIssues, workspaces: model.workspaces).map(\.path), [nil])
      refresh.cancel()
      discovery.gate.resume.signal()
      await refresh.value
      XCTAssertEqual(model.discoveryIssues, [old], "Raw prior scan remains retained")
      XCTAssertEqual(model.currentScanIssues, [retry])
      XCTAssertEqual(model.sidebarScanStatus, .incomplete([retry.message]))
      XCTAssertTrue(model.visibleDiscoveries.isEmpty)
      XCTAssertNil(model.errorMessage)
    }
  }

  func testCancellingRefreshPropagatesToDetachedScanAndResetsBusyState() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let discovery = CancellationProbeDiscovery()
    let harness = CountingHarnessActivityDiscovery()
    let model = LogbookModel(runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: harness)
    let refresh = Task { await model.refresh() }
    try await waitUntil { discovery.didEnter }
    refresh.cancel()
    await refresh.value
    XCTAssertTrue(discovery.wasCancelled)
    XCTAssertEqual(harness.count, 0)
    XCTAssertFalse(model.isDiscovering)
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertEqual(model.sidebarScanStatus.title, "Scan incomplete")
    XCTAssertTrue(model.sidebarScanStatus.help.contains("No completed scan"))
  }

  func testCancelledRootChangeNeitherRetriesNorPublishesScan() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let second = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    let workspace = try store.addWorkspace(path: root.path)
    try store.writeFixtureConfiguration()
    let discovery = AliasChangeDiscovery(workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    let refresh = Task { await model.refresh() }
    defer { discovery.resume.signal() }
    try await waitUntil { discovery.roots.count == 1 }
    model.addWorkspaces([second])
    try await waitUntil { Set(model.workspaces.map(\.path)) == Set([root.path, second.path]) }
    XCTAssertEqual(Set(model.workspaces.map(\.path)), Set([root.path, second.path]))
    XCTAssertEqual(discovery.roots.first?.map(\.path), [root.path])
    refresh.cancel()
    discovery.resume.signal()
    await refresh.value
    XCTAssertEqual(discovery.roots.count, 1)
    XCTAssertTrue(model.discoveredWork.isEmpty)
    XCTAssertNil(model.lastDiscoveryAt)
    XCTAssertFalse(model.isDiscovering)
  }

  func testCancellingAfterWorkerSuccessPreventsPublicationAndRetry() async throws {
    for changesAlias in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      let root = directory.appendingPathComponent("root", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: root.appendingPathComponent("repo"), withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: root.appendingPathComponent("owned-checkout"), withIntermediateDirectories: true)
      let workspace = try store.addWorkspace(path: root.path)
      let old = DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature/old",
        lastCommitSubject: "Work")
      let claim = try registerWork(
        in: store, repositoryPath: old.repositoryPath, branch: old.branch, worktreePath: root.appendingPathComponent("owned-checkout").path)
      let new = DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature/new",
        lastCommitSubject: "Work")
      let discovery = PausedSecondDiscovery(item: old, secondItem: new)
      let activityAt = Date(timeIntervalSince1970: 2_000_000_000)
      let activity = DetectedHarnessActivity(
        sessionID: claim.sessionID, harness: claim.harness, workingDirectory: root.appendingPathComponent("owned-checkout").path,
        branch: claim.branch, activityAt: activityAt,
        verifiedCheckout: verifiedCheckout(
          path: root.appendingPathComponent("owned-checkout").path, branch: claim.branch, activityAt: activityAt))
      let model = LogbookModel(
        runtime: fixtureRuntime.replacingNow({ activityAt.addingTimeInterval(60) }), store: store, discovery: discovery,
        harnessActivityDiscovery: StubHarnessActivityDiscovery(activities: [activity]))
      await model.refresh()
      let previousScan = try XCTUnwrap(model.lastDiscoveryAt)
      XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/old"])
      XCTAssertEqual(model.items.map(\.id), [claim.id])
      XCTAssertEqual(model.workspaceFilteredItems.first?.observedActivityAt, activityAt)
      XCTAssertEqual(model.unclaimedCount, 1)
      model.beforeScanPublication = { if discovery.count == 2 { withUnsafeCurrentTask { $0?.cancel() } } }
      let scan = Task { await model.rescan() }
      do {
        try await waitUntil { discovery.count == 2 }
        if changesAlias {
          let alias = directory.appendingPathComponent("alias")
          try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
          _ = try store.addWorkspace(path: alias.path)
          await model.refresh()
          XCTAssertTrue(model.workspaces.first?.aliases.contains(alias.path) == true)
        } else {
          let secondRoot = directory.appendingPathComponent("second-root")
          try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
          _ = try store.addWorkspace(path: secondRoot.path)
          await model.refresh()
          XCTAssertEqual(model.workspaces.count, 2)
        }
        discovery.resume.signal()
      } catch {
        scan.cancel()
        discovery.resume.signal()
        await scan.value
        throw error
      }
      await scan.value
      XCTAssertEqual(discovery.count, 2)
      XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/old"])
      XCTAssertEqual(model.items.map(\.id), [claim.id])
      XCTAssertEqual(model.detectedHarnessActivity.map(\.sessionID), [claim.sessionID])
      XCTAssertTrue(model.workspaceFilteredDiscoveries.isEmpty)
      XCTAssertTrue(model.visibleDiscoveries.isEmpty)
      XCTAssertNil(model.workspaceFilteredItems.first?.observedActivityAt)
      XCTAssertEqual(model.unclaimedCount, 0)
      XCTAssertEqual(model.currentCount, 1)
      XCTAssertEqual(model.workCount(in: workspace), 1)
      XCTAssertEqual(try store.item(id: claim.id).branch, "feature/old")
      XCTAssertEqual(model.lastDiscoveryAt, previousScan)
      XCTAssertFalse(model.isDiscovering)
      XCTAssertEqual(try store.listWorkspaces().first?.id, workspace.id)
      XCTAssertEqual(model.sidebarScanStatus.title, "Scan incomplete")
      XCTAssertTrue(model.sidebarScanStatus.help.contains("No completed scan"))
    }
  }

  func testCancellationAfterSuccessfulUnchangedScanRetainsReadyStatus() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let old = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("repo").path, repositoryName: "repo",
      branch: "feature/old", lastCommitSubject: "Work")
    let newer = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: old.repositoryPath, repositoryName: "repo", branch: "feature/new",
      lastCommitSubject: "Second scan")
    try FileManager.default.createDirectory(atPath: old.repositoryPath, withIntermediateDirectories: true)
    let discovery = PausedSecondDiscovery(item: old, secondItem: newer, secondDiagnostics: ["Second scan diagnostic"])
    defer { discovery.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    let previousScan = try XCTUnwrap(model.lastDiscoveryAt)
    let previousPersistedScan = try XCTUnwrap(store.listWorkspaces().first?.lastScannedAt)
    clock.set(Date(timeIntervalSince1970: 2_000))
    model.beforeScanPublication = { withUnsafeCurrentTask { $0?.cancel() } }
    let scan = Task { await model.rescan() }
    try await waitUntil { discovery.count == 2 }
    discovery.resume.signal()
    await scan.value
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/old"])
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["feature/old"])
    XCTAssertEqual(model.unclaimedCount, 1)
    XCTAssertEqual(model.currentCount, 1)
    XCTAssertEqual(model.workCount(in: workspace), 1)
    XCTAssertTrue(model.discoveryDiagnostics.isEmpty)
    XCTAssertEqual(model.lastDiscoveryAt, previousScan)
    XCTAssertEqual(model.workspaces.first?.lastScannedAt, previousPersistedScan)
    XCTAssertEqual(try store.listWorkspaces().first?.lastScannedAt, previousPersistedScan)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
  }

  func testCancellationDuringTimestampPersistenceRetainsPublishedScanAndDoesNotRetry() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (seed, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try seed.addWorkspace(path: directory.path)
    let first = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("repo").path, repositoryName: "repo",
      branch: "feature/first", lastCommitSubject: "First")
    let second = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: first.repositoryPath, repositoryName: "repo", branch: "feature/second",
      lastCommitSubject: "Second")
    let discovery = PausedSecondDiscovery(item: first, secondItem: second)
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    defer {
      gate.resume.signal()
      discovery.resume.signal()
    }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 9_000) }), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in gate.pauseIfArmed() }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let publishedAt = try XCTUnwrap(model.lastDiscoveryAt)
    let persistedAt = try XCTUnwrap(model.workspaces.first?.lastScannedAt)
    XCTAssertEqual(persistedAt, Date(timeIntervalSince1970: 1_000))
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces().first?.lastScannedAt, persistedAt)
    clock.set(Date(timeIntervalSince1970: 2_000))
    gate.arm()
    let scan = Task { await model.rescan() }
    do {
      try await waitUntil { discovery.count == 2 }
      discovery.resume.signal()
      try await waitUntil { gate.didEnter }
      scan.cancel()
      gate.resume.signal()
    } catch {
      scan.cancel()
      discovery.resume.signal()
      gate.resume.signal()
      await scan.value
      throw error
    }
    await scan.value
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces().first?.lastScannedAt, persistedAt,
      "Joined cancellation must roll back durable timestamps")
    XCTAssertEqual(discovery.count, 2)
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/first"])
    XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["feature/first"])
    XCTAssertEqual(model.lastDiscoveryAt, publishedAt)
    XCTAssertEqual(model.workspaces.first?.lastScannedAt, persistedAt)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
  }

  func testGrantChangeDuringTimestampPersistenceRetriesBeforePublishing() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (seed, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let workspace = try seed.addWorkspace(path: root.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let discovery = PausedSecondDiscovery(
      item: DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature",
        lastCommitSubject: "Work"), pausedScanNumber: 3)
    defer { discovery.resume.signal() }
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    defer { gate.resume.signal() }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in gate.pauseIfArmed() }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(discovery.count, 1)
    clock.set(Date(timeIntervalSince1970: 2_000))
    gate.arm()
    let scan = Task { await model.rescan() }
    do {
      try await waitUntil { gate.didEnter }
      try store.changeFixtureRoot(to: alias)
      model.loadConfigurationAgain()
      try await waitUntil { model.workspaces.first?.aliases.contains(alias.path) == true }
      let replacementWorkspaces = model.workspaces
      XCTAssertEqual(replacementWorkspaces.map(\.id), [workspace.id])
      XCTAssertEqual(replacementWorkspaces.map(\.lastScannedAt), [Date(timeIntervalSince1970: 1_000)])
      gate.resume.signal()
      try await waitUntil { discovery.count == 3 }
      XCTAssertEqual(
        try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces().map(\.lastScannedAt),
        [Date(timeIntervalSince1970: 2_000)], "The obsolete scan's native timestamp transaction must really commit")
      XCTAssertEqual(model.workspaces, replacementWorkspaces, "Obsolete persistence must not assign dates to replacement grants")
      XCTAssertTrue(model.isDiscovering)
      discovery.resume.signal()
    } catch {
      scan.cancel()
      gate.resume.signal()
      discovery.resume.signal()
      await scan.value
      throw error
    }
    await scan.value
    XCTAssertEqual(discovery.count, 3)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature"])
    XCTAssertTrue(model.workspaces.first?.aliases.contains(alias.path) == true)
  }

  func testObsoleteTimestampFailureDoesNotBecomeReplacementStorageError() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let workspace = try seed.addWorkspace(path: root.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let discovery = PausedSecondDiscovery(
      item: DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: root.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature",
        lastCommitSubject: "Work"), secondDiagnostics: ["Replacement discovery omission"], pausedScanNumber: 3)
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    defer {
      gate.resume.signal()
      discovery.resume.signal()
    }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
        let alreadyEntered = gate.didEnter
        gate.pauseIfArmed()
        if !alreadyEntered && gate.didEnter { sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 1) }
      }))
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    gate.arm()
    let scan = Task { await model.rescan() }
    do {
      try await waitUntil { gate.didEnter }
      try store.changeFixtureRoot(to: alias)
      model.loadConfigurationAgain()
      try await waitUntil { model.workspaces.first?.aliases.contains(alias.path) == true }
      gate.resume.signal()
      try await waitUntil { discovery.count == 3 }
      XCTAssertEqual(model.sidebarScanStatus, .scanning, "Obsolete failure must not be adopted during the replacement scan")
      XCTAssertNil(model.errorMessage)
      discovery.resume.signal()
    } catch {
      scan.cancel()
      gate.resume.signal()
      discovery.resume.signal()
      await scan.value
      throw error
    }
    await scan.value
    XCTAssertEqual(discovery.count, 3)
    XCTAssertEqual(model.sidebarScanStatus, .incomplete(["Replacement discovery omission"]))
    XCTAssertEqual(model.discoveryDiagnostics, ["Replacement discovery omission"])
    XCTAssertNil(model.errorMessage)
  }

  func testSidebarScanStatusReportsStorageFailureBeforeAndDuringPausedScan() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let item = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature",
      lastCommitSubject: "Work")
    let discovery = PausedSecondDiscovery(item: item)
    defer { discovery.resume.signal() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    let scan = Task { await model.rescan() }
    try await waitUntil { discovery.count == 2 }
    XCTAssertEqual(model.sidebarScanStatus, .scanning)
    try FileManager.default.removeItem(at: store.databaseURL)
    try FileManager.default.createDirectory(at: store.databaseURL, withIntermediateDirectories: true)
    await model.refresh()
    guard case .storageError = model.sidebarScanStatus else { return XCTFail("Expected storage error during scan") }
    discovery.resume.signal()
    await scan.value
    guard case .storageError = model.sidebarScanStatus else { return XCTFail("Expected storage error after scan") }
  }

  func testPersistedWorkspaceOrderAndScanDateDoNotInvalidateCompletedDiscovery() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first")
    let second = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    let firstRoot = try store.addWorkspace(path: first.path)
    let secondRoot = try store.addWorkspace(path: second.path)
    let discovery = CountingPersistenceDiscovery(
      item: DiscoveredWork(
        workspaceID: firstRoot.id, repositoryPath: first.appendingPathComponent("repo").path, repositoryName: "repo",
        branch: "feature/retained", lastCommitSubject: "Work"))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()
    XCTAssertEqual(discovery.count, 1)
    let publishedAt = try XCTUnwrap(model.lastDiscoveryAt)
    try store.reorderWorkspaces(ids: [secondRoot.id, firstRoot.id])
    await model.refresh()
    XCTAssertEqual(model.workspaces.map(\.id), [secondRoot.id, firstRoot.id])
    XCTAssertEqual(discovery.count, 1)
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/retained"])
    XCTAssertEqual(model.lastDiscoveryAt, publishedAt)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    clock.set(Date(timeIntervalSince1970: 1_001))
    try store.markWorkspaceScanned(id: firstRoot.id, at: Date(timeIntervalSince1970: 1_001))
    await model.refresh()
    XCTAssertEqual(discovery.count, 1)
    XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature/retained"])
    XCTAssertEqual(model.lastDiscoveryAt, publishedAt)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
  }

  func testScanTimestampWriteFailureRetriesImmediatelyAndClearsAfterSuccessOrRemovingLastRoot() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let secondDirectory = directory.appendingPathComponent("second-workspace")
    try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
    let secondWorkspace = try store.addWorkspace(path: secondDirectory.path)
    let item = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: directory.appendingPathComponent("repo").path, repositoryName: "repo", branch: "feature",
      lastCommitSubject: "Work")
    let discovery = CountingPersistenceDiscovery(item: item)
    try FileManager.default.createDirectory(atPath: item.repositoryPath, withIntermediateDirectories: true)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery,
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        CREATE TRIGGER reject_scan_timestamp BEFORE UPDATE OF last_scanned_at ON workspaces
        BEGIN SELECT RAISE(ABORT, 'scan timestamp denied'); END;
        """)
    for attempt in 1...2 {
      await model.refresh()
      XCTAssertEqual(discovery.count, attempt)
      XCTAssertEqual(model.discoveredWork.map(\.branch), ["feature"])
      XCTAssertEqual(model.visibleDiscoveries.map(\.branch), ["feature"])
      XCTAssertEqual(model.unclaimedCount, 1)
      XCTAssertEqual(model.currentCount, 1)
      XCTAssertEqual(model.workCount(in: workspace), 1)
      XCTAssertNotNil(model.lastDiscoveryAt)
      XCTAssertNil(try store.listWorkspaces().first?.lastScannedAt)
      guard case .storageError(let message) = model.sidebarScanStatus else { return XCTFail("Expected persisted scan error") }
      XCTAssertTrue(message.contains("scan timestamp denied"))
      XCTAssertTrue(model.errorMessage?.contains("scan timestamp denied") == true)
    }
    model.moveWorkspaces(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    try await waitUntil { model.errorMessage == nil }
    guard case .storageError(let pendingMessage) = model.sidebarScanStatus else {
      return XCTFail("Expected sidebar to retain the pending scan persistence error")
    }
    XCTAssertTrue(pendingMessage.contains("scan timestamp denied"))
    try runSQLite(databaseURL: store.databaseURL, sql: "DROP TRIGGER reject_scan_timestamp;")
    await model.refresh()
    XCTAssertEqual(discovery.count, 3)
    XCTAssertEqual(model.sidebarScanStatus, .ready)
    XCTAssertNil(model.errorMessage)
    XCTAssertNotNil(try store.listWorkspaces().first?.lastScannedAt)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        CREATE TRIGGER reject_scan_timestamp BEFORE UPDATE OF last_scanned_at ON workspaces
        BEGIN SELECT RAISE(ABORT, 'scan timestamp denied'); END;
        """)
    await model.rescan()
    guard case .storageError = model.sidebarScanStatus else { return XCTFail("Expected second persisted scan error") }
    try store.removeWorkspace(id: workspace.id)
    try store.removeWorkspace(id: secondWorkspace.id)
    await model.refresh()
    XCTAssertEqual(model.sidebarScanStatus, .unconfigured)
    XCTAssertNil(model.errorMessage)
    XCTAssertNil(model.lastDiscoveryAt)
  }

  func testSetStatusRefreshesTheVisibleSnapshot() async throws {
    let fixture = try await makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.setStatus(.waiting, for: fixture.fresh)
    try await waitUntil { fixture.model.items.first { $0.id == fixture.fresh.id }?.status == .waiting }
    XCTAssertEqual(try fixture.store.item(id: fixture.fresh.id).status, .waiting)
  }

  func testSetStatusPreservesPersistedOwnershipHeartbeat() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    await model.refresh()

    clock.set(Date(timeIntervalSince1970: 2_000))
    model.setStatus(.waiting, for: item)
    try await waitUntil { model.items.first { $0.id == item.id }?.status == .waiting }

    let persisted = try store.item(id: item.id)
    XCTAssertEqual(persisted.updatedAt.timeIntervalSince1970, 2_000)
    XCTAssertEqual(persisted.heartbeatAt.timeIntervalSince1970, 1_000)
  }

  func testRefreshSurfacesDatabaseErrors() async throws {
    let directory = try makeTemporaryDirectory(prefix: "ModelDatabaseError")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("corrupt.sqlite3")
    try Data("corrupt".utf8).write(to: databaseURL)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL), discovery: StubDiscovery(items: []),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
    XCTAssertNotNil(model.errorMessage)
    XCTAssertFalse(model.isRefreshing)
  }

  func testEnumPresentationMetadataIsStable() {
    XCTAssertEqual(WorkspaceLens.allCases.map(\.symbol), ["square.grid.2x2", "shippingbox", "terminal"])
    XCTAssertEqual(EntryScope.current.explanation, "Active claims and discoveries")
    XCTAssertEqual(EntryScope.archived.explanation, "Archived themes, completed and abandoned claims")
    XCTAssertEqual(EntryScope.all.explanation, "Current and archived work")
    XCTAssertTrue(EntryScope.current.includes(makeDirectItem(status: .active)))
    XCTAssertFalse(EntryScope.current.includes(makeDirectItem(status: .completed)))
    XCTAssertEqual(AttentionFilter.unclaimed.symbol, "person.crop.circle.badge.questionmark")
    XCTAssertEqual(AttentionFilter.stale.symbol, "zzz")
    XCTAssertEqual(AttentionFilter.drifted.symbol, "arrow.triangle.2.circlepath")
  }

  func testVisibleContentAndIdentifiableValuesTrackTheSelectedLens() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: StubDiscovery(items: []), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()

    for lens in WorkspaceLens.allCases {
      model.selectedLens = lens
      XCTAssertFalse(model.hasVisibleContent)
      XCTAssertEqual(lens.id, lens.rawValue)
    }
    for scope in EntryScope.allCases { XCTAssertEqual(scope.id, scope.rawValue) }
    XCTAssertEqual(AttentionFilter.unclaimed.id, "Unclaimed")
    XCTAssertEqual(AttentionFilter.stale.id, "Stale")
    XCTAssertEqual(AttentionFilter.drifted.id, "Drifted")

    let inventory = RepositoryInventory(path: "/work/repo", name: "repo", claims: [], discoveries: [])
    XCTAssertEqual(inventory.id, "/work/repo")
  }

  private struct Fixture {
    let directory: URL
    let now: Date
    let store: LogbookStore
    let model: LogbookModel
    let firstRoot: WorkspaceRoot
    let secondRoot: WorkspaceRoot
    let stale: WorkItem
    let fresh: WorkItem
    let closed: WorkItem
    let discoveries: [DiscoveredWork]
  }

  private func makeFixture(refresh: Bool = true, staleDetectedActivityAt: Date? = nil) async throws -> Fixture {
    let directory = try makeTemporaryDirectory(prefix: "LogbookModel")
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let staleStore = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ now.addingTimeInterval(-(3 * 24 * 60 * 60)) }), databaseURL: databaseURL)
    let firstURL = directory.appendingPathComponent("first", isDirectory: true)
    let secondURL = directory.appendingPathComponent("second", isDirectory: true)
    try FileManager.default.createDirectory(at: firstURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: secondURL, withIntermediateDirectories: true)
    for repository in ["stale-repo", "active-repo", "unclaimed-a"] {
      try FileManager.default.createDirectory(at: firstURL.appendingPathComponent(repository), withIntermediateDirectories: true)
    }
    for repository in ["closed-repo", "unclaimed-b"] {
      try FileManager.default.createDirectory(at: secondURL.appendingPathComponent(repository), withIntermediateDirectories: true)
    }
    let firstRoot = try staleStore.addWorkspace(path: firstURL.path)
    let secondRoot = try staleStore.addWorkspace(path: secondURL.path)
    let stale = try registerWork(
      in: staleStore, sessionID: "stale-session", theme: "Operations", repositoryPath: firstURL.appendingPathComponent("stale-repo").path,
      branch: "feature/stale", summary: "Old operation")

    let store = LogbookStore(runtime: fixtureRuntime.replacingNow({ now }), databaseURL: databaseURL)
    let fresh = try registerWork(
      in: store, sessionID: "fresh-session", theme: "Export", repositoryPath: firstURL.appendingPathComponent("active-repo").path,
      branch: "feature/fresh", summary: "Résumé export pipeline", pullRequestURL: "https://github.com/acme/active/pull/1",
      pullRequestState: .open, checkStatus: .passing)
    let closed = try registerWork(
      in: store, sessionID: "closed-session", theme: "Archive", repositoryPath: secondURL.appendingPathComponent("closed-repo").path,
      branch: "feature/closed", summary: "Finished work")
    _ = try store.update(id: closed.id, status: .completed)

    var discoveries = [
      DiscoveredWork(
        workspaceID: firstRoot.id, repositoryPath: fresh.repositoryPath, repositoryName: "active-repo", branch: fresh.branch,
        worktreePath: fresh.repositoryPath, upstream: "origin/feature/fresh", lastCommitSubject: "Fresh work", lastCommitAt: now),
      DiscoveredWork(
        workspaceID: firstRoot.id, repositoryPath: firstURL.appendingPathComponent("unclaimed-a").path, repositoryName: "unclaimed-a",
        branch: "feature/unclaimed-a", lastCommitSubject: "Available work", lastCommitAt: now.addingTimeInterval(-10)),
      DiscoveredWork(
        workspaceID: secondRoot.id, repositoryPath: secondURL.appendingPathComponent("unclaimed-b").path, repositoryName: "unclaimed-b",
        branch: "feature/unclaimed-b", worktreePath: directory.appendingPathComponent("outside-worktree").path,
        upstream: "origin/feature/unclaimed-b", lastCommitSubject: "Outside modified work", lastCommitAt: now.addingTimeInterval(-20),
        isDirty: true, isOutsideWorkspace: true),
    ]
    if let staleDetectedActivityAt {
      discoveries.append(
        DiscoveredWork(
          workspaceID: firstRoot.id, repositoryPath: stale.repositoryPath, repositoryName: "stale-repo", branch: stale.branch,
          worktreePath: stale.repositoryPath, lastCommitSubject: "Recent work", lastCommitAt: staleDetectedActivityAt))
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ now }), store: store, discovery: StubDiscovery(items: discoveries),
      harnessActivityDiscovery: StubHarnessActivityDiscovery())
    if refresh { await model.refresh() }
    return Fixture(
      directory: directory, now: now, store: store, model: model, firstRoot: firstRoot, secondRoot: secondRoot, stale: stale, fresh: fresh,
      closed: closed, discoveries: discoveries)
  }

  private func makeDirectItem(status: WorkStatus) -> WorkItem {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    return WorkItem(
      id: UUID().uuidString, sessionID: "s", harness: "codex", theme: "Theme", repositoryPath: "/repo", repositoryName: "repo",
      branch: "main", summary: "Summary", worktreePath: nil, pullRequestURL: nil, pullRequestState: nil, checkStatus: .unknown,
      status: status, createdAt: date, updatedAt: date, heartbeatAt: date, closedAt: status.isOpen ? nil : date)
  }
}
