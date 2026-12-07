import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

// The lock protects scan counts observed by the main actor while discovery runs off-main.
private final class SnapshotCancellationDiscovery: WorkDiscovering, HarnessActivityDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var entries = 0
  let item: DiscoveredWork
  let harnessActivity: DetectedHarnessActivity
  init(item: DiscoveredWork, harnessActivity: DetectedHarnessActivity) {
    self.item = item
    self.harnessActivity = harnessActivity
  }
  var count: Int { lock.withLock { entries } }
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    lock.withLock { entries += 1 }
    return DiscoveryScan(items: [item], diagnostics: ["Prior Git omission"])
  }
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    lock.withLock { entries += 1 }
    return DiscoveryScan(items: [harnessActivity], diagnostics: ["Prior harness omission"])
  }
}

@MainActor final class RefreshSnapshotCancellationTests: XCTestCase {
  func testCancelledStatusRefreshJoinsFailedSnapshotWithoutPublishingGenericError() async throws {
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    let (seed, directory) = try makeTemporaryStore(now: { date })
    defer { try? FileManager.default.removeItem(at: directory) }
    let claim = try registerWork(in: seed)
    let arm = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let cancelledWorker = DispatchSemaphore(value: 0)
    let returnedWorker = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ date }), databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(snapshotRootsRead: {
        guard arm.wait(timeout: .now()) == .success else { return }
        entered.signal()
        XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        if Task.isCancelled { cancelledWorker.signal() }
        defer { returnedWorker.signal() }
        throw LogbookError.database("Controlled failed snapshot after cancellation")
      }))
    let discovery = SnapshotCancellationDiscovery(
      item: DiscoveredWork(
        workspaceID: "unused", repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: claim.branch,
        lastCommitSubject: "Unused"),
      harnessActivity: DetectedHarnessActivity(
        sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, activityAt: date))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ date }), store: store, discovery: discovery, harnessActivityDiscovery: discovery)
    await model.refresh()
    let priorItems = model.items
    let priorError = model.errorMessage
    arm.signal()
    model.setStatus(.completed, for: claim)
    var joined = false
    var cleanup: Task<Void, Never>?
    do {
      try await waitUntil { entered.wait(timeout: .now()) == .success }
      XCTAssertEqual(try seed.item(id: claim.id).status, .completed, "The mutation commits before its held refresh")
      cleanup = Task {
        await model.cancelActions()
        joined = true
      }
      for _ in 0..<20 { await Task.yield() }
      XCTAssertFalse(joined, "Lifecycle cleanup must not return with its actual failed worker still held")
    } catch {
      release.signal()
      await model.cancelActions()
      await cleanup?.value
      throw error
    }
    release.signal()
    await cleanup?.value
    XCTAssertTrue(joined)
    XCTAssertEqual(cancelledWorker.wait(timeout: .now()), .success)
    XCTAssertEqual(returnedWorker.wait(timeout: .now()), .success)
    XCTAssertEqual(model.items, priorItems)
    XCTAssertEqual(model.errorMessage, priorError, "A joined operational error must lose to owner cancellation")
    XCTAssertFalse(model.isRefreshing)
    XCTAssertEqual(discovery.count, 0)
  }

  func testCancelledOwnedSnapshotPreservesPriorModelAndNeverStartsDiscovery() async throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (seed, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try seed.addWorkspace(path: directory.path)
    let claim = try registerWork(in: seed, repositoryPath: directory.path)
    let arm = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let cleanupEntered = DispatchSemaphore(value: 0)
    let releaseCleanup = DispatchSemaphore(value: 0)
    let cleanupCallbackReturned = DispatchSemaphore(value: 0)
    let itemsRead = DispatchSemaphore(value: 0)
    defer {
      release.signal()
      releaseCleanup.signal()
    }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(
        snapshotRootsRead: {
          guard arm.wait(timeout: .now()) == .success else { return }
          entered.signal()
          XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
          XCTAssertTrue(Task.isCancelled, "The owning refresh must cancel the actual snapshot worker")
        }, beforeReadStep: { _, kind in if case .items = kind, Task.isCancelled { itemsRead.signal() } },
        connectionCleanup: { _, stage, _ in
          guard stage == .budgetRemoved, Task.isCancelled else { return }
          cleanupEntered.signal()
          XCTAssertEqual(releaseCleanup.wait(timeout: .now() + 10), .success)
          cleanupCallbackReturned.signal()
        }))
    let activity = DetectedHarnessActivity(
      sessionID: claim.sessionID, harness: claim.harness, workingDirectory: claim.repositoryPath, branch: claim.branch,
      activityAt: clock.callAsFunction())
    let discovery = SnapshotCancellationDiscovery(
      item: DiscoveredWork(
        workspaceID: workspace.id, repositoryPath: claim.repositoryPath, repositoryName: "repo", branch: claim.branch,
        lastCommitSubject: "Prior work"), harnessActivity: activity)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), store: store, discovery: discovery, harnessActivityDiscovery: discovery)
    await model.refresh()
    let priorItems = model.items
    let priorWorkspaces = model.workspaces
    let priorGit = model.discoveredWork
    let priorHarness = model.detectedHarnessActivity
    let priorDiagnostics = model.discoveryDiagnostics
    let priorDate = try XCTUnwrap(model.lastDiscoveryAt)
    let priorError = model.errorMessage
    XCTAssertFalse(priorItems.isEmpty)
    XCTAssertFalse(priorGit.isEmpty)
    XCTAssertEqual(priorHarness, [activity], "Cancellation must start with populated prior harness activity")
    XCTAssertEqual(discovery.count, 2)
    _ = try registerWork(in: seed, sessionID: "replacement", repositoryPath: directory.path)
    let extra = directory.appendingPathComponent("extra")
    try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
    _ = try seed.addWorkspace(path: extra.path)
    clock.set(priorDate.addingTimeInterval(100))
    arm.signal()
    let ownerReturned = expectation(description: "The refresh owner must wait for its held snapshot worker")
    ownerReturned.isInverted = true
    var refreshReturned = false
    let refresh = Task {
      await model.refresh()
      refreshReturned = true
      ownerReturned.fulfill()
    }
    try await waitUntil { entered.wait(timeout: .now()) == .success }
    XCTAssertTrue(model.isRefreshing)
    refresh.cancel()
    release.signal()
    try await waitUntil { cleanupEntered.wait(timeout: .now()) == .success }
    XCTAssertEqual(
      itemsRead.wait(timeout: .now()), .success, "The cancelled snapshot must reach its item read before the cleanup checkpoint")
    // budgetRemoved precedes native close. Holding it keeps the real snapshot worker outstanding, not completed.
    var mainActorProgressed = false
    let independentTurn = Task { @MainActor in mainActorProgressed = true }
    await independentTurn.value
    XCTAssertTrue(mainActorProgressed)
    XCTAssertFalse(refreshReturned, "The refresh owner returned while its actual snapshot worker was held")
    XCTAssertTrue(model.isRefreshing, "The owner must remain outstanding independently of main-actor progress")
    let waitingResult = await XCTWaiter.fulfillment(of: [ownerReturned], timeout: 0.2)
    XCTAssertEqual(waitingResult, .completed, "The refresh owner must not return before its snapshot worker is released")
    XCTAssertEqual(cleanupCallbackReturned.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(discovery.count, 2)
    releaseCleanup.signal()
    await refresh.value
    XCTAssertTrue(refreshReturned)
    XCTAssertEqual(
      cleanupCallbackReturned.wait(timeout: .now()), .success, "The cleanup callback must return before the actual owner/worker join")
    XCTAssertEqual(model.items, priorItems)
    XCTAssertEqual(model.workspaces, priorWorkspaces)
    XCTAssertEqual(model.discoveredWork, priorGit)
    XCTAssertEqual(
      model.detectedHarnessActivity, priorHarness, "Joined snapshot cancellation must preserve populated prior harness activity")
    XCTAssertEqual(model.discoveryDiagnostics, priorDiagnostics)
    XCTAssertEqual(model.lastDiscoveryAt, priorDate)
    XCTAssertEqual(model.errorMessage, priorError)
    XCTAssertFalse(model.isRefreshing)
    XCTAssertFalse(model.isDiscovering)
    XCTAssertEqual(discovery.count, 2, "Cancelled refresh must never start discovery")
  }
}
