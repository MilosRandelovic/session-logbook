import CSQLite
import Foundation
import Observation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

// The lock owns the scan counters shared by detached workers and the main actor.
private final class PostCommitDiscovery: WorkDiscovering, HarnessActivityDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var gitCount = 0
  private var harnessCount = 0
  let git: [DiscoveredWork]
  let harness: [DetectedHarnessActivity]
  init(git: [DiscoveredWork], harness: [DetectedHarnessActivity]) {
    self.git = git
    self.harness = harness
  }
  var counts: [Int] { lock.withLock { [gitCount, harnessCount] } }
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let count = lock.withLock {
      gitCount += 1;
      return gitCount
    }
    return DiscoveryScan(items: [git[count == 1 ? 0 : 1]], diagnostics: count == 1 ? ["Prior Git omission"] : [])
  }
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    let count = lock.withLock {
      harnessCount += 1;
      return harnessCount
    }
    return DiscoveryScan(items: [harness[count == 1 ? 0 : 1]], diagnostics: count == 1 ? ["Prior harness omission"] : [])
  }
}

// The lock owns observations recorded by the synchronous Sendable Observation callback.
private final class PublicationCancellationProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var changes = 0
  func recordChange() { lock.withLock { changes += 1 } }
  var changeCount: Int { lock.withLock { changes } }
}

