import CSQLite
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

final class ScanTimestampTransactionTests: XCTestCase {
  func testAlreadyCancelledTimestampCallDoesNotCreateAbsentDatabaseParent() async throws {
    let directory = try makeTemporaryDirectory(prefix: "CancelledTimestamp")
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("absent/parent")
    let prepared = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: parent.appendingPathComponent("logbook.sqlite3"),
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in prepared.signal() }))
    try await Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      XCTAssertThrowsError(try store.markWorkspacesScanned(ids: ["absent"], at: Date(timeIntervalSince1970: 200))) {
        XCTAssertTrue($0 is CancellationError)
      }
    }.value
    XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.databaseURL.path))
    XCTAssertEqual(prepared.wait(timeout: .now()), .timedOut)
  }

  func testCancellationAfterPreparationDoesNotOpenTimestampMutationTransaction() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try seed.addWorkspace(path: directory.path)
    let prepared = DispatchSemaphore(value: 0)
    let began = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(
        connectionPrepared: { _ in
          prepared.signal()
          withUnsafeCurrentTask { $0?.cancel() }
        }, beforeRawExecution: { _, sql in if sql == "BEGIN IMMEDIATE" { began.signal() } }))
    try await Task.detached {
      XCTAssertThrowsError(try store.markWorkspacesScanned(ids: [workspace.id], at: Date(timeIntervalSince1970: 200))) {
        XCTAssertTrue($0 is CancellationError)
      }
    }.value
    XCTAssertEqual(prepared.wait(timeout: .now()), .success)
    XCTAssertEqual(began.wait(timeout: .now()), .timedOut)
    XCTAssertNil(try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces().first?.lastScannedAt)
  }

  func testLaterTimestampWriteFailureRollsBackEveryRootInFreshRead() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try store.addWorkspace(path: directory.path)
    let nested = directory.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let second = try store.addWorkspace(path: nested.path)
    let prior = Date(timeIntervalSince1970: 100)
    try store.markWorkspacesScanned(ids: [first.id, second.id], at: prior)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        CREATE TRIGGER reject_later_scan BEFORE UPDATE OF last_scanned_at ON workspaces
        WHEN OLD.id = '\(second.id)' BEGIN SELECT RAISE(ABORT, 'later timestamp failure'); END;
        """)
    XCTAssertThrowsError(try store.markWorkspacesScanned(ids: [first.id, second.id], at: Date(timeIntervalSince1970: 200))) {
      XCTAssertTrue($0.localizedDescription.contains("later timestamp failure"))
    }
    let fresh = try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces()
    XCTAssertEqual(fresh.map(\.lastScannedAt), [prior, prior], "Later timestamp failure must roll back every durable root")
  }

  func testCancellationAfterFirstTimestampWriteRollsBackEveryRootInFreshRead() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try seed.addWorkspace(path: directory.path)
    let nested = directory.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let second = try seed.addWorkspace(path: nested.path)
    let prior = Date(timeIntervalSince1970: 100)
    try seed.markWorkspacesScanned(ids: [first.id, second.id], at: prior)
    let writes = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
        sqlite3_update_hook(
          database,
          { context, operation, _, table, _ in
            if operation == SQLITE_UPDATE, let table, String(cString: table) == "workspaces", let context {
              Unmanaged<DispatchSemaphore>.fromOpaque(context).takeUnretainedValue().signal()
              withUnsafeCurrentTask { $0?.cancel() }
            }
          }, Unmanaged.passUnretained(writes).toOpaque())
      }))
    try await Task.detached {
      XCTAssertThrowsError(
        try store.markWorkspacesScanned(ids: [first.id, second.id], at: Date(timeIntervalSince1970: 200)),
        "Timestamp cancellation must be thrown"
      ) { XCTAssertTrue($0 is CancellationError) }
    }.value
    XCTAssertEqual(writes.wait(timeout: .now()), .success)
    XCTAssertEqual(writes.wait(timeout: .now()), .timedOut, "Cancellation after the first write must forbid the second update")
    let fresh = try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces()
    XCTAssertEqual(fresh.map(\.lastScannedAt), [prior, prior], "Cancellation after a write must roll back every durable root")
  }

  func testCancellationAfterLastTimestampWriteRollsBackInFreshRead() async throws {
    let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try seed.addWorkspace(path: directory.path)
    let prior = Date(timeIntervalSince1970: 100)
    try seed.markWorkspacesScanned(ids: [workspace.id], at: prior)
    let writes = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
        sqlite3_update_hook(
          database,
          { context, operation, _, table, _ in
            if operation == SQLITE_UPDATE, let table, String(cString: table) == "workspaces", let context {
              Unmanaged<DispatchSemaphore>.fromOpaque(context).takeUnretainedValue().signal()
              withUnsafeCurrentTask { $0?.cancel() }
            }
          }, Unmanaged.passUnretained(writes).toOpaque())
      }))
    try await Task.detached {
      XCTAssertThrowsError(try store.markWorkspacesScanned(ids: [workspace.id], at: Date(timeIntervalSince1970: 200))) {
        XCTAssertTrue($0 is CancellationError)
      }
    }.value
    XCTAssertEqual(writes.wait(timeout: .now()), .success)
    XCTAssertEqual(writes.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).listWorkspaces().map(\.lastScannedAt), [prior])
  }

  @MainActor func testEveryDurableTimestampEqualsCapturedScanDateInsteadOfStoreClock() async throws {
    let scannedAt = Date(timeIntervalSince1970: 1_000)
    let (store, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 9_000) })
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let nested = directory.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    _ = try store.addWorkspace(path: nested.path)
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ scannedAt }), store: store, discovery: FolderDiscovery(GitDiscovery(runtime: fixtureRuntime)),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("absent-codex"),
        claudeProjectsURL: directory.appendingPathComponent("absent-claude")))
    await model.refresh()
    XCTAssertEqual(model.lastDiscoveryAt, scannedAt)
    XCTAssertEqual(model.workspaces.map(\.lastScannedAt), [scannedAt, scannedAt])
    XCTAssertEqual(
      try LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL).listWorkspaces().map(\.lastScannedAt),
      [scannedAt, scannedAt], "Every durable date must use the captured scannedAt")
  }
}
