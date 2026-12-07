import CSQLite
import Foundation
import XCTest

@testable import LogbookCore

// The lock protects the instant and callback observations shared with Sendable store hooks.
private final class NativeBudgetClock: @unchecked Sendable {
  private let lock = NSLock()
  private let start = ContinuousClock().now
  private var offset: Duration = .zero
  private var reads = 0
  private var entries = 0
  private var delays: [Int32] = []
  private var stages: [LogbookStoreCleanupStage] = []
  func now() -> ContinuousClock.Instant {
    lock.withLock {
      reads += 1;
      return start.advanced(by: offset)
    }
  }
  func set(_ offset: Duration) { lock.withLock { self.offset = offset } }
  func entered() { lock.withLock { entries += 1 } }
  func waited(_ milliseconds: Int32) { lock.withLock { delays.append(milliseconds) } }
  func record(_ stage: LogbookStoreCleanupStage) { lock.withLock { stages.append(stage) } }
  var readCount: Int { lock.withLock { reads } }
  var entryCount: Int { lock.withLock { entries } }
  var waits: [Int32] { lock.withLock { delays } }
  var cleanupStages: [LogbookStoreCleanupStage] { lock.withLock { stages } }
}

// The synchronous fixture and its cleanup hook exclusively own this FULLMUTEX handle until close.
final class NativeWriteLease: @unchecked Sendable {
  private var database: OpaquePointer?
  init(_ url: URL) throws {
    var handle: OpaquePointer?
    let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    guard result == SQLITE_OK, let handle else {
      if let handle { sqlite3_close(handle) }
      throw LogbookError.database("Open fixture write lease: \(result)")
    }
    database = handle
  }
  func begin() -> Int32 { sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) }
  func rollback() { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
  func close() {
    guard let database else { return }
    rollback()
    XCTAssertEqual(sqlite3_close(database), SQLITE_OK)
    self.database = nil
  }
  deinit { close() }
}

// The synchronous store call owns the trace context; a missing production close transfers cleanup to this fixture.
private final class NativeCloseProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var database: OpaquePointer?
  private var observations: [[LogbookStoreCleanupStage]] = []
  private let clock: NativeBudgetClock
  init(clock: NativeBudgetClock) { self.clock = clock }

  func install(on database: OpaquePointer) {
    lock.withLock { self.database = database }
    XCTAssertEqual(
      sqlite3_trace_v2(
        database, UInt32(SQLITE_TRACE_CLOSE),
        { event, context, _, _ in
          guard event == UInt32(SQLITE_TRACE_CLOSE), let context else { return 0 }
          let probe = Unmanaged<NativeCloseProbe>.fromOpaque(context).takeUnretainedValue()
          probe.lock.withLock {
            probe.observations.append(probe.clock.cleanupStages)
            probe.database = nil
          }
          return 0
        }, Unmanaged.passUnretained(self).toOpaque()), SQLITE_OK)
  }

  func assertClosedAndRelease() {
    let (observations, pending) = lock.withLock { (self.observations, database) }
    XCTAssertEqual(observations, [[.handlersRemoved, .budgetRemoved]], "Native close must occur exactly once after both cleanup stages")
    if let pending { XCTAssertEqual(sqlite3_close(pending), SQLITE_OK, "Fixture must release a missing production close") }
  }
}

private struct NativeTextDescription: CustomStringConvertible { let description: String }

final class NativeSQLiteBoundaryTests: XCTestCase {
  private let recursiveSQL = "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<2000) SELECT sum(x) FROM n"

  func testHeartbeatActualItemReadHoldsNativeWriteLease() throws { try proveItemReadLease(route: "heartbeat") }

  func testUpdateActualItemReadHoldsNativeWriteLease() throws { try proveItemReadLease(route: "update") }

  func testHandoffActualItemReadHoldsNativeWriteLease() throws { try proveItemReadLease(route: "handoff") }