@MainActor final class PostCommitPublicationTests: XCTestCase {
  func testCancelledOrdinaryTimestampFailureRetainsPriorRawScanWithoutPendingRetry() async throws {
    let firstDate = Date(timeIntervalSince1970: 1_600_000_000)
    let clock = TestDateProvider(firstDate)
    let (seed, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try seed.addWorkspace(path: directory.path)
    try seed.markWorkspaceScanned(id: workspace.id, at: firstDate.addingTimeInterval(-100))
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let claim = try registerWork(in: seed, repositoryPath: repository.path, branch: "feature/first")
    let discovery = PostCommitDiscovery(
      git: ["feature/first", "feature/second"].map {
        DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: $0, lastCommitSubject: $0)
      },
      harness: [firstDate, firstDate.addingTimeInterval(1)].map {
        DetectedHarnessActivity(
          sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, branch: claim.branch, activityAt: $0,
          verifiedCheckout: verifiedCheckout(path: claim.repositoryPath, branch: claim.branch, activityAt: $0))
      })
    let armFailure = DispatchSemaphore(value: 0)
    let failureReached = DispatchSemaphore(value: 0)
    let cleanupEntered = DispatchSemaphore(value: 0)
    let releaseCleanup = DispatchSemaphore(value: 0)
    defer { releaseCleanup.signal() }
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(
        connectionPrepared: { database in
          guard armFailure.wait(timeout: .now()) == .success else { return }
          XCTAssertEqual(
            sqlite3_exec(
              database,
              "CREATE TEMP TRIGGER reject_scan BEFORE UPDATE OF last_scanned_at ON workspaces BEGIN SELECT RAISE(ABORT, 'native timestamp failure'); END;",
              nil, nil, nil), SQLITE_OK)
        },
        beforeRawExecution: { database, sql in
          guard sql == "ROLLBACK" else { return }
          XCTAssertEqual(sqlite3_errcode(database), SQLITE_CONSTRAINT)
          XCTAssertEqual(String(cString: sqlite3_errmsg(database)), "native timestamp failure")
          XCTAssertFalse(Task.isCancelled, "The ordinary native failure must precede cancellation")
          failureReached.signal()
        },
        connectionCleanup: { _, stage, _ in
          guard stage == .handlersRemoved, failureReached.wait(timeout: .now()) == .success else { return }
          cleanupEntered.signal()
          XCTAssertEqual(releaseCleanup.wait(timeout: .now() + 5), .success)
        }))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery, harnessActivityDiscovery: discovery)
    await model.refresh()
    let priorGit = model.discoveredWork
    let priorHarness = model.detectedHarnessActivity
    let priorDiagnostics = model.discoveryDiagnostics
    let priorPublication = try XCTUnwrap(model.lastDiscoveryAt)
    let priorWorkspaces = model.workspaces
    let priorProjection = model.workspaceFilteredItems
    let priorStatus = model.sidebarScanStatus
    XCTAssertEqual(discovery.counts, [1, 1])
    XCTAssertFalse(priorGit.isEmpty)
    XCTAssertFalse(priorHarness.isEmpty)
    XCTAssertEqual(priorDiagnostics, ["Prior Git omission", "Prior harness omission"])
    XCTAssertEqual(try seed.listWorkspaces(), priorWorkspaces)
    clock.set(firstDate.addingTimeInterval(1))
    armFailure.signal()
    let scan = Task { await model.rescan() }
    try await waitUntil { cleanupEntered.wait(timeout: .now()) == .success }
    scan.cancel()
    releaseCleanup.signal()
    await scan.value
    XCTAssertTrue(scan.isCancelled)
    XCTAssertEqual(model.discoveredWork, priorGit)
    XCTAssertEqual(model.detectedHarnessActivity, priorHarness)
    XCTAssertEqual(model.discoveryDiagnostics, priorDiagnostics)
    XCTAssertEqual(model.lastDiscoveryAt, priorPublication)
    XCTAssertEqual(model.workspaces, priorWorkspaces, "Workspace grants must remain unchanged")
    XCTAssertEqual(model.workspaceFilteredItems, priorProjection)
    XCTAssertEqual(model.sidebarScanStatus, priorStatus)
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces(), priorWorkspaces)
    await model.refresh()
    XCTAssertEqual(discovery.counts, [2, 2], "A cancelled ordinary failure must not leave a pending third scan")
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.sidebarScanStatus, priorStatus)
    XCTAssertFalse(model.isDiscovering)
    XCTAssertFalse(model.isRefreshing)
  }

  func testCancellationAfterRealTimestampCommitPreservesInMemoryDatesAndPriorPublication() async throws {
    try await provePostCommitCancellation(duringTimestampAssignment: false)
  }

  func testCancellationDuringObservedTimestampAssignmentPreservesPriorRawPublication() async throws {
    try await provePostCommitCancellation(duringTimestampAssignment: true)
  }

  private func provePostCommitCancellation(duringTimestampAssignment: Bool) async throws {
    let firstDate = Date(timeIntervalSince1970: 1_600_000_000)
    let committedDate = firstDate.addingTimeInterval(100)
    let clock = TestDateProvider(firstDate)
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try store.addWorkspace(path: directory.path)
    let secondURL = directory.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: secondURL, withIntermediateDirectories: true)
    let second = try store.addWorkspace(path: secondURL.path)
    try store.markWorkspaceScanned(id: first.id, at: firstDate.addingTimeInterval(-200))
    try store.markWorkspaceScanned(id: second.id, at: firstDate.addingTimeInterval(-100))
    let repository = directory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/first")
    let discovery = PostCommitDiscovery(
      git: ["feature/first", "feature/second"].map {
        DiscoveredWork(
          workspaceID: first.id, repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: $0, lastCommitSubject: $0)
      },
      harness: [firstDate, committedDate].map {
        DetectedHarnessActivity(
          sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, branch: claim.branch, activityAt: $0,
          verifiedCheckout: verifiedCheckout(path: claim.repositoryPath, branch: claim.branch, activityAt: $0))
      })
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery, harnessActivityDiscovery: discovery)
    await model.refresh()
    clock.set(committedDate)
    let priorDates = model.workspaces.map(\.lastScannedAt)
    let priorGit = model.discoveredWork
    let priorHarness = model.detectedHarnessActivity
    let priorDiagnostics = model.discoveryDiagnostics
    let priorPublishedDate = model.lastDiscoveryAt
    let priorProjection = model.workspaceFilteredItems
    var observations = 0
    var observerSawCancellation: Bool?
    let probe = PublicationCancellationProbe()
    model.scanTimestampsPersisted = {
      observations += 1
      observerSawCancellation = Task.isCancelled
      do {
        let committed = try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces()
        XCTAssertEqual(Set(committed.map(\.id)), Set([first.id, second.id]))
        XCTAssertEqual(committed.map(\.lastScannedAt), [committedDate, committedDate], "Observer must fresh-read every real commit")
      } catch { XCTFail("Fresh read of committed timestamps failed: \(error)") }
      if duringTimestampAssignment {
        withObservationTracking {
          _ = model.workspaces
        } onChange: {
          probe.recordChange()
          withUnsafeCurrentTask { $0?.cancel() }
        }
      } else {
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }
    let scan = Task { await model.rescan() }
    await scan.value
    XCTAssertTrue(scan.isCancelled)
    XCTAssertEqual(observations, 1)
    XCTAssertEqual(observerSawCancellation, false, "The real persistence callback must precede cancellation")
    XCTAssertEqual(probe.changeCount, duringTimestampAssignment ? 1 : 0)
    XCTAssertEqual(
      model.workspaces.map(\.lastScannedAt), duringTimestampAssignment ? [committedDate, committedDate] : priorDates,
      "Immediate cancellation preserves dates; Observation cancellation permits the timestamp assignment to complete")
    XCTAssertEqual(model.discoveredWork, priorGit)
    XCTAssertEqual(model.detectedHarnessActivity, priorHarness)
    XCTAssertEqual(model.discoveryDiagnostics, priorDiagnostics)
    XCTAssertEqual(model.lastDiscoveryAt, priorPublishedDate)
    XCTAssertEqual(model.workspaceFilteredItems, priorProjection)
    XCTAssertEqual(discovery.counts, [2, 2], "Cancellation must not retry")
    XCTAssertFalse(model.isDiscovering)
    XCTAssertFalse(model.isRefreshing)
    XCTAssertNil(model.errorMessage)
  }
}
