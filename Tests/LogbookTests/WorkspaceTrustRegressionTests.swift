import CSQLite
import Darwin
import Foundation
import XCTest

@testable import LogbookCore
@testable import LogbookMCP

// The lock protects all reads and writes of the stored values shared with worker callbacks.
private final class LockedValues<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Value] = []
  func append(_ value: Value) { lock.withLock { stored.append(value) } }
  var values: [Value] { lock.withLock { stored } }
}

// The lock owns the virtual instant read and advanced from competing observation callbacks.
private final class LockedObservationInstant: @unchecked Sendable {
  private let lock = NSLock()
  private var instant = ContinuousClock().now
  func now() -> ContinuousClock.Instant { lock.withLock { instant } }
  func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

// The single test thread owns this FULLMUTEX SQLite handle and releases its lease before deinit closes it.
private final class CycleSQLiteLease: @unchecked Sendable {
  private var database: OpaquePointer?
  init(databaseURL: URL) throws {
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
      throw NSError(domain: "CycleSQLiteLease", code: 1)
    }
  }
  func begin() -> Int32 {
    guard let database else { return SQLITE_MISUSE }
    return sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil)
  }
  func rollback() { if let database { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) } }
  deinit {
    rollback()
    if let database { sqlite3_close(database) }
  }
}