  private func proveItemReadLease(route: String) throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let creation = try NativeDirectoryCreationIdentity(at: directory)
    defer { do { try creation.remove(at: directory) } catch { XCTFail("Native item-read fixture cleanup failed: \(error)") } }
    let item = try registerWork(in: setup)
    let lease = try NativeWriteLease(setup.databaseURL)
    defer { lease.close() }
    let reads = DispatchSemaphore(value: 0)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(beforeReadStep: { database, kind in
        guard case .item = kind else { return }
        reads.signal()
        XCTAssertEqual(sqlite3_get_autocommit(database), 0, "Actual \(route) item read must hold a native transaction")
        XCTAssertEqual(lease.begin(), SQLITE_BUSY, "Actual \(route) item read must hold the native write lease")
        lease.rollback()
      }))
    switch route {
    case "heartbeat": _ = try store.heartbeat(id: item.id)
    case "update": _ = try store.update(id: item.id, status: .waiting)
    case "handoff": _ = try store.handoff(id: item.id, toSessionID: "next-owner", harness: "claude-code")
    default: return XCTFail("Unknown item-read route")
    }
    XCTAssertEqual(reads.wait(timeout: .now()), .success, "Actual item read must be observed")
    XCTAssertEqual(reads.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(lease.begin(), SQLITE_OK, "Independent write lease must succeed after route release")
    lease.rollback()
  }

  func testNativeHandlersAreRemovedBeforeBudgetOnSuccess() throws { try proveCleanup(throwBody: false) }

  func testNativeHandlersAreRemovedBeforeBudgetOnThrownBody() throws { try proveCleanup(throwBody: true) }

  func testNativeHandlersAreRemovedBeforeBudgetOnPreparationRefusal() throws { try proveCleanup(throwBody: false, refusePreparation: true) }

  private func proveCleanup(throwBody: Bool, refusePreparation: Bool = false) throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let creation = try NativeDirectoryCreationIdentity(at: directory)
    defer { do { try creation.remove(at: directory) } catch { XCTFail("Native cleanup fixture removal failed: \(error)") } }
    try setup.prepare()
    let lease = try NativeWriteLease(setup.databaseURL)
    defer { lease.close() }
    let clock = NativeBudgetClock()
    let closeProbe = NativeCloseProbe(clock: clock)
    defer { closeProbe.assertClosedAndRelease() }
    let budget = ObservationBudget(timeSource: clock.now, busyHandlerEntered: clock.entered, busyWait: clock.waited)
    let sql = recursiveSQL
    let proveInstalledHandlers: @Sendable (_ database: OpaquePointer) -> Void = { database in
      clock.set(.seconds(3))
      let reads = clock.readCount
      XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_INTERRUPT)
      XCTAssertGreaterThan(clock.readCount, reads, "Progress callback positive control")
      XCTAssertEqual(lease.begin(), SQLITE_OK)
      let entries = clock.entryCount
      XCTAssertEqual(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_BUSY)
      XCTAssertEqual(clock.entryCount, entries + 1, "Busy callback positive control")
      lease.rollback()
      clock.set(.zero)
    }
    let hooks = LogbookStoreTestHooks(
      connectionPrepared: { _ in if refusePreparation { XCTFail("Refused preparation must not reach connectionPrepared") } },
      beforeRawExecution: { database, sql in
        guard sql == "PRAGMA journal_mode = WAL" else { return }
        closeProbe.install(on: database)
        guard refusePreparation else { return }
        proveInstalledHandlers(database)
        XCTAssertEqual(
          sqlite3_set_authorizer(
            database,
            { _, action, name, _, _, _ in
              if action == SQLITE_PRAGMA, let name, String(cString: name) == "journal_mode" { return SQLITE_DENY }
              return SQLITE_OK
            }, nil), SQLITE_OK)
      },
      connectionCleanup: { database, stage, count in
        clock.record(stage)
        XCTAssertEqual(count, stage == .handlersRemoved ? 1 : 0)
        guard stage == .handlersRemoved else { return }
        clock.set(.seconds(3))
        let reads = clock.readCount
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, "Expired progress handler must be unregistered")
        XCTAssertEqual(clock.readCount, reads, "Native progress callback must not enter")
        XCTAssertEqual(lease.begin(), SQLITE_OK)
        defer { lease.rollback() }
        let entries = clock.entryCount
        XCTAssertEqual(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_BUSY)
        XCTAssertEqual(clock.entryCount, entries, "Native busy callback must not enter")
        XCTAssertTrue(clock.waits.isEmpty)
      })
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL, testHooks: hooks)
    let body: (_ database: OpaquePointer) throws -> Void = { database in
      if refusePreparation { XCTFail("Refused preparation must not reach body") }
      proveInstalledHandlers(database)
      if throwBody { throw LogbookError.invalid("fixture body") }
    }
    if throwBody || refusePreparation {
      XCTAssertThrowsError(try store.withDatabase(budget: budget, body)) { error in
        guard case LogbookError.database(let message) = error, refusePreparation else {
          return XCTAssertEqual(error.localizedDescription, "fixture body")
        }
        XCTAssertEqual(message, "not authorized")
      }
    } else {
      try store.withDatabase(budget: budget, body)
    }
    XCTAssertEqual(clock.cleanupStages, [.handlersRemoved, .budgetRemoved])
  }

  func testProductionCallbacksRefuseNilContextExactly() {
    XCTAssertEqual(sqliteObservationBusyHandler(nil, 0), 0)
    XCTAssertEqual(sqliteObservationProgressHandler(nil), 1)
  }

  func testScalarAndNullBindsCheckNativeRangeAndPreserveTypes() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.withDatabase { database in
      var statement: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT ?1", -1, &statement, nil), SQLITE_OK)
      let select = try XCTUnwrap(statement)
      defer { sqlite3_finalize(select) }
      let cases: [(value: Any?, type: Int32)] = [(nil, SQLITE_NULL), (1.25, SQLITE_FLOAT), (42, SQLITE_INTEGER)]
      for testCase in cases {
        let nativeResult: Int32
        switch testCase.value {
        case nil: nativeResult = sqlite3_bind_null(select, 2)
        case let value as Double: nativeResult = sqlite3_bind_double(select, 2, value)
        case let value as Int: nativeResult = sqlite3_bind_int64(select, 2, sqlite3_int64(value))
        default: return XCTFail("Unexpected scalar fixture")
        }
        XCTAssertEqual(nativeResult, SQLITE_RANGE)
        XCTAssertThrowsError(try store.bind(testCase.value, at: 2, to: select, database: database)) { error in
          let wrapped = error as NSError
          XCTAssertEqual(wrapped.domain, "SessionLogbook.SQLite")
          XCTAssertEqual(wrapped.code, Int(SQLITE_RANGE))
          XCTAssertEqual(wrapped.localizedDescription, "Could not bind database value at parameter 2: column index out of range")
          let cause = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
          XCTAssertEqual(cause?.domain, "SessionLogbook.SQLite")
          XCTAssertEqual(cause?.code, Int(SQLITE_RANGE))
          XCTAssertEqual(cause?.localizedDescription, "column index out of range")
        }
        try store.bind(testCase.value, at: 1, to: select, database: database)
        XCTAssertEqual(sqlite3_step(select), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_type(select, 0), testCase.type)
        switch testCase.value {
        case nil: XCTAssertEqual(sqlite3_column_type(select, 0), SQLITE_NULL)
        case let value as Double: XCTAssertEqual(sqlite3_column_double(select, 0), value)
        case let value as Int: XCTAssertEqual(sqlite3_column_int64(select, 0), sqlite3_int64(value))
        default: XCTFail("Unexpected scalar fixture")
        }
        XCTAssertEqual(sqlite3_reset(select), SQLITE_OK)
      }
    }
  }

  func testBusyTimeoutRefusalDoesNotDelayOrRetryAndPostWaitExpiryStops() {
    for phase in ["expired", "post-wait", "remaining"] {
      let clock = NativeBudgetClock()
      let budget = ObservationBudget(
        timeSource: clock.now, busyHandlerEntered: clock.entered,
        busyWait: { milliseconds in
          clock.waited(milliseconds)
          if phase == "post-wait" { clock.set(.seconds(3)) }
        })
      if phase == "expired" { clock.set(.seconds(3)) }
      let result = sqliteObservationBusyHandler(Unmanaged.passUnretained(budget).toOpaque(), 0)
      XCTAssertEqual(clock.entryCount, 1, phase)
      XCTAssertEqual(result, phase == "remaining" ? 1 : 0, phase)
      XCTAssertEqual(clock.waits, phase == "expired" ? [] : [10], phase)
    }
  }

  func testNonStringNulDescriptionRoundTripsAndNativeBindLimitPreservesCommittedData() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let text = "prefix\u{0}suffix"
    try store.withDatabase { database in
      XCTAssertEqual(sqlite3_exec(database, "CREATE TABLE boundary (id INTEGER PRIMARY KEY, value TEXT)", nil, nil, nil), SQLITE_OK)
      var statement: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(database, "INSERT INTO boundary VALUES (?1, ?2)", -1, &statement, nil), SQLITE_OK)
      let insert = try XCTUnwrap(statement)
      defer { sqlite3_finalize(insert) }
      try store.bind(1, at: 1, to: insert, database: database)
      try store.bind(NativeTextDescription(description: text), at: 2, to: insert, database: database)
      XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
    }
    try store.withDatabase { database in
      var statement: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(database, "UPDATE boundary SET value=?2 WHERE id=?1", -1, &statement, nil), SQLITE_OK)
      let update = try XCTUnwrap(statement)
      defer { sqlite3_finalize(update) }
      let oldLimit = sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 32)
      defer { sqlite3_limit(database, SQLITE_LIMIT_LENGTH, oldLimit) }
      XCTAssertEqual(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
      defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
      try store.bind(1, at: 1, to: update, database: database)
      XCTAssertThrowsError(
        try store.bind(NativeTextDescription(description: String(repeating: "x", count: 64)), at: 2, to: update, database: database)
      ) { error in
        let wrapped = error as NSError
        XCTAssertEqual(wrapped.domain, "SessionLogbook.SQLite")
        XCTAssertEqual(wrapped.code, Int(SQLITE_TOOBIG))
        XCTAssertEqual(wrapped.localizedDescription, "Could not bind database value at parameter 2: string or blob too big")
        let cause = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(cause?.domain, "SessionLogbook.SQLite")
        XCTAssertEqual(cause?.code, Int(SQLITE_TOOBIG))
        XCTAssertEqual(cause?.localizedDescription, "string or blob too big")
      }
    }
    try store.withDatabase { database in
      var statement: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT value FROM boundary WHERE id=1", -1, &statement, nil), SQLITE_OK)
      let select = try XCTUnwrap(statement)
      defer { sqlite3_finalize(select) }
      XCTAssertEqual(sqlite3_step(select), SQLITE_ROW)
      let bytes = try XCTUnwrap(sqlite3_column_text(select, 0))
      XCTAssertEqual(Data(bytes: bytes, count: Int(sqlite3_column_bytes(select, 0))), Data(text.utf8))
    }
  }
}