final class WorkspaceTrustRegressionTests: XCTestCase {
  func testDefaultCheckoutCaptureUsesOpenedCheckoutAfterPathReplacement() throws {
    let directory = try makeTemporaryDirectory(prefix: "CheckoutDefaultCapture")
    defer { try? FileManager.default.removeItem(at: directory) }
    let checkout = directory.appendingPathComponent("checkout")
    let moved = directory.appendingPathComponent("moved")
    try initializeRepository(at: checkout, branch: "original")
    let owned = try OwnedDirectory.open(path: checkout.path)
    try FileManager.default.moveItem(at: checkout, to: moved)
    try initializeRepository(at: checkout, branch: "replacement")
    let query = GitCheckoutQuery(ownedDirectory: owned, arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout: 2)
    let output = try GitCheckoutDiscovery(runtime: fixtureRuntime).capture(query)
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "original")
  }
  func testHeadSnapshotComparesModernEpochNanosecondsIndependently() throws {
    let directory = try makeTemporaryDirectory(prefix: "HeadNanoseconds")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    for changedField in ["stable", "mtime", "ctime"] {
      let reads = LockedValues<Int>()
      let discovery = GitCheckoutDiscovery(
        runtime: fixtureRuntime,
        headInformation: { opened in
          guard var information = try opened.information(named: "HEAD") else { return nil }
          reads.append(1)
          information.st_mtimespec.tv_sec = 1_700_000_000
          information.st_mtimespec.tv_nsec = 100
          information.st_ctimespec.tv_sec = 1_700_000_000
          information.st_ctimespec.tv_nsec = 100
          if reads.values.count == 2 {
            if changedField == "mtime" { information.st_mtimespec.tv_nsec += 1 }
            if changedField == "ctime" { information.st_ctimespec.tv_nsec += 1 }
          }
          return information
        })
      let checkout = try discovery.activityCheckout(
        at: repository.path, inside: directory.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      XCTAssertEqual(reads.values.count, 2, changedField)
      if changedField == "stable" { XCTAssertEqual(checkout?.branch, "main") } else { XCTAssertNil(checkout, changedField) }
    }
  }

  func testAscendedNonrepositoryReplacementWithholdsHookAndHistoricalCheckout() throws {
    for historical in [false, true] {
      for replacedAncestor in [false, true] {
        let directory = try makeTemporaryDirectory(prefix: "CycleElevenAscent")
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = directory.appendingPathComponent("repo")
        let ancestor = repository.appendingPathComponent("middle")
        let starting = ancestor.appendingPathComponent("start")
        try initializeRepository(at: repository)
        try FileManager.default.createDirectory(at: starting, withIntermediateDirectories: true)
        let control = GitCheckoutDiscovery(runtime: fixtureRuntime)
        let budget = ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)
        XCTAssertEqual(try control.checkout(at: starting.path, inside: directory.path, budget: budget)?.branch, "main")
        XCTAssertEqual(try control.activityCheckout(at: starting.path, inside: directory.path, budget: budget)?.branch, "main")
        let target = replacedAncestor ? ancestor : starting
        let moved = repository.appendingPathComponent(replacedAncestor ? "moved-middle" : "moved-start")
        let references = LockedValues<Int>()
        let capture = control.capture
        let discovery = GitCheckoutDiscovery(
          runtime: fixtureRuntime,
          capture: { query in
            let output = try capture(query)
            if query.arguments.first == "symbolic-ref" {
              references.append(1)
              if references.values.count == (historical ? 2 : 1) {
                try? FileManager.default.moveItem(at: target, to: moved)
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
              }
            }
            return output
          })
        let result =
          historical
          ? try discovery.activityCheckout(
            at: starting.path, inside: directory.path,
            budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
          : try discovery.checkout(
            at: starting.path, inside: directory.path,
            budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
        XCTAssertNil(result, "historical=\(historical), ancestor=\(replacedAncestor)")
      }
    }
  }

  func testConcurrentRequiredColumnUpgradeRechecksUnderWriteLease() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup.prepare()
    try runSQLite(databaseURL: setup.databaseURL, sql: "ALTER TABLE workspaces DROP COLUMN requires_reselection;")
    let arrived = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let additions = LockedValues<Int>()
    let competingStatuses = LockedValues<Int32>()
    let outcomes = LockedValues<String>()
    let hooks = LogbookStoreTestHooks(
      columnMissing: { table, column in
        guard table == "workspaces", column == "requires_reselection" else { return }
        arrived.signal()
        _ = release.wait(timeout: .now() + 8)
      },
      columnAdding: { table, column in
        guard table == "workspaces", column == "requires_reselection" else { return }
        additions.append(1)
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(setup.databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        if opened == SQLITE_OK, let handle {
          competingStatuses.append(sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil))
          sqlite3_close(handle)
        } else {
          competingStatuses.append(opened)
          if let handle { sqlite3_close(handle) }
        }
      })
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL, testHooks: hooks)
    let group = DispatchGroup()
    for _ in 0..<2 {
      group.enter()
      DispatchQueue.global().async {
        do {
          try store.prepare();
          outcomes.append("success")
        } catch { outcomes.append(error.localizedDescription) }
        group.leave()
      }
    }
    XCTAssertEqual(arrived.wait(timeout: .now() + 5), .success)
    XCTAssertEqual(arrived.wait(timeout: .now() + 5), .success)
    release.signal()
    release.signal()
    XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
    XCTAssertEqual(outcomes.values, ["success", "success"])
    XCTAssertEqual(additions.values.count, 1)
    XCTAssertEqual(competingStatuses.values, [SQLITE_BUSY])
    XCTAssertTrue(try runSQLite(databaseURL: setup.databaseURL, sql: "PRAGMA table_info(workspaces);").contains("requires_reselection"))
    XCTAssertTrue(try store.listWorkspaces().isEmpty)
  }

  func testCurrentSchemaReadSkipsRequiredColumnWriteLease() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let lease = try CycleSQLiteLease(databaseURL: store.databaseURL)
    defer { lease.rollback() }
    XCTAssertEqual(lease.begin(), SQLITE_OK)
    let started = DispatchSemaphore(value: 0)
    let finished = DispatchGroup()
    let outcomes = LockedValues<String>()
    finished.enter()
    DispatchQueue.global().async {
      started.signal()
      do { outcomes.append("workspaces=\(try store.listWorkspaces().count)") } catch { outcomes.append(error.localizedDescription) }
      finished.leave()
    }
    XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
    let completedUnderLease = finished.wait(timeout: .now() + 2)
    lease.rollback()
    XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
    XCTAssertEqual(completedUnderLease, .success)
    XCTAssertEqual(outcomes.values, ["workspaces=0"])
  }

  func testBusyWaitStopsAfterVirtualDeadlineAndRequestsOnlyRemainingDelay() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try setup.addWorkspace(path: directory.path)
    let claim = try registerWork(in: setup, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let clock = LockedObservationInstant()
    let waits = LockedValues<Int32>()
    let entries = LockedValues<Int>()
    let lease = try CycleSQLiteLease(databaseURL: setup.databaseURL)
    defer { lease.rollback() }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now, busyHandlerEntered: { entries.append(1) },
        busyWait: { milliseconds in
          waits.append(milliseconds);
          clock.advance(by: .milliseconds(20))
        }),
      activityCheckoutHook: {
        clock.advance(by: .milliseconds(2_997))
        XCTAssertEqual(lease.begin(), SQLITE_OK)
      })
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)) { error in
      XCTAssertTrue(error.localizedDescription.contains("Harness activity observation timed out"))
    }
    XCTAssertEqual(waits.values.count, 1)
    XCTAssertTrue(waits.values.allSatisfy { $0 >= 0 && $0 <= 3 })
    XCTAssertEqual(entries.values.count, 1)
    XCTAssertNil(try setup.item(id: claim.id).harnessActivityAt)
  }

  func testLoadingTheConfigurationSharesTheObservationDeadline() throws {
    for (wait, isInTime) in [(Duration.milliseconds(10), true), (.seconds(3), false)] {
      let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      let repository = directory.appendingPathComponent("repo")
      try initializeRepository(at: repository)
      let workspace = try setup.addWorkspace(path: directory.path)
      let claim = try registerWork(in: setup, sessionID: "owner", repositoryPath: repository.path, branch: "main")
      try setup.fixtureConfiguration.update(for: setup) { _ in [.setWorkspace(workspace.name, .name("renamed"))] }
      let clock = LockedObservationInstant()
      let waits = LockedValues<Int32>()
      let lease = try CycleSQLiteLease(databaseURL: setup.databaseURL)
      defer { lease.rollback() }
      XCTAssertEqual(lease.begin(), SQLITE_OK)
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: setup.databaseURL,
        observationOptions: ActivityObservationOptions(
          runtime: fixtureRuntime, timeSource: clock.now,
          busyWait: { milliseconds in
            waits.append(milliseconds)
            clock.advance(by: wait)
            lease.rollback()
          }))
      let observe = {
        try store.observeActivity(
          sessionID: "owner", harness: "codex", workingDirectory: repository.path, loading: setup.fixtureConfiguration)
      }
      if isInTime {
        XCTAssertEqual(try observe().map(\.id), [claim.id])
        XCTAssertEqual(try setup.listWorkspaces().map(\.name), ["renamed"])
      } else {
        XCTAssertThrowsError(try observe()) { XCTAssertTrue($0.localizedDescription.contains("observation timed out"), "\($0)") }
        XCTAssertNil(try setup.item(id: claim.id).harnessActivityAt)
      }
      XCTAssertEqual(waits.values.count, 1)
    }
  }

  func testObservingThroughTheServerLoadsTheConfigurationWithinTheDeadline() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let workspace = try setup.addWorkspace(path: directory.path)
    try setup.fixtureConfiguration.update(for: setup) { _ in [.setWorkspace(workspace.name, .name("renamed"))] }
    let clock = LockedObservationInstant()
    let ordinaryRetries = LockedValues<Int32>()
    let lease = try CycleSQLiteLease(databaseURL: setup.databaseURL)
    defer { lease.rollback() }
    XCTAssertEqual(lease.begin(), SQLITE_OK)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      observationOptions: ActivityObservationOptions(runtime: fixtureRuntime, timeSource: clock.now, busyWait: { _ in lease.rollback() }),
      testHooks: LogbookStoreTestHooks(rawRetry: { _, milliseconds in
        ordinaryRetries.append(milliseconds)
        lease.rollback()
      }))
    var server = MCPServer(
      store: store, environment: [:], now: fixtureRuntime.now, discovery: GitDiscovery(runtime: fixtureRuntime),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(), writeResponse: { _ in }, serverVersion: "0.0.0")
    let request: [String: Any] = [
      "jsonrpc": "2.0", "id": 1, "method": "tools/call",
      "params": [
        "name": "observe_activity", "arguments": ["sessionId": "owner", "harness": "codex", "workingDirectory": repository.path],
      ],
    ]
    server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
    XCTAssertEqual(try setup.listWorkspaces().map(\.name), ["renamed"])
    XCTAssertTrue(ordinaryRetries.values.isEmpty, "Only a wait outside the observation budget gets as far as a retry")
  }

  func testMigrationRollbackAfterClaimDeletionPreservesIdentityAndGrants() throws {
    let directory = try makeTemporaryDirectory(prefix: "CycleElevenMigration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("migration.sqlite3")
    let repositoryURL = directory.appendingPathComponent("repository")
    try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
    let repository = URL(fileURLWithPath: canonicalPath(repositoryURL))
    guard repository.path.hasPrefix("/private/var/") else {
      return XCTFail(
        "The fixture needs the temporary directory under macOS's fixed /var alias, but the repository inside it is \(repository.path)")
    }
    let alias = String(repository.path.dropFirst("/private".count))
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    try store.prepare()
    try runSQLite(
      databaseURL: databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, sort_order, requires_reselection)
        VALUES ('canonical-root', '\(repository.path)', 'repository', 10, 0, 0),
               ('alias-root', '\(alias)', 'alias', 20, 1, 0);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          check_status, status, created_at, updated_at, heartbeat_at, harness_activity_at)
        VALUES ('old', 'owner', 'codex', '\(repository.path)', 'repository', 'Old', 'feature', 'Old details',
          'unknown', 'active', 10, 100, 400, 250),
               ('new', 'owner', 'codex', '\(alias)', 'alias', 'Latest', 'feature', 'Latest details',
          'passing', 'waiting', 20, 200, 200, 350);
        PRAGMA user_version = 0;
        CREATE TRIGGER fail_after_claim_delete BEFORE UPDATE OF repository_path ON work_items
        WHEN NEW.id = 'new' AND (SELECT COUNT(*) FROM work_items WHERE id = 'old') = 0
        BEGIN SELECT RAISE(ABORT, 'migration failed after deletion'); END;
        """)
    let before = try migrationSnapshot(databaseURL)
    XCTAssertThrowsError(try store.prepare()) { error in
      XCTAssertTrue(error.localizedDescription.contains("migration failed after deletion"))
    }
    XCTAssertEqual(try migrationSnapshot(databaseURL), before)
    try runSQLite(databaseURL: databaseURL, sql: "DROP TRIGGER fail_after_claim_delete;")
    try store.prepare()
    let claims = try store.list()
    XCTAssertEqual(claims.map(\.id), ["new"])
    XCTAssertEqual(macOSRootAlias(try XCTUnwrap(claims.first?.repositoryPath)), repository.path)
    XCTAssertEqual(claims.first?.summary, "Latest details")
    XCTAssertEqual(claims.first?.heartbeatAt.timeIntervalSince1970, 400)
    XCTAssertEqual(claims.first?.harnessActivityAt?.timeIntervalSince1970, 350)
    XCTAssertEqual(try store.listWorkspaces().map(\.id), ["canonical-root"])
    XCTAssertEqual(
      try runSQLite(databaseURL: databaseURL, sql: "PRAGMA user_version;").trimmingCharacters(in: .whitespacesAndNewlines), "2")
  }

  func testRegistrationSnapshotSeesMaximumHeartbeatBeforeDeliberateRenewal() throws {
    let directory = try makeTemporaryDirectory(prefix: "CycleElevenHeartbeat")
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let setup = LogbookStore(runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 100) }), databaseURL: databaseURL)
    _ = try setup.addWorkspace(path: selected.path)
    let canonical = try registerWork(in: setup, sessionID: "owner", repositoryPath: repository.path, branch: "feature")
    _ = try setup.addWorkspace(path: alias.path)
    try runSQLite(
      databaseURL: databaseURL,
      sql: """
        UPDATE work_items SET heartbeat_at = 400 WHERE id = '\(canonical.id)';
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('later-detail', 'owner', 'codex', '\(alias.path)', 'alias', 'Latest', 'feature', 'Latest detail',
          'unknown', 'active', 200, 200, 200);
        """)
    let snapshot = LockedValues<Double>()
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 500) }), databaseURL: databaseURL,
      testHooks: LogbookStoreTestHooks(registrationConverged: { snapshot.append($0.heartbeatAt.timeIntervalSince1970) }))
    let renewed = try registerWork(in: store, sessionID: "owner", repositoryPath: alias.path, branch: "feature")
    XCTAssertEqual(snapshot.values, [400])
    XCTAssertEqual(renewed.id, "later-detail")
    XCTAssertEqual(renewed.heartbeatAt.timeIntervalSince1970, 500)
  }

  func testKnownSessionOwnsActivityDespiteCompetingPathClaimAndUnknownObserverIsAmbiguous() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 2_000_000_000))
    let (store, directory) = try makeTemporaryStore(now: { clock() })
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let workspace = try store.addWorkspace(path: directory.path)
    let owner = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    clock.set(Date(timeIntervalSince1970: 2_000_000_010))
    let competitor = try registerWork(in: store, sessionID: "competitor", repositoryPath: repository.path, branch: "main")
    clock.set(Date(timeIntervalSince1970: 2_000_000_020))
    let committed = try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)
    XCTAssertEqual(committed.map(\.id), [owner.id])
    XCTAssertNotNil(try store.item(id: owner.id).harnessActivityAt)
    XCTAssertNil(try store.item(id: competitor.id).harnessActivityAt)
    let beforeRefusal = try store.list()
    XCTAssertEqual(beforeRefusal.map(\.id), [competitor.id, owner.id])
    XCTAssertEqual(
      beforeRefusal.map(\.updatedAt), [Date(timeIntervalSince1970: 2_000_000_010), Date(timeIntervalSince1970: 2_000_000_000)])
    XCTAssertTrue(
      try store.observeActivity(sessionID: "unknown", harness: "codex", workingDirectory: repository.path, fallbackSessionID: "competitor")
        .isEmpty, "competing native fallback owners")
    XCTAssertEqual(try store.list(), beforeRefusal, "refusal preserves durable snapshots")
    let uniqueRepository = directory.appendingPathComponent("unique")
    try initializeRepository(at: uniqueRepository)
    clock.set(Date(timeIntervalSince1970: 2_000_000_030))
    let unique = try registerWork(in: store, sessionID: "competitor", repositoryPath: uniqueRepository.path, branch: "main")
    clock.set(Date(timeIntervalSince1970: 2_000_000_040))
    let adopted = try store.observeActivity(
      sessionID: "unknown", harness: "codex", workingDirectory: uniqueRepository.path, fallbackSessionID: "competitor")
    XCTAssertEqual(adopted.map(\.id), [unique.id])
    XCTAssertEqual(adopted.map(\.sessionID), ["unknown"])
    XCTAssertEqual(adopted.map(\.harnessActivityAt), [Date(timeIntervalSince1970: 2_000_000_040)])
    XCTAssertEqual(try store.item(id: owner.id), beforeRefusal[1])
    XCTAssertEqual(try store.item(id: competitor.id), beforeRefusal[0])
    let observedAt = Date(timeIntervalSince1970: 2_000_000_100)
    let known = DetectedHarnessActivity(
      sessionID: "owner", harness: "codex", workingDirectory: owner.repositoryPath, branch: "main", activityAt: observedAt,
      verifiedCheckout: verifiedCheckout(path: owner.repositoryPath, branch: "main", activityAt: observedAt))
    let inferred = ActivityReconciler().merge(
      items: [owner, competitor], discoveries: [], harnessActivity: [known], workspaces: [workspace],
      evaluatedAt: observedAt.addingTimeInterval(60))
    XCTAssertEqual(inferred.first { $0.id == owner.id }?.observedActivityAt, observedAt)
    XCTAssertNil(inferred.first { $0.id == competitor.id }?.observedActivityAt)
    let unknown = DetectedHarnessActivity(
      sessionID: "unknown", harness: "codex", workingDirectory: owner.repositoryPath, branch: "main", activityAt: observedAt,
      verifiedCheckout: verifiedCheckout(path: owner.repositoryPath, branch: "main", activityAt: observedAt))
    XCTAssertTrue(
      ActivityReconciler().merge(
        items: [owner, competitor], discoveries: [], harnessActivity: [unknown], workspaces: [workspace],
        evaluatedAt: observedAt.addingTimeInterval(60)
      ).allSatisfy { $0.observedActivityAt == nil })
  }

  func testEnumeratedHarnessEntryDisappearsWithDiagnosticAndSiblingActivity() throws {
    let fixture = try makeHarnessFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let missing = fixture.sessions.appendingPathComponent("a-missing.jsonl")
    let valid = fixture.sessions.appendingPathComponent("z-valid.jsonl")
    let date = fixtureRuntime.now()
    try writeSession("missing", repository: fixture.repository, to: missing, date: date)
    try writeSession("valid", repository: fixture.repository, to: valid, date: date)
    var discovery = fixture.discovery
    discovery.entryWillInspect = { entry in if entry.path == missing.path { try? FileManager.default.removeItem(at: entry) } }
    let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-1))
    XCTAssertEqual(scan.items.map(\.sessionID), ["valid"])
    XCTAssertTrue(scan.diagnostics.contains("Entry changed during harness scan: \(missing.path)"), "\(scan.diagnostics)")
  }

  func testOpenedHarnessFileOwnsTranscriptAndModificationDateAfterPathSwap() throws {
    let fixture = try makeHarnessFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let file = fixture.sessions.appendingPathComponent("session.jsonl")
    let moved = fixture.directory.appendingPathComponent("opened-original.jsonl")
    let originalDate = fixtureRuntime.now()
    let replacementDate = Date(timeIntervalSince1970: 100)
    let replacement = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"replacement\",\"cwd\":\"/outside\"}}\n".utf8)
    try writeSession("original", repository: fixture.repository, to: file, date: originalDate)
    let original = try Data(contentsOf: file)
    let swaps = LockedValues<String>()
    var discovery = fixture.discovery
    discovery.sessionFileOpened = { entry in
      guard entry.path == file.path else { return }
      do {
        try FileManager.default.moveItem(at: file, to: moved)
        try replacement.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: replacementDate], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: moved), original)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, replacementDate)
        swaps.append(entry.path)
      } catch { XCTFail("Opened-file swap setup failed: \(error)") }
    }
    let scan = discovery.scan(in: [fixture.workspace], since: originalDate.addingTimeInterval(-1))
    XCTAssertEqual(swaps.values, [file.path])
    XCTAssertEqual(try Data(contentsOf: moved), original)
    XCTAssertEqual(try Data(contentsOf: file), replacement)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, replacementDate)
    XCTAssertEqual(scan.items.map(\.sessionID), ["original"])
    XCTAssertEqual(try XCTUnwrap(scan.items.first?.activityAt).timeIntervalSince1970, originalDate.timeIntervalSince1970, accuracy: 1)
  }

  func testHarnessEntryNativeMetadataFailureHasExactDiagnosticAndValidSibling() throws {
    let fixture = try makeHarnessFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let failed = fixture.sessions.appendingPathComponent("a-failed.jsonl")
    let valid = fixture.sessions.appendingPathComponent("z-valid.jsonl")
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try writeSession("failed", repository: fixture.repository, to: failed, date: date)
    try writeSession("valid", repository: fixture.repository, to: valid, date: date)
    let owned = try OwnedDirectory.open(path: fixture.sessions.path)
    var original = stat()
    XCTAssertEqual(fstat(owned.descriptor, &original), 0)
    let permissions = original.st_mode & 0o777
    defer { XCTAssertEqual(fchmod(owned.descriptor, permissions), 0, "restore session directory permissions") }
    let failures = LockedValues<String>()
    let inspected = LockedValues<String>()
    var discovery = fixture.discovery
    discovery.activityCheckout = { path, _, _ in verifiedCheckout(path: path, branch: "main", activityAt: date) }
    discovery.enumerateDirectory = { directory in
      let entries = try directory.entries()
      if directory.url.path == fixture.sessions.path { XCTAssertEqual(entries, [failed.lastPathComponent, valid.lastPathComponent]) }
      return entries
    }
    discovery.entryWillInspect = { entry in
      inspected.append(entry.path)
      if entry.path == failed.path {
        XCTAssertEqual(fchmod(owned.descriptor, 0o600), 0, "remove native search permission")
        var information = stat()
        let status = fstatat(owned.descriptor, failed.lastPathComponent, &information, AT_SYMLINK_NOFOLLOW)
        let errorNumber = errno
        XCTAssertEqual(status, -1, "native fstatat setup must fail")
        XCTAssertEqual(errorNumber, EACCES, "native non-ENOENT setup")
        do {
          _ = try owned.information(named: failed.lastPathComponent)
          XCTFail("Owned metadata setup must throw native EACCES")
        } catch {
          assertNativePOSIXRefusal(error, code: EACCES, operation: "Inspect child \(failed.lastPathComponent) in \(fixture.sessions.path)")
          failures.append("Could not inspect harness entry \(failed.path): \(error.localizedDescription)")
        }
      } else if entry.path == valid.path {
        XCTAssertEqual(fchmod(owned.descriptor, permissions), 0, "restore before valid sibling")
      }
    }
    let scan = discovery.scan(in: [fixture.workspace], since: date.addingTimeInterval(-1))
    XCTAssertEqual(inspected.values, [failed.path, valid.path])
    XCTAssertEqual(failures.values.count, 1, "proved native metadata failure")
    XCTAssertEqual(scan.diagnostics, failures.values, "exact native entry diagnostic")
    XCTAssertEqual(scan.items.map(\.id), ["codex:valid"])
    XCTAssertEqual(scan.items.map(\.activityAt), [date])
    var restored = stat()
    XCTAssertEqual(fstat(owned.descriptor, &restored), 0)
    XCTAssertEqual(restored.st_mode & 0o777, permissions)
  }

  func testFailedWorktreeInventoryRetainsDefaultAndMergedMetadataOnly() throws {
    let directory = try makeTemporaryDirectory(prefix: "CycleElevenWorktrees")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/merged"], at: repository)
    let root = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now())
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      if query.arguments.prefix(2) == ["worktree", "list"] {
        return SubprocessOutput(status: 19, standardOutput: Data(), standardError: Data())
      }
      return try capture(query)
    }
    let failed = discovery.scanFolders(in: [root])
    XCTAssertEqual(Set(failed.items.map(\.branch)), Set(["main", "feature/merged"]))
    XCTAssertTrue(failed.items.allSatisfy { !$0.isDirty && $0.workingTreeActivityAt == nil })
    XCTAssertTrue(failed.diagnostics.contains("Git worktree failed in \(repository.path) (exit 19)"))
    discovery.capture = { query in
      if query.arguments.prefix(2) == ["worktree", "list"] {
        return SubprocessOutput(status: 0, standardOutput: Data(), standardError: Data())
      }
      return try capture(query)
    }
    let empty = discovery.scanFolders(in: [root])
    XCTAssertEqual(Set(empty.items.map(\.branch)), Set(["main", "feature/merged"]))
    XCTAssertTrue(empty.diagnostics.contains { $0.contains("worktree inventory") }, "\(empty.diagnostics)")
  }

  func testChangedNonrepositoryAncestorDiscardsNestedSubtreeButKeepsSibling() throws {
    let directory = try makeTemporaryDirectory(prefix: "CycleElevenNested")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("root")
    let ancestor = root.appendingPathComponent("a-ancestor")
    let nested = ancestor.appendingPathComponent("repo")
    let valid = root.appendingPathComponent("z-valid")
    let moved = directory.appendingPathComponent("moved")
    try initializeRepository(at: nested)
    try initializeRepository(at: valid)
    try Data().write(to: ancestor.appendingPathComponent("z-trigger"))
    XCTAssertEqual(try GitDiscovery(runtime: fixtureRuntime).repositories(below: root), ["a-ancestor/repo", "z-valid"])
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.entryWillInspect = { entry in
      guard entry.path == ancestor.appendingPathComponent("z-trigger").path else { return }
      try? FileManager.default.moveItem(at: ancestor, to: moved)
      try? FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
    }
    XCTAssertEqual(try discovery.repositories(below: root), ["z-valid"])
  }

  private struct HarnessFixture {
    let directory: URL
    let repository: URL
    let sessions: URL
    let workspace: WorkspaceRoot
    let discovery: HarnessActivityDiscovery
  }

  private func migrationSnapshot(_ databaseURL: URL) throws -> String {
    let version = try runSQLite(databaseURL: databaseURL, sql: "PRAGMA user_version;")
    let workspaces = try runSQLite(databaseURL: databaseURL, sql: "SELECT * FROM workspaces ORDER BY id;")
    let aliases = try runSQLite(databaseURL: databaseURL, sql: "SELECT * FROM workspace_aliases ORDER BY path;")
    let claims = try runSQLite(databaseURL: databaseURL, sql: "SELECT * FROM work_items ORDER BY id;")
    return version + workspaces + aliases + claims
  }

  private func makeHarnessFixture() throws -> HarnessFixture {
    let directory = try makeTemporaryDirectory(prefix: "CycleElevenHarness")
    let repository = directory.appendingPathComponent("workspace/repo")
    let sessions = directory.appendingPathComponent("sessions")
    let claude = directory.appendingPathComponent("claude")
    try initializeRepository(at: repository)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
    return HarnessFixture(
      directory: directory, repository: repository, sessions: sessions,
      workspace: WorkspaceRoot(
        id: "workspace", path: directory.appendingPathComponent("workspace").path, name: "workspace", addedAt: fixtureRuntime.now()),
      discovery: HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: sessions, claudeProjectsURL: claude))
  }

  private func writeSession(_ id: String, repository: URL, to file: URL, date: Date) throws {
    try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"cwd\":\"\(repository.path)\"}}\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
  }
}
