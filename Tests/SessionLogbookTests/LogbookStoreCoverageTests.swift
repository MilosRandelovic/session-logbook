import CSQLite
import Foundation
import XCTest

@testable import LogbookCore

// The connection stays open until each observation has returned; deinit releases its lock and handle.
final class ObservationSQLiteLock: @unchecked Sendable {
  private var database: OpaquePointer?

  init(
    databaseURL: URL, failedOpenCreated: ((_ handle: OpaquePointer) -> Void)? = nil,
    failedOpenClosed: ((_ handle: OpaquePointer, _ result: Int32) -> Void)? = nil
  ) throws {
    let result = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    guard result == SQLITE_OK else {
      let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
      let error = NSError(domain: "ObservationSQLiteLock", code: Int(result), userInfo: [NSLocalizedDescriptionKey: message])
      if let database {
        failedOpenCreated?(database)
        let closeResult = sqlite3_close(database)
        failedOpenClosed?(database, closeResult)
        self.database = nil
      }
      throw contextualError(error, operation: "Open observation lock at \(databaseURL.path)")
    }
  }

  func execute(_ sql: String) throws {
    guard let database else { throw NSError(domain: "ObservationSQLiteLock", code: 2) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
      throw NSError(
        domain: "ObservationSQLiteLock", code: Int(sqlite3_errcode(database)),
        userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
    }
  }

  deinit {
    if let database {
      sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
      sqlite3_close(database)
    }
  }
}

// The lock protects the virtual instant and query log shared with injected callbacks.
private final class VirtualObservationClock: @unchecked Sendable {
  private let lock = NSLock()
  private var instant = ContinuousClock().now
  private var recordedQueries: [GitCheckoutQuery] = []
  private var readsBeforeExpiry: Int?
  private var readCount = 0
  private var markedReadCount: Int?
  private var busyHandlerCount = 0

  func now() -> ContinuousClock.Instant {
    lock.withLock {
      readCount += 1
      if let readsBeforeExpiry {
        if readsBeforeExpiry == 0 {
          instant = instant.advanced(by: .seconds(3.1))
          self.readsBeforeExpiry = nil
        } else {
          self.readsBeforeExpiry = readsBeforeExpiry - 1
        }
      }
      return instant
    }
  }
  func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
  func expireAfterNextRead() { lock.withLock { readsBeforeExpiry = 1 } }
  func expire(afterReads count: Int) { lock.withLock { readsBeforeExpiry = count } }
  func markAfterGit() { lock.withLock { markedReadCount = readCount } }
  var readsAfterGit: Int { lock.withLock { readCount - (markedReadCount ?? readCount) } }
  func expireInBusyHandler() {
    lock.withLock {
      busyHandlerCount += 1
      instant = instant.advanced(by: .seconds(3.1))
    }
  }
  var busyHandlerCalls: Int { lock.withLock { busyHandlerCount } }
  func record(_ query: GitCheckoutQuery) { lock.withLock { recordedQueries.append(query) } }
  var queries: [GitCheckoutQuery] { lock.withLock { recordedQueries } }
}

// Store hooks and SQLite's synchronous profile callback share this state under the lock; the connection owns callback lifetime.
private final class MigrationCompletionProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var indexEntries = 0
  private var completions = 0
  let clock: VirtualObservationClock
  init(clock: VirtualObservationClock) { self.clock = clock }
  var completionCount: Int { lock.withLock { completions } }
  func beforeExecution(database: OpaquePointer, sql: String) {
    guard sql.hasPrefix("CREATE UNIQUE INDEX IF NOT EXISTS idx_work_identity") else { return }
    let entry = lock.withLock {
      indexEntries += 1;
      return indexEntries
    }
    guard entry == 2 else { return }
    XCTAssertEqual(sqlite3_get_autocommit(database), 1, "Migration's native COMMIT must precede final index repair")
    XCTAssertEqual(
      sqlite3_trace_v2(
        database, UInt32(SQLITE_TRACE_PROFILE),
        { event, context, statement, _ in
          guard event == UInt32(SQLITE_TRACE_PROFILE), let context, let statement else { return 0 }
          let probe = Unmanaged<MigrationCompletionProbe>.fromOpaque(context).takeUnretainedValue()
          guard let sql = sqlite3_sql(OpaquePointer(statement)),
            String(cString: sql).hasPrefix("CREATE UNIQUE INDEX IF NOT EXISTS idx_work_identity")
          else { return 0 }
          probe.lock.withLock { probe.completions += 1 }
          probe.clock.advance(by: .seconds(3.1))
          return 0
        }, Unmanaged.passUnretained(self).toOpaque()), SQLITE_OK)
  }
}

// Contenders share observations under the lock; both connections remain open through their upgrade hooks.
private final class ClaimUpgradeProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var claimConnections: Set<UInt> = []
  private var writes: [String: Int] = [:]

  func read(database: OpaquePointer, kind: LogbookStoreReadKind) {
    guard case .items = kind else { return }
    lock.withLock { _ = claimConnections.insert(UInt(bitPattern: database)) }
  }

  func execute(database: OpaquePointer, sql: String) {
    let operation: String
    if sql == "DROP INDEX IF EXISTS idx_work_identity" {
      operation = "drop"
    } else if sql == "PRAGMA user_version = 2" {
      operation = "version"
    } else if sql.hasPrefix("CREATE UNIQUE INDEX IF NOT EXISTS idx_work_identity"), sqlite3_get_autocommit(database) == 0 {
      operation = "index"
    } else {
      return
    }
    lock.withLock { writes[operation, default: 0] += 1 }
  }

  var counts: [Int] {
    lock.withLock { [claimConnections.count, writes["drop", default: 0], writes["index", default: 0], writes["version", default: 0]] }
  }
}

final class LogbookStoreCoverageTests: XCTestCase {
  func testSiteTargetedNativePrepareRefusalsPropagateWithoutPartialResultsOrMigrationWrites() throws {
    for site in ["canonicalizer", "aliases", "authorization"] {
      let (setup, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
      defer { try? FileManager.default.removeItem(at: directory) }
      let selected = directory.appendingPathComponent("selected")
      let alias = directory.appendingPathComponent("alias")
      try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
      _ = try setup.addWorkspace(path: selected.path)
      _ = try setup.addWorkspace(path: alias.path)
      _ = try registerWork(in: setup, sessionID: "owner", repositoryPath: selected.path, branch: "main")
      try runSQLite(
        databaseURL: setup.databaseURL,
        sql: """
          INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
            status, created_at, updated_at, heartbeat_at)
          VALUES ('duplicate', 'owner', 'codex', '\(alias.path)', 'alias', 'main', 'Newer', 'active', 200, 300, 400);
          PRAGMA user_version = \(site == "canonicalizer" ? 0 : 2);
          """)
      let snapshotSQL = """
        SELECT * FROM work_items ORDER BY id;
        SELECT * FROM workspaces ORDER BY id;
        SELECT * FROM workspace_aliases ORDER BY path;
        SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name;
        PRAGMA user_version;
        """
      let before = try runSQLite(databaseURL: setup.databaseURL, sql: snapshotSQL)
      let refusal = NativePrepareRefusal(site: site)
      let hooks = LogbookStoreTestHooks(
        connectionPrepared: { database in if site != "canonicalizer" { refusal.install(on: database) } },
        beforeRawExecution: { database, sql in if site == "canonicalizer", sql == "BEGIN IMMEDIATE" { refusal.install(on: database) } })
      let store = LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL, testHooks: hooks)
      XCTAssertThrowsError(
        try {
          switch site {
          case "canonicalizer": try store.prepare()
          case "aliases": _ = try store.listWorkspaces()
          default: _ = try store.repositoryPathForLookup(selected.path)
          }
        }()
      ) { error in
        guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error at \(site): \(error)") }
        XCTAssertTrue(message.contains("prohibited") || message.contains("not authorized"), "\(site): \(message)")
      }
      XCTAssertEqual(refusal.refusalCount, 1, site)
      XCTAssertEqual(try runSQLite(databaseURL: setup.databaseURL, sql: snapshotSQL), before, site)
    }
  }

  func testInitiallyExpiredObservationDoesNotCreateAbsentDatabaseParent() throws {
    let directory = try makeTemporaryDirectory(prefix: "InitiallyExpiredObservation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("absent/parent")
    let prepared = DispatchSemaphore(value: 0)
    let clock = VirtualObservationClock()
    clock.expire(afterReads: 1)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: parent.appendingPathComponent("logbook.sqlite3"),
      observationOptions: ActivityObservationOptions(runtime: fixtureRuntime, timeSource: clock.now, busyWait: fixtureRuntime.wait),
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in prepared.signal() }))
    XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: directory.path)) { error in
      XCTAssertEqual(error.localizedDescription, "Harness activity observation timed out")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.databaseURL.path))
    XCTAssertEqual(prepared.wait(timeout: .now()), .timedOut)
  }

  func testExpiryAfterMigrationPreventsPreparedCallbackAndAuthorizationBody() throws {
    let directory = try makeTemporaryDirectory(prefix: "ExpiredAfterMigration")
    defer { try? FileManager.default.removeItem(at: directory) }
    let prepared = DispatchSemaphore(value: 0)
    let authorizationEntered = DispatchSemaphore(value: 0)
    let clock = VirtualObservationClock()
    let completion = MigrationCompletionProbe(clock: clock)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"),
      observationOptions: ActivityObservationOptions(runtime: fixtureRuntime, timeSource: clock.now, busyWait: fixtureRuntime.wait),
      testHooks: LogbookStoreTestHooks(
        connectionPrepared: { _ in prepared.signal() },
        beforeReadStep: { _, kind in if case .authorization = kind { authorizationEntered.signal() } },
        beforeRawExecution: { database, sql in completion.beforeExecution(database: database, sql: sql) },
        connectionCleanup: { database, stage, _ in
          if stage == .handlersRemoved { XCTAssertEqual(sqlite3_trace_v2(database, 0, nil, nil), SQLITE_OK) }
        }))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: directory.path)) { error in
      XCTAssertEqual(error.localizedDescription, "Harness activity observation timed out")
    }
    XCTAssertEqual(prepared.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(authorizationEntered.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(completion.completionCount, 1, "Expiry must be armed by native completion of the final preparation statement")
    XCTAssertEqual(
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: "PRAGMA user_version; SELECT count(*) FROM sqlite_master WHERE type='index' AND name='idx_work_identity';"), "2\n1\n")
  }

  func testLegacyContendersRecheckClaimUpgradeUnderLeaseForVersionsZeroAndOne() throws {
    for version in [0, 1] {
      let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      _ = try setup.addWorkspace(path: directory.path)
      let repository = directory.appendingPathComponent("repo")
      let alias = directory.appendingPathComponent("alias")
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
      try runSQLite(
        databaseURL: setup.databaseURL,
        sql: """
          INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
            status, created_at, updated_at, heartbeat_at, harness_activity_at)
          VALUES ('old', 'owner', 'codex', '\(repository.path)', 'repo', 'main', 'Old', 'active', 2, 10, 90, 100),
                 ('latest', 'owner', 'codex', '\(alias.path)', 'alias', 'main', 'Latest', 'waiting', 1, 20, 30, 40);
          DROP INDEX idx_work_identity;
          CREATE UNIQUE INDEX idx_work_identity ON work_items(session_id, repository_path, branch);
          PRAGMA user_version = \(version);
          """)
      let enteredBegin = DispatchSemaphore(value: 0)
      let releaseBegin = DispatchSemaphore(value: 0)
      let completed = DispatchSemaphore(value: 0)
      let canonicalReads = DispatchSemaphore(value: 0)
      let probe = ClaimUpgradeProbe()
      let workers = DispatchGroup()
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: setup.databaseURL,
        testHooks: LogbookStoreTestHooks(
          beforeReadStep: { database, kind in
            probe.read(database: database, kind: kind)
            if case .workspaces = kind { canonicalReads.signal() }
          },
          beforeRawExecution: { database, sql in
            probe.execute(database: database, sql: sql)
            if sql == "BEGIN IMMEDIATE" {
              enteredBegin.signal()
              XCTAssertEqual(releaseBegin.wait(timeout: .now() + 5), .success)
            }
          }))
      defer {
        releaseBegin.signal()
        releaseBegin.signal()
        XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
      }
      for _ in 0..<2 {
        workers.enter()
        DispatchQueue.global().async {
          do { try store.prepare() } catch { XCTFail("Contender preparation failed: \(error)") }
          completed.signal()
          workers.leave()
        }
      }
      XCTAssertEqual(enteredBegin.wait(timeout: .now() + 5), .success)
      XCTAssertEqual(enteredBegin.wait(timeout: .now() + 5), .success)
      releaseBegin.signal()
      XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
      XCTAssertEqual(probe.counts, [1, 1, 1, 1], "Positive first-upgrader claim/drop/index/version control for version \(version)")
      releaseBegin.signal()
      XCTAssertEqual(completed.wait(timeout: .now() + 5), .success)
      XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
      XCTAssertEqual(
        probe.counts, [1, 1, 1, 1], "Joined contenders must perform one claim/drop/index/version upgrade for version \(version)")
      if version == 0 {
        XCTAssertEqual(canonicalReads.wait(timeout: .now()), .success)
        XCTAssertEqual(canonicalReads.wait(timeout: .now()), .success)
      }
      XCTAssertEqual(canonicalReads.wait(timeout: .now()), .timedOut)
      XCTAssertEqual(try runSQLite(databaseURL: setup.databaseURL, sql: "PRAGMA user_version;"), "2\n")
      XCTAssertEqual(try setup.list().map(\.id), ["latest"])
      let converged = try XCTUnwrap(setup.list().first)
      XCTAssertEqual(converged.summary, "Latest", "Latest updatedAt must select legacy survivor details for version \(version)")
      XCTAssertEqual(converged.status, .waiting)
      XCTAssertEqual(converged.repositoryPath, canonicalPath(repository))
      XCTAssertEqual(converged.createdAt.timeIntervalSince1970, 1)
      XCTAssertEqual(converged.updatedAt.timeIntervalSince1970, 20)
      XCTAssertEqual(converged.heartbeatAt.timeIntervalSince1970, 90)
      XCTAssertEqual(converged.harnessActivityAt?.timeIntervalSince1970, 100)
    }
  }

  func testClaimConvergenceBreaksEqualUpdateTiesByCreationThenIDAndKeepsClockMaxima() throws {
    for creationTie in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 1_000) })
      defer { try? FileManager.default.removeItem(at: directory) }
      let repository = directory.appendingPathComponent("repo")
      let alias = directory.appendingPathComponent("alias")
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
      _ = try store.addWorkspace(path: directory.path)
      let expectedID = creationTie ? "z-expected" : "a-expected"
      let otherID = creationTie ? "a-other" : "z-other"
      let expectedCreation = creationTie ? 100 : 200
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: """
          INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
            status, created_at, updated_at, heartbeat_at, harness_activity_at)
          VALUES ('\(otherID)', 'owner', 'codex', '\(repository.path)', 'repo', 'main', 'Other', 'active', 100, 300, 400, 60),
                 ('\(expectedID)', 'owner', 'codex', '\(alias.path)', 'alias', 'main', 'Expected', 'waiting', \(expectedCreation), 300, 50, 500);
          PRAGMA user_version = 0;
          """)
      for _ in 0..<2 {
        try store.prepare()
        let claims = try store.list()
        XCTAssertEqual(claims.count, 1)
        let claim = try XCTUnwrap(claims.first)
        XCTAssertEqual(claim.id, expectedID)
        XCTAssertEqual(claim.summary, "Expected")
        XCTAssertEqual(claim.status, .waiting)
        XCTAssertEqual(claim.repositoryPath, canonicalPath(repository))
        XCTAssertEqual(claim.createdAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(claim.updatedAt, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(claim.heartbeatAt, Date(timeIntervalSince1970: 400))
        XCTAssertEqual(claim.harnessActivityAt, Date(timeIntervalSince1970: 500))
      }
    }
  }

  func testFixedAliasWorkspaceConvergenceBreaksEqualOrderTiesByCreationThenID() throws {
    for creationTie in [false, true] {
      let (store, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 1_000) })
      defer { try? FileManager.default.removeItem(at: directory) }
      let physical = canonicalPath(directory)
      guard physical.hasPrefix("/private/var/") else {
        return XCTFail("The fixture needs the temporary directory under macOS's fixed /var alias, but it is \(physical)")
      }
      let alias = physical.replacingOccurrences(of: "/private/var/", with: "/var/")
      let expectedID = creationTie ? "a-expected" : "z-expected"
      let otherID = creationTie ? "z-other" : "a-other"
      let otherCreation = creationTie ? 100 : 200
      try store.prepare()
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: """
          INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order)
          VALUES ('\(otherID)', '\(alias)', 'Other', \(otherCreation), 600, 0),
                 ('\(expectedID)', '\(physical)', 'Expected', 100, 300, 0);
          PRAGMA user_version = 0;
          """)
      for _ in 0..<2 {
        try store.prepare()
        let workspaces = try store.listWorkspaces()
        XCTAssertEqual(workspaces.count, 1)
        let workspace = try XCTUnwrap(workspaces.first)
        XCTAssertEqual(workspace.id, expectedID)
        XCTAssertEqual(macOSRootAlias(workspace.path), physical)
        XCTAssertEqual(workspace.name, "Expected")
        XCTAssertEqual(workspace.addedAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(workspace.lastScannedAt, Date(timeIntervalSince1970: 600))
        XCTAssertEqual(workspace.aliases.map(macOSRootAlias), [physical])
        XCTAssertFalse(workspace.requiresReselection)
      }
    }
  }

  func testLegacyEmptyPullRequestURLRejectsStateAndRollsBackSummaryAndTimes() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store)
    try runSQLite(databaseURL: store.databaseURL, sql: "UPDATE work_items SET pr_url = '', pr_state = 'draft' WHERE id = '\(item.id)';")
    let before = try store.item(id: item.id)
    XCTAssertEqual(before.pullRequestURL, "")
    clock.set(Date(timeIntervalSince1970: 200))
    assertLogbookError(
      try store.update(id: item.id, status: .completed, summary: "Must roll back", pullRequestState: .merged), kind: .invalid)
    let after = try store.item(id: item.id)
    XCTAssertEqual(after.summary, before.summary)
    XCTAssertEqual(after.pullRequestState, .draft)
    XCTAssertEqual(after.updatedAt, before.updatedAt)
    XCTAssertEqual(after.heartbeatAt, before.heartbeatAt)
    XCTAssertEqual(after.closedAt, before.closedAt)
    XCTAssertEqual(after, before)
    assertLogbookError(
      try store.register(
        WorkRegistration(
          sessionID: before.sessionID, harness: before.harness, repositoryPath: before.repositoryPath, branch: before.branch,
          summary: "Must also roll back", pullRequestState: .open)), kind: .invalid)
    XCTAssertEqual(try store.item(id: item.id), before)
  }

  func testActivityObservationCanonicalizesClaudeHarnessInBothDirections() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    for (storedHarness, hookHarness) in [("claude", "claude-code"), ("claude-code", "claude")] {
      let session = storedHarness
      let claim = try registerWork(in: store, sessionID: session, harness: storedHarness, repositoryPath: repository.path, branch: "main")
      let unrelated = try registerWork(
        in: store, sessionID: "\(session)-codex", harness: "codex", repositoryPath: repository.path, branch: "main")
      clock.set(clock().addingTimeInterval(100))
      let observed = try store.observeActivity(sessionID: session, harness: hookHarness, workingDirectory: repository.path)
      XCTAssertEqual(observed.map(\.id), [claim.id])
      XCTAssertEqual(observed.first?.harnessActivityAt, clock())
      XCTAssertEqual(observed.first?.heartbeatAt, claim.heartbeatAt)
      let committed = try store.item(id: claim.id)
      XCTAssertEqual(committed.harnessActivityAt, clock())
      XCTAssertEqual(committed.heartbeatAt, claim.heartbeatAt)
      XCTAssertEqual(committed.id, claim.id)
      XCTAssertEqual(try store.item(id: unrelated.id), unrelated)
      _ = try store.update(id: claim.id, status: .completed)
    }
  }

  func testRegisterConvergesNewlyAuthorizedAliasBeforeIdentityLookup() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    let unselectedAlias = directory.appendingPathComponent("unselected-alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    try FileManager.default.createSymbolicLink(at: unselectedAlias, withDestinationURL: repository)
    _ = try store.addWorkspace(path: selected.path)
    let canonical = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature", summary: "Original")
    let inert = try registerWork(in: store, sessionID: "inert", repositoryPath: unselectedAlias.path, branch: "main")
    _ = try store.addWorkspace(path: alias.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('staged-alias', 'owner', 'codex', '\(alias.path)', 'alias', 'Project', 'feature', 'Staged',
          'unknown', 'active', 150, 200, 200);
        """)
    clock.set(Date(timeIntervalSince1970: 300))
    let renewed = try store.register(
      WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: alias.path, branch: "feature", summary: "Renewed"))
    XCTAssertEqual(renewed.id, "staged-alias")
    XCTAssertNotEqual(renewed.id, canonical.id)
    XCTAssertEqual(renewed.repositoryPath, canonicalWorkspacePath(repository.path))
    XCTAssertEqual(renewed.summary, "Renewed")
    XCTAssertEqual(renewed.createdAt.timeIntervalSince1970, 100)
    XCTAssertEqual(try store.list().filter { $0.sessionID == "owner" }.count, 1)
    XCTAssertEqual(try store.item(id: inert.id).repositoryPath, unselectedAlias.path)
  }

  func testRegisterConvergenceKeepsLatestDetailsAndIndependentClockMaxima() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let checkout = repository.appendingPathComponent("linked")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    _ = try store.addWorkspace(path: selected.path)
    let canonical = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature", summary: "Old")
    _ = try store.addWorkspace(path: alias.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        UPDATE work_items SET id = 'z-canonical', created_at = 200, heartbeat_at = 400, harness_activity_at = 250 WHERE id = '\(canonical.id)';
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          worktree_path, pr_url, pr_state, check_status, status, created_at, updated_at, heartbeat_at, harness_activity_at)
        VALUES ('a-staged-alias', 'owner', 'codex', '\(alias.path)', 'alias', 'Latest', 'feature', 'Latest details',
          '\(alias.path)/linked', 'https://github.com/acme/repo/pull/2', 'open', 'failing', 'active', 100, 300, 200, 350);
        """)
    let observedConvergence = DispatchSemaphore(value: 0)
    let registeringStore = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: store.databaseURL,
      testHooks: LogbookStoreTestHooks(registrationConverged: { item in
        XCTAssertEqual(item.id, "a-staged-alias")
        XCTAssertEqual(item.summary, "Latest details", "Latest updatedAt must select register survivor details before renewal")
        XCTAssertEqual(item.repositoryPath, canonicalWorkspacePath(repository.path))
        XCTAssertEqual(item.worktreePath, canonicalWorkspacePath(checkout.path))
        XCTAssertEqual(item.theme, "Latest")
        XCTAssertEqual(item.pullRequestURL, "https://github.com/acme/repo/pull/2")
        XCTAssertEqual(item.pullRequestState, .open)
        XCTAssertEqual(item.checkStatus, .failing)
        XCTAssertEqual(item.status, .active)
        XCTAssertEqual(item.createdAt.timeIntervalSince1970, 100)
        XCTAssertEqual(item.updatedAt.timeIntervalSince1970, 300)
        XCTAssertEqual(item.heartbeatAt.timeIntervalSince1970, 400)
        XCTAssertEqual(item.harnessActivityAt?.timeIntervalSince1970, 350)
        observedConvergence.signal()
      }))
    clock.set(Date(timeIntervalSince1970: 500))
    let converged = try registeringStore.register(
      WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: alias.path, branch: "feature", summary: "Renewed"))
    XCTAssertEqual(observedConvergence.wait(timeout: .now()), .success)
    XCTAssertEqual(converged.id, "a-staged-alias")
    XCTAssertEqual(try store.list().filter { $0.sessionID == "owner" }.count, 1)
    XCTAssertEqual(converged.repositoryPath, canonicalWorkspacePath(repository.path))
    XCTAssertEqual(converged.worktreePath, canonicalWorkspacePath(checkout.path))
    XCTAssertEqual(converged.theme, "Latest")
    XCTAssertEqual(converged.pullRequestURL, "https://github.com/acme/repo/pull/2")
    XCTAssertEqual(converged.pullRequestState, .open)
    XCTAssertEqual(converged.checkStatus, .failing)
    XCTAssertEqual(converged.harnessActivityAt?.timeIntervalSince1970, 350)
    XCTAssertEqual(converged.createdAt.timeIntervalSince1970, 100)
    XCTAssertEqual(converged.heartbeatAt.timeIntervalSince1970, 500)
  }
  func testDatabasePathThatIsADirectoryFailsToOpen() throws {
    let directory = try makeTemporaryDirectory(prefix: "LogbookOpenFailure")
    defer { try? FileManager.default.removeItem(at: directory) }
    XCTAssertThrowsError(try LogbookStore(runtime: fixtureRuntime, databaseURL: directory).prepare()) { error in
      guard case LogbookError.database = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(error.localizedDescription.contains("Could not open logbook"))
    }
  }

  func testRegisterValidatesAndNormalizesRequiredFields() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }

    let invalid: [(WorkRegistration, String)] = [
      (WorkRegistration(sessionID: " ", harness: "codex", repositoryPath: "/work/A", branch: "main", summary: "Work"), "sessionId"),
      (WorkRegistration(sessionID: "s", harness: " ", repositoryPath: "/work/A", branch: "main", summary: "Work"), "harness"),
      (WorkRegistration(sessionID: "s", harness: "codex", repositoryPath: "", branch: "main", summary: "Work"), "repositoryPath"),
      (WorkRegistration(sessionID: "s", harness: "codex", repositoryPath: "/work/A", branch: " ", summary: "Work"), "branch"),
      (WorkRegistration(sessionID: "s", harness: "codex", repositoryPath: "/work/A", branch: "main", summary: " "), "summary"),
    ]

    for (registration, field) in invalid {
      XCTAssertThrowsError(try store.register(registration)) { error in
        guard case LogbookError.invalid = error else { return XCTFail("Wrong error: \(error)") }
        XCTAssertTrue(error.localizedDescription.contains(field), "Expected \(field) error, got \(error)")
      }
    }

    let item = try store.register(
      WorkRegistration(
        sessionID: " session ", harness: " codex ", theme: " ", repositoryPath: "/work/Example", branch: " feature ", summary: " Work "))
    XCTAssertEqual(item.sessionID, "session")
    XCTAssertEqual(item.harness, "codex")
    XCTAssertEqual(item.theme, "Unsorted")
    XCTAssertEqual(item.branch, "feature")
    XCTAssertEqual(item.summary, "Work")
    XCTAssertEqual(item.repositoryName, "Example")
  }

  func testLifecycleUsesInjectedTimeAndReopensClosedWork() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }

    let item = try registerWork(in: store)
    XCTAssertEqual(item.createdAt.timeIntervalSince1970, 1_000)
    XCTAssertEqual(item.heartbeatAt, item.createdAt)

    clock.set(Date(timeIntervalSince1970: 2_000))
    let heartbeat = try store.heartbeat(id: item.id)
    XCTAssertEqual(heartbeat.updatedAt.timeIntervalSince1970, 2_000)
    XCTAssertEqual(heartbeat.heartbeatAt.timeIntervalSince1970, 2_000)

    clock.set(Date(timeIntervalSince1970: 3_000))
    let completed = try store.update(id: item.id, status: .completed)
    XCTAssertEqual(completed.closedAt?.timeIntervalSince1970, 3_000)

    clock.set(Date(timeIntervalSince1970: 4_000))
    let reopened = try registerWork(in: store, summary: "Resume work")
    XCTAssertEqual(reopened.id, item.id)
    XCTAssertEqual(reopened.status, .active)
    XCTAssertNil(reopened.closedAt)
    XCTAssertEqual(reopened.heartbeatAt.timeIntervalSince1970, 4_000)
  }

  func testWorkspaceCodablePreservesAuthorizedValueFieldsAndLegacyDefaults() throws {
    let lastScannedAt = Date(timeIntervalSince1970: 250)
    let workspace = WorkspaceRoot(
      id: "workspace", path: "/selected", name: "Selected", addedAt: Date(timeIntervalSince1970: 100), lastScannedAt: lastScannedAt,
      aliases: ["/selected-alias"], requiresReselection: true)
    let encoded = try JSONEncoder().encode(workspace)
    let restored = try JSONDecoder().decode(WorkspaceRoot.self, from: encoded)
    XCTAssertEqual(restored, workspace)
    XCTAssertEqual(restored.lastScannedAt, lastScannedAt)
    XCTAssertEqual(restored.aliases, ["/selected-alias"])
    XCTAssertTrue(restored.requiresReselection)

    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "aliases")
    legacy.removeValue(forKey: "requiresReselection")
    let decodedLegacy = try JSONDecoder().decode(WorkspaceRoot.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertEqual(decodedLegacy.aliases, [])
    XCTAssertFalse(decodedLegacy.requiresReselection)
    XCTAssertEqual(decodedLegacy.id, workspace.id)
    XCTAssertEqual(decodedLegacy.path, workspace.path)
    XCTAssertEqual(decodedLegacy.lastScannedAt, lastScannedAt)

    legacy.removeValue(forKey: "lastScannedAt")
    let undatedLegacy = try JSONDecoder().decode(WorkspaceRoot.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertNil(undatedLegacy.lastScannedAt)
    XCTAssertEqual(undatedLegacy.addedAt, workspace.addedAt)
    XCTAssertEqual(undatedLegacy.aliases, [])
    XCTAssertFalse(undatedLegacy.requiresReselection)
  }

  func testNewRegistrationOmittingThemeAndCheckStatusUsesInsertionDefaults() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try store.register(
      WorkRegistration(sessionID: "new-owner", harness: "codex", repositoryPath: "/work/new", branch: "main", summary: "New work"))
    XCTAssertEqual(item.theme, "Unsorted")
    XCTAssertEqual(item.checkStatus, .unknown)
  }

  func testReregisterExplicitBlankThemeResetsExistingClaim() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try registerWork(in: store, theme: "Harvest")
    let omitted = try store.register(
      WorkRegistration(
        sessionID: original.sessionID, harness: "codex", repositoryPath: original.repositoryPath, branch: original.branch,
        summary: "Omitted theme"))
    XCTAssertEqual(omitted.id, original.id)
    XCTAssertEqual(omitted.theme, "Harvest")
    for theme in ["", "  \t "] {
      let reset = try store.register(
        WorkRegistration(
          sessionID: original.sessionID, harness: "codex", theme: theme, repositoryPath: original.repositoryPath, branch: original.branch,
          summary: "Reset theme"))
      XCTAssertEqual(reset.id, original.id)
      XCTAssertEqual(reset.theme, "Unsorted")
    }
  }

  func testRelativePathsAreRejectedBeforeSelectedWorkspaceResolution() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let originalActivity = claim.harnessActivityAt
    let relative = "repo"
    XCTAssertThrowsError(
      try store.register(
        WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: relative, branch: "main", summary: "Relative"))
    ) { error in XCTAssertEqual(error.localizedDescription, "Path must be absolute") }
    XCTAssertThrowsError(try store.repositoryPathForLookup(relative)) { error in
      XCTAssertEqual(error.localizedDescription, "Path must be absolute")
    }
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: relative)) { error in
      XCTAssertEqual(error.localizedDescription, "Path must be absolute")
    }
    XCTAssertEqual(try store.list().map(\.id), [claim.id])
    XCTAssertEqual(try store.item(id: claim.id).harnessActivityAt, originalActivity)
  }

  func testLegacyRelativeClaimPathsRemainLiteralAndInertAcrossPrepareAndNewRegistration() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let workspace = try store.addWorkspace(path: directory.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          status, created_at, updated_at, heartbeat_at)
        VALUES ('relative-repo', 'legacy', 'codex', 'repo', 'repo', 'main', 'Old relative repo', 'active', 1, 2, 3);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          worktree_path, status, created_at, updated_at, heartbeat_at)
        VALUES ('relative-worktree', 'legacy-worktree', 'codex', '\(repository.path)', 'repo', 'main', 'Old relative worktree',
          'repo', 'active', 1, 2, 3);
        """)
    for _ in 0..<2 {
      try store.prepare()
      let rows = try store.list()
      XCTAssertEqual(rows.first { $0.id == "relative-repo" }?.repositoryPath, "repo")
      XCTAssertEqual(rows.first { $0.id == "relative-worktree" }?.worktreePath, "repo")
      XCTAssertFalse(pathIsAssociatedWithWorkspace("repo", workspace: workspace))
      XCTAssertTrue(try store.observeActivity(sessionID: "legacy", harness: "codex", workingDirectory: repository.path).isEmpty)
      XCTAssertNil(try store.item(id: "relative-repo").harnessActivityAt)
      XCTAssertNil(try store.item(id: "relative-worktree").harnessActivityAt)
    }
    let valid = try registerWork(in: store, sessionID: "new", repositoryPath: repository.path, branch: "main")
    XCTAssertEqual(try store.observeActivity(sessionID: "new", harness: "codex", workingDirectory: repository.path).map(\.id), [valid.id])
    XCTAssertEqual(try store.list().count, 3)
  }

  func testMissingSelectedPathRemainsLexicalMetadataWithoutCreditedActivity() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(owned.matchesCurrentPath, "Owned missing-path fixture identity before cleanup")
      XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      print("Owned missing-path fixture removed: \(directory.path)")
    }
    let selected = directory.appendingPathComponent("selected")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    _ = try store.addWorkspace(path: selected.path)
    let missing = selected.appendingPathComponent("missing")
    let observing = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      activityCheckoutHook: { XCTFail("Missing lexical metadata must not produce a verified checkout for activity") })
    XCTAssertTrue(try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: missing.path).isEmpty)
    XCTAssertEqual(try observing.repositoryPathForLookup(missing.path), missing.path)
    let claim = try registerWork(in: observing, sessionID: "owner", repositoryPath: missing.path, branch: "main")
    XCTAssertEqual(claim.repositoryPath, missing.path)
    XCTAssertNil(claim.harnessActivityAt)
  }

  func testMissingSelectedPathDoesNotEnterInjectedCheckoutDiscovery() throws {
    let (baseStore, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(owned.matchesCurrentPath, "Owned missing-path fixture identity before cleanup")
      XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      print("Owned missing-path fixture removed: \(directory.path)")
    }
    let selected = directory.appendingPathComponent("selected")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    _ = try baseStore.addWorkspace(path: selected.path)
    let missing = selected.appendingPathComponent("missing")
    let enteredCheckout = DispatchSemaphore(value: 0)
    let observing = LogbookStore(
      runtime: fixtureRuntime, databaseURL: baseStore.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: fixtureRuntime.monotonicNow,
        checkout: { _, _, _ in
          enteredCheckout.signal()
          return nil
        }, busyWait: fixtureRuntime.wait))
    XCTAssertTrue(try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: missing.path).isEmpty)
    XCTAssertEqual(enteredCheckout.wait(timeout: .now()), .timedOut)
  }

  func testSelectedAliasClaimResumesNativeHookCreditAfterFixedRootRestoration() throws {
    for explicitWorktree in [false, true] {
      let directory = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "AliasHookRestoration")))
      let owned = try OwnedDirectory.open(path: directory.path)
      defer {
        XCTAssertTrue(owned.matchesCurrentPath, "Owned alias fixture identity before cleanup")
        XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        print("Owned alias fixture removed: \(directory.path)")
      }
      let target = directory.appendingPathComponent("target")
      let moved = directory.appendingPathComponent("moved")
      let alias = directory.appendingPathComponent("selected-alias")
      let unselected = directory.appendingPathComponent("unselected-alias")
      let repository = target.appendingPathComponent("repo")
      let linked = target.appendingPathComponent("linked")
      let outside = directory.appendingPathComponent("outside")
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
      try initializeRepository(at: repository)
      try initializeRepository(at: outside)
      if explicitWorktree { try runGit(["worktree", "add", "-b", "topic", linked.path], at: repository) }
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
      try FileManager.default.createSymbolicLink(at: unselected, withDestinationURL: target)
      try FileManager.default.createSymbolicLink(at: target.appendingPathComponent("escape"), withDestinationURL: outside)
      let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
      let store = LogbookStore(
        runtime: fixtureRuntime.replacingNow({ clock() }), databaseURL: directory.appendingPathComponent("claims.sqlite3"))
      let grant = try store.addWorkspace(path: alias.path)
      XCTAssertEqual(macOSRootAlias(grant.path), target.path)
      XCTAssertTrue(grant.aliases.map(macOSRootAlias).contains(alias.path))
      try FileManager.default.moveItem(at: target, to: moved)
      let effective = alias.appendingPathComponent(explicitWorktree ? "linked" : "repo").path
      let claim = try registerWork(
        in: store, sessionID: "owner", theme: "Literal theme", repositoryPath: alias.appendingPathComponent("repo").path,
        branch: explicitWorktree ? "topic" : "main", summary: "Literal summary", worktreePath: explicitWorktree ? effective : nil,
        pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .draft, checkStatus: .pending)
      XCTAssertEqual(Data(claim.repositoryPath.utf8), Data(alias.appendingPathComponent("repo").path.utf8))
      XCTAssertEqual(claim.worktreePath.map { Data($0.utf8) }, explicitWorktree ? Data(effective.utf8) : nil)
      let inert = try [
        registerWork(
          in: store, sessionID: "unselected", repositoryPath: unselected.appendingPathComponent("repo").path,
          branch: explicitWorktree ? "topic" : "main",
          worktreePath: explicitWorktree ? unselected.appendingPathComponent("linked").path : nil),
        registerWork(
          in: store, sessionID: "escaping", repositoryPath: alias.appendingPathComponent(explicitWorktree ? "repo" : "escape").path,
          branch: "main", worktreePath: explicitWorktree ? alias.appendingPathComponent("escape").path : nil),
      ]
      clock.set(Date(timeIntervalSince1970: 200))
      XCTAssertTrue(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: effective).isEmpty)
      XCTAssertEqual(try store.item(id: claim.id), claim, "Outage must leave every stored field unchanged")
      try FileManager.default.moveItem(at: moved, to: target)
      let hookDate = Date(timeIntervalSince1970: 300)
      clock.set(hookDate)
      let credited = try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: effective)
      XCTAssertEqual(
        credited.map(\.id), [claim.id], "Restored selected alias must credit the same claim without registration or reselection")
      var expected = claim
      expected.harnessActivityAt = hookDate
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      XCTAssertEqual(try encoder.encode(store.item(id: claim.id)), try encoder.encode(expected), "Only durable hook date may change")
      XCTAssertEqual(try store.listWorkspaces(), [grant])
      for control in inert {
        XCTAssertTrue(
          try store.observeActivity(
            sessionID: control.sessionID, harness: "codex", workingDirectory: control.worktreePath ?? control.repositoryPath
          ).isEmpty)
        XCTAssertEqual(
          try encoder.encode(store.item(id: control.id)), try encoder.encode(control), "Unauthorized aliases remain literal inert metadata")
      }
    }
  }

  func testUpdateAppliesMetadataAndIgnoresBlankSummaryAndTheme() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store, theme: "Original", summary: "Original summary")

    let updated = try store.update(
      id: item.id, summary: " ", theme: " ", pullRequestURL: "https://github.com/acme/repo/pull/7", pullRequestState: .draft,
      checkStatus: .pending)
    XCTAssertEqual(updated.summary, "Original summary")
    XCTAssertEqual(updated.theme, "Original")
    XCTAssertEqual(updated.pullRequestURL, "https://github.com/acme/repo/pull/7")
    XCTAssertEqual(updated.pullRequestState, .draft)
    XCTAssertEqual(updated.checkStatus, .pending)
  }

  func testItemListFiltersAndMissingRecords() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try registerWork(in: store, sessionID: "one", repositoryPath: "/work/A")
    let second = try registerWork(in: store, sessionID: "two", repositoryPath: "/work/B")
    _ = try store.update(id: second.id, status: .abandoned)

    XCTAssertEqual(try store.item(id: first.id).id, first.id)
    XCTAssertEqual(try store.list(statuses: [.active]).map(\.id), [first.id])
    XCTAssertEqual(try store.list(sessionID: "two").map(\.id), [second.id])
    assertLogbookError(try store.item(id: "missing"), kind: .notFound)
    assertLogbookError(try store.update(id: "missing", status: .waiting), kind: .notFound)
    assertLogbookError(try store.heartbeat(id: "missing"), kind: .notFound)
    assertLogbookError(try store.handoff(id: "missing", toSessionID: "next", harness: "codex"), kind: .notFound)
  }

  func testSessionListPredicateKeepsCompetingLiteralOwnersSeparate() throws {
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
    for owner in [composed, decomposed] {
      let filtered = try store.list(sessionID: owner.sessionID)
      XCTAssertEqual(filtered.map(\.id), [owner.id], "Session filter must select only the literal owner")
      XCTAssertEqual(filtered.map { Data($0.sessionID.utf8) }, [Data(owner.sessionID.utf8)])
    }
    let all = try store.list(sessionID: nil)
    XCTAssertEqual(Set(all.map(\.id)), Set([composed.id, decomposed.id]))
    XCTAssertEqual(Set(all.map { Data($0.sessionID.utf8) }), Set([Data(composed.sessionID.utf8), Data(decomposed.sessionID.utf8)]))
  }

  func testActivityObservationMatchesPathsAdoptsFallbackAndDebouncesWrites() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
    let nested = worktree.appendingPathComponent("Sources", isDirectory: true)
    try initializeRepository(at: repository, branch: "feature/work")
    try runGit(["worktree", "add", "-b", "feature/worktree", worktree.path], at: repository)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    _ = try store.addWorkspace(path: directory.path)
    let item = try registerWork(
      in: store, sessionID: "mcp-fallback", repositoryPath: repository.path, branch: "feature/worktree", worktreePath: worktree.path)

    clock.set(Date(timeIntervalSince1970: 8_200))
    let observed = try store.observeActivity(
      sessionID: "real-session", harness: "codex", workingDirectory: nested.path, fallbackSessionID: "mcp-fallback")
    let adopted = try XCTUnwrap(observed.first)
    XCTAssertEqual(adopted.id, item.id)
    XCTAssertEqual(adopted.sessionID, "real-session")
    XCTAssertEqual(adopted.harnessActivityAt?.timeIntervalSince1970, 8_200)
    XCTAssertEqual(adopted.heartbeatAt.timeIntervalSince1970, 1_000)
    XCTAssertEqual(adopted.updatedAt.timeIntervalSince1970, 1_000)

    clock.set(Date(timeIntervalSince1970: 8_210))
    let debounced = try store.observeActivity(sessionID: "real-session", harness: "codex", workingDirectory: nested.path)
    XCTAssertEqual(debounced.first?.harnessActivityAt?.timeIntervalSince1970, 8_200)
    clock.set(Date(timeIntervalSince1970: 8_231))
    let refreshed = try store.observeActivity(sessionID: "real-session", harness: "codex", workingDirectory: nested.path)
    XCTAssertEqual(refreshed.first?.harnessActivityAt?.timeIntervalSince1970, 8_231)
  }

  func testActivityObservationRejectsInvalidInputAndAvoidsAmbiguousOrClosedWork() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let closedRepository = directory.appendingPathComponent("closed")
    let wrongHarnessRepository = directory.appendingPathComponent("wrong-harness")
    let activeRepository = directory.appendingPathComponent("active")
    for repository in [closedRepository, wrongHarnessRepository, activeRepository] { try initializeRepository(at: repository) }
    _ = try store.addWorkspace(path: directory.path)
    let closed = try registerWork(in: store, sessionID: "closed-owner", repositoryPath: closedRepository.path, branch: "main")
    let wrongHarness = try registerWork(
      in: store, sessionID: "wrong-owner", harness: "claude-code", repositoryPath: wrongHarnessRepository.path, branch: "main")
    let active = try registerWork(in: store, sessionID: "active-owner", repositoryPath: activeRepository.path, branch: "main")
    _ = try store.update(id: closed.id, status: .completed)

    XCTAssertTrue(try store.observeActivity(sessionID: closed.sessionID, harness: "codex", workingDirectory: closedRepository.path).isEmpty)
    XCTAssertTrue(
      try store.observeActivity(sessionID: wrongHarness.sessionID, harness: "codex", workingDirectory: wrongHarnessRepository.path).isEmpty)
    XCTAssertNil(try store.item(id: closed.id).harnessActivityAt)
    XCTAssertNil(try store.item(id: wrongHarness.id).harnessActivityAt)
    XCTAssertEqual(try store.item(id: closed.id).sessionID, closed.sessionID)
    XCTAssertEqual(try store.item(id: wrongHarness.id).sessionID, wrongHarness.sessionID)
    XCTAssertEqual(
      try store.observeActivity(sessionID: active.sessionID, harness: "codex", workingDirectory: activeRepository.path).map(\.id),
      [active.id])
    XCTAssertNotNil(try store.item(id: active.id).harnessActivityAt)
    assertLogbookError(try store.observeActivity(sessionID: " ", harness: "codex", workingDirectory: activeRepository.path), kind: .invalid)
    assertLogbookError(
      try store.observeActivity(sessionID: active.sessionID, harness: " ", workingDirectory: activeRepository.path), kind: .invalid)
    assertLogbookError(try store.observeActivity(sessionID: "session-1", harness: "codex", workingDirectory: " "), kind: .invalid)
  }

  func testHandoffValidatesDestinationAndResetsClosedState() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store)
    _ = try store.update(id: item.id, status: .completed)

    assertLogbookError(try store.handoff(id: item.id, toSessionID: " ", harness: "codex"), kind: .invalid)
    assertLogbookError(try store.handoff(id: item.id, toSessionID: "next", harness: " "), kind: .invalid)
    let handedOff = try store.handoff(id: item.id, toSessionID: " next ", harness: " claude-code ")
    XCTAssertEqual(handedOff.sessionID, "next")
    XCTAssertEqual(handedOff.harness, "claude-code")
    XCTAssertEqual(handedOff.status, .active)
    XCTAssertNil(handedOff.closedAt)
  }

  func testWorkspaceValidationRejectsUnsafeAndInvalidPaths() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("file.txt")
    try Data().write(to: file)

    assertLogbookError(try store.addWorkspace(path: "/"), kind: .invalid)
    assertLogbookError(try store.addWorkspace(path: directory.appendingPathComponent("missing").path), kind: .invalid)
    assertLogbookError(try store.addWorkspace(path: file.path), kind: .invalid)
    let rootAlias = directory.appendingPathComponent("root-alias")
    try FileManager.default.createSymbolicLink(at: rootAlias, withDestinationURL: URL(fileURLWithPath: "/"))
    assertLogbookError(try store.addWorkspace(path: rootAlias.path), kind: .invalid)
  }

  func testReregisterPreservesOmittedFieldsAndNormalizesRepositoryIdentity() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repository", isDirectory: true)
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let original = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", theme: "Workspace project", repositoryPath: repository.path, branch: "feature",
        summary: "Original", worktreePath: "/work/tree", checkStatus: .passing))
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    _ = try store.addWorkspace(path: alias.path)
    let refreshed = try store.register(
      WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: alias.path, branch: "feature", summary: "Refreshed"))
    XCTAssertEqual(refreshed.id, original.id)
    XCTAssertEqual(refreshed.repositoryPath, canonicalWorkspacePath(repository.path))
    XCTAssertEqual(refreshed.worktreePath, "/work/tree")
    XCTAssertEqual(refreshed.checkStatus, .passing)
    XCTAssertEqual(refreshed.theme, "Workspace project")
    XCTAssertEqual(try store.list().count, 1)
    let cleared = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: repository.path, branch: "feature", summary: "Clear worktree",
        worktreePath: "", checkStatus: .unknown))
    XCTAssertNil(cleared.worktreePath)
    XCTAssertEqual(cleared.checkStatus, .unknown)
  }

  func testAddWorkspaceReturnsTheSelectedAliasImmediately() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspaceURL = directory.appendingPathComponent("workspace", isDirectory: true)
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspaceURL)

    let added = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(added.path, workspaceURL.standardizedFileURL.resolvingSymlinksInPath().path)
    XCTAssertEqual(added.aliases, [alias.standardizedFileURL.path])
    let repeated = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(repeated.aliases, added.aliases)
    XCTAssertEqual(try store.listWorkspaces().first?.aliases, added.aliases)
  }

  func testClearingPullRequestURLAlsoClearsStateWithoutDiscardingOtherMetadata() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/1", pullRequestState: .draft, checkStatus: .failing))

    let clearedByUpdate = try store.update(id: original.id, pullRequestURL: " ")
    XCTAssertNil(clearedByUpdate.pullRequestURL)
    XCTAssertNil(clearedByUpdate.pullRequestState)
    XCTAssertEqual(clearedByUpdate.checkStatus, .unknown)
    XCTAssertEqual(clearedByUpdate.summary, "Build app")

    let restored = try store.update(id: original.id, pullRequestURL: "https://github.com/acme/app/pull/2", pullRequestState: .open)
    XCTAssertEqual(restored.pullRequestState, .open)
    _ = try store.update(id: original.id, checkStatus: .passing)
    let clearedByRegistration = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app", pullRequestURL: ""))
    XCTAssertNil(clearedByRegistration.pullRequestURL)
    XCTAssertNil(clearedByRegistration.pullRequestState)
    XCTAssertEqual(clearedByRegistration.checkStatus, .unknown)
    assertLogbookError(try store.update(id: original.id, pullRequestURL: "", pullRequestState: .draft), kind: .invalid)
    assertLogbookError(
      try store.register(
        WorkRegistration(
          sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app", pullRequestURL: "",
          pullRequestState: .draft)), kind: .invalid)
  }

  func testExplicitPullRequestStateRequiresEffectiveURLAndRollsBackOtherEdits() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let local = try registerWork(in: store, sessionID: "local", repositoryPath: "/work/local")
    let newLocal = WorkRegistration(
      sessionID: "new-local", harness: "codex", repositoryPath: "/work/new-local", branch: "feature", summary: "Work",
      pullRequestState: .draft)
    assertLogbookError(try store.register(newLocal), kind: .invalid)
    XCTAssertEqual(try store.list().count, 1)
    assertLogbookError(try store.update(id: local.id, summary: "Should roll back", pullRequestState: .open), kind: .invalid)
    XCTAssertEqual(try store.item(id: local.id), local)
    let localReregistration = WorkRegistration(
      sessionID: "local", harness: "codex", repositoryPath: "/work/local", branch: local.branch, summary: "Should roll back",
      pullRequestState: .open)
    assertLogbookError(try store.register(localReregistration), kind: .invalid)
    XCTAssertEqual(try store.item(id: local.id), local)
    let withURL = try store.update(id: local.id, pullRequestURL: "https://example.test/pull/1", pullRequestState: .draft)
    XCTAssertEqual(withURL.pullRequestState, .draft)
    XCTAssertEqual(try store.update(id: local.id, pullRequestState: .open).pullRequestState, .open)
    let existingPR = WorkRegistration(
      sessionID: "local", harness: "codex", repositoryPath: "/work/local", branch: local.branch, summary: "Existing PR",
      pullRequestState: .merged)
    XCTAssertEqual(try store.register(existingPR).pullRequestState, .merged)
    let beforeRejectedClear = try store.item(id: local.id)
    assertLogbookError(
      try store.update(id: local.id, summary: "Should roll back", pullRequestURL: " ", pullRequestState: .closed), kind: .invalid)
    XCTAssertEqual(try store.item(id: local.id), beforeRejectedClear)
  }

  func testClearingPullRequestWithExplicitStateUsesEarlyDiagnosticAndPreservesCommittedItem() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try registerWork(in: store, pullRequestURL: "https://example.test/pull/1", pullRequestState: .draft)
    for url in ["", " \t\n"] {
      let registration = WorkRegistration(
        sessionID: original.sessionID, harness: original.harness, repositoryPath: original.repositoryPath, branch: original.branch,
        summary: "Should roll back", pullRequestURL: url, pullRequestState: .closed)
      for operation in [
        { try store.register(registration) },
        { try store.update(id: original.id, summary: "Should roll back", pullRequestURL: url, pullRequestState: .closed) },
      ] {
        XCTAssertThrowsError(try operation()) { error in
          guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong error: \(error)") }
          XCTAssertEqual(message, "pullRequestState cannot be set while clearing pullRequestUrl")
        }
        XCTAssertEqual(try store.item(id: original.id), original)
        XCTAssertEqual(try store.list(), [original])
      }
    }
  }

  func testChangingPullRequestURLWithoutAStateClearsThePreviousBadge() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/1", pullRequestState: .draft, checkStatus: .failing))

    let changedByUpdate = try store.update(id: original.id, pullRequestURL: "https://github.com/acme/app/pull/2")
    XCTAssertEqual(changedByUpdate.pullRequestURL, "https://github.com/acme/app/pull/2")
    XCTAssertNil(changedByUpdate.pullRequestState)
    XCTAssertEqual(changedByUpdate.checkStatus, .unknown)
    _ = try store.update(id: original.id, pullRequestState: .open, checkStatus: .passing)

    let changedByRegistration = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/3"))
    XCTAssertEqual(changedByRegistration.pullRequestURL, "https://github.com/acme/app/pull/3")
    XCTAssertNil(changedByRegistration.pullRequestState)
    XCTAssertEqual(changedByRegistration.checkStatus, .unknown)
    _ = try store.update(id: original.id, checkStatus: .pending)
    let unchanged = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/3", pullRequestState: .merged))
    XCTAssertEqual(unchanged.pullRequestState, .merged)
    XCTAssertEqual(unchanged.checkStatus, .pending)
    let sameURLWithoutState = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/3"))
    XCTAssertEqual(sameURLWithoutState.pullRequestState, .merged)
    XCTAssertEqual(sameURLWithoutState.checkStatus, .pending)
    let omittedURL = try store.update(id: original.id, summary: "Still building")
    XCTAssertEqual(omittedURL.checkStatus, .pending)
    let sameURLByUpdate = try store.update(id: original.id, pullRequestURL: "https://github.com/acme/app/pull/3")
    XCTAssertEqual(sameURLByUpdate.pullRequestState, .merged)
    XCTAssertEqual(try store.item(id: original.id).pullRequestState, .merged)
    XCTAssertEqual(sameURLByUpdate.checkStatus, .pending)
    let changedWithExplicitCheck = try store.update(
      id: original.id, pullRequestURL: "https://github.com/acme/app/pull/4", checkStatus: .failing)
    XCTAssertEqual(changedWithExplicitCheck.checkStatus, .failing)
    let changedWithState = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/4", pullRequestState: .open))
    XCTAssertEqual(changedWithState.pullRequestState, .open)
    XCTAssertEqual(changedWithState.checkStatus, .failing)
    let omittedURLByRegistration = try store.register(
      WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app"))
    XCTAssertEqual(omittedURLByRegistration.checkStatus, .failing)
    let changedWithExplicitRegistrationCheck = try store.register(
      WorkRegistration(
        sessionID: "owner", harness: "codex", repositoryPath: "/work/app", branch: "feature", summary: "Build app",
        pullRequestURL: "https://github.com/acme/app/pull/5", checkStatus: .passing))
    XCTAssertEqual(changedWithExplicitRegistrationCheck.checkStatus, .passing)
  }

  func testBranchlessHookDoesNotPersistActivityOnAmbiguousClaimsOrFallbacks() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let worktree = directory.appendingPathComponent("worktree")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", "feature", worktree.path], at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let first = try registerWork(
      in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature", worktreePath: worktree.path)
    let second = try registerWork(in: store, sessionID: "owner", repositoryPath: worktree.path, branch: "feature")
    XCTAssertTrue(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: worktree.path).isEmpty)
    XCTAssertNil(try store.item(id: first.id).harnessActivityAt)
    XCTAssertNil(try store.item(id: second.id).harnessActivityAt)

    XCTAssertTrue(
      try store.observeActivity(sessionID: "new-owner", harness: "codex", workingDirectory: worktree.path, fallbackSessionID: "owner")
        .isEmpty)
    XCTAssertEqual(try store.item(id: first.id).sessionID, "owner")
    XCTAssertEqual(try store.item(id: second.id).sessionID, "owner")

    _ = try store.update(id: second.id, status: .completed)
    let competing = try registerWork(in: store, sessionID: "other-owner", repositoryPath: worktree.path, branch: "feature")
    XCTAssertTrue(
      try store.observeActivity(sessionID: "new-owner", harness: "codex", workingDirectory: worktree.path, fallbackSessionID: "owner")
        .isEmpty)
    XCTAssertEqual(try store.item(id: first.id).sessionID, "owner")
    XCTAssertEqual(try store.item(id: competing.id).sessionID, "other-owner")
    XCTAssertNil(try store.item(id: first.id).harnessActivityAt)
  }

  func testCandidateAuthorizationRemainsRequiredAfterCallerReauthorization() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let directory = fixture.url
    let repository = directory.appendingPathComponent("repo")
    let moved = directory.appendingPathComponent("retained-repo")
    try initializeRepository(at: repository)
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: directory.appendingPathComponent("claims.sqlite3"))
    let workspace = try store.addWorkspace(path: directory.path)
    XCTAssertTrue(workspace.hasStablePath)
    let claim = try registerWork(
      in: store, sessionID: "owner", theme: "Literal\0theme", repositoryPath: repository.path, branch: "main", summary: "Literal\0summary",
      worktreePath: repository.path, pullRequestURL: "https://example.invalid/pull/1", pullRequestState: .draft, checkStatus: .pending)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let baseline = try encoder.encode(store.list())
    let first = DispatchSemaphore(value: 0)
    first.signal()
    let entered = DispatchSemaphore(value: 0)
    let observing = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: store.databaseURL,
      testHooks: LogbookStoreTestHooks(beforeReadStep: { database, kind in
        guard case .items = kind, first.wait(timeout: .now()) == .success else { return }
        XCTAssertEqual(sqlite3_get_autocommit(database), 0)
        XCTAssertTrue(workspace.hasStablePath)
        do {
          try FileManager.default.moveItem(at: repository, to: moved)
          let resolution = workspacePathResolution(
            repository.path, grants: [WorkspacePathGrant(lexicalPath: workspace.path, canonicalRoot: workspace.path)])
          XCTAssertEqual(resolution.path, repository.path, "Failed realpath must preserve the verified caller's lexical path")
          XCTAssertNil(resolution.authorizedRoot)
          entered.signal()
        } catch { XCTFail("Candidate fixture move failed: \(error)") }
      }))
    clock.set(Date(timeIntervalSince1970: 200))
    XCTAssertTrue(try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertEqual(entered.wait(timeout: .now()), .success, "Caller reauthorization must reach the candidate read")
    XCTAssertEqual(try encoder.encode(store.list()), baseline, "Every durable byte, edit date and lease must survive refusal")
    try FileManager.default.moveItem(at: moved, to: repository)
    let acknowledged = try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)
    var expected = claim
    expected.harnessActivityAt = clock()
    XCTAssertEqual(try encoder.encode(acknowledged), try encoder.encode([expected]))
    XCTAssertEqual(try encoder.encode(store.list()), try encoder.encode([expected]), "Restoration changes only hook activity")
    XCTAssertEqual(try store.listWorkspaces(), [workspace])
  }

  func testActivityObservationRechecksWorkspaceAfterGitCheckout() throws {
    let (otherStore, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let workspace = try otherStore.addWorkspace(path: directory.path)
    let claim = try registerWork(in: otherStore, sessionID: "fallback", repositoryPath: repository.path, branch: "main")
    let observingStore = LogbookStore(
      runtime: fixtureRuntime, databaseURL: otherStore.databaseURL,
      activityCheckoutHook: { try otherStore.removeWorkspace(id: workspace.id) })

    XCTAssertTrue(
      try observingStore.observeActivity(
        sessionID: "current", harness: "codex", workingDirectory: repository.path, fallbackSessionID: "fallback"
      ).isEmpty)
    let unchanged = try otherStore.item(id: claim.id)
    XCTAssertEqual(unchanged.sessionID, "fallback")
    XCTAssertNil(unchanged.harnessActivityAt)
  }

  func testActivityObservationRejectsAncestorGrantReplacementDespiteSameResolvedCheckout() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("nested/repo")
    try initializeRepository(at: repository)
    let ancestor = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let replacing = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      activityCheckoutHook: {
        try store.removeWorkspace(id: ancestor.id)
        _ = try store.addWorkspace(path: repository.deletingLastPathComponent().path)
      })
    XCTAssertTrue(try replacing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertNil(try store.item(id: claim.id).harnessActivityAt)
    XCTAssertEqual(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).map(\.id), [claim.id])
  }

  func testActivityObservationCreditsCheckoutAfterDisplayReorder() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first")
    let second = directory.appendingPathComponent("second")
    let repository = first.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    let firstRoot = try store.addWorkspace(path: first.path)
    let secondRoot = try store.addWorkspace(path: second.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let observing = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      activityCheckoutHook: { try store.reorderWorkspaces(ids: [secondRoot.id, firstRoot.id]) })
    XCTAssertEqual(
      try observing.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).map(\.id), [claim.id])
    XCTAssertEqual(try store.listWorkspaces().map(\.id), [secondRoot.id, firstRoot.id])
    XCTAssertNotNil(try store.item(id: claim.id).harnessActivityAt)
  }

  func testRetargetedInRootAliasCannotCreditPreviouslyVerifiedCheckout() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first")
    let second = directory.appendingPathComponent("second")
    let alias = directory.appendingPathComponent("checkout-alias")
    try initializeRepository(at: first)
    try initializeRepository(at: second)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: first.path, branch: "main")
    let observingStore = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      activityCheckoutHook: {
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
      })
    XCTAssertTrue(try observingStore.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: alias.path).isEmpty)
    XCTAssertNil(try store.item(id: claim.id).harnessActivityAt)
  }

  func testFallbackCannotAdoptWhenIncomingSessionAlreadyOwnsOtherOpenWork() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first")
    let second = directory.appendingPathComponent("second")
    try initializeRepository(at: first)
    try initializeRepository(at: second)
    _ = try store.addWorkspace(path: directory.path)
    let fallback = try registerWork(in: store, sessionID: "fallback", repositoryPath: first.path, branch: "main")
    let owned = try registerWork(in: store, sessionID: "incoming", repositoryPath: second.path, branch: "main")
    XCTAssertTrue(
      try store.observeActivity(sessionID: "incoming", harness: "codex", workingDirectory: first.path, fallbackSessionID: "fallback")
        .isEmpty)
    XCTAssertEqual(try store.item(id: fallback.id).sessionID, "fallback")
    XCTAssertNil(try store.item(id: fallback.id).harnessActivityAt)
    XCTAssertNil(try store.item(id: owned.id).harnessActivityAt)
  }

  func testFallbackAdoptionRequiresMatchingSessionIdentity() throws {
    let heartbeat = Date(timeIntervalSince1970: 1_000)
    let activity = heartbeat.addingTimeInterval(1_000)
    let clock = TestDateProvider(heartbeat)
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "fallback", repositoryPath: repository.path, branch: "main")
    let fresh = LogbookStore(runtime: fixtureRuntime, databaseURL: store.databaseURL)
    let baseline = try fresh.item(id: claim.id)
    XCTAssertTrue(try fresh.list(sessionID: "incoming").isEmpty)
    clock.set(activity)
    for fallbackSessionID: String? in [nil, "incorrect"] {
      XCTAssertTrue(
        try store.observeActivity(
          sessionID: "incoming", harness: "codex", workingDirectory: repository.path, fallbackSessionID: fallbackSessionID
        ).isEmpty)
      XCTAssertEqual(try fresh.item(id: claim.id), baseline, "Rejected fallback must preserve every committed field")
    }
    let adopted = try store.observeActivity(
      sessionID: "incoming", harness: "codex", workingDirectory: repository.path, fallbackSessionID: "fallback")
    XCTAssertEqual(adopted.map(\.id), [claim.id])
    let committed = try fresh.item(id: claim.id)
    XCTAssertEqual(adopted, [committed])
    XCTAssertEqual(committed.sessionID, "incoming")
    XCTAssertEqual(committed.harnessActivityAt, activity)
    XCTAssertEqual(committed.heartbeatAt, heartbeat)
  }

  func testObservationBudgetRejectsPositiveTimeBelowCleanupReserve() throws {
    let start = ContinuousClock().now
    let budget = ObservationBudget(timeSource: { start }, busyWait: fixtureRuntime.wait)
    XCTAssertThrowsError(try budget.timeout(maximum: 5, reserving: 4)) { error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Harness activity observation timed out")
    }
  }

  func testCheckoutReadOnlyVerificationReportsOperationNeutralCleanupReserveTimeout() throws {
    let (baseStore, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try baseStore.addWorkspace(path: directory.path)
    let claim = try registerWork(in: baseStore, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let clock = VirtualObservationClock()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        clock.record(query)
        clock.advance(by: .seconds(2.9))
        return SubprocessOutput(status: 0, standardOutput: Data("\(repository.path)\n".utf8), standardError: Data())
      })
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: baseStore.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now, checkoutDiscovery: discovery, busyWait: fixtureRuntime.wait))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)) { error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Harness activity observation timed out")
    }
    XCTAssertEqual(clock.queries.map(\.arguments), [["rev-parse", "--show-toplevel"]])
    XCTAssertNil(try baseStore.item(id: claim.id).harnessActivityAt)
  }

  func testCheckoutQueriesShareOneMonotonicObservationBudget() throws {
    let (baseStore, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try baseStore.addWorkspace(path: directory.path)
    let claim = try registerWork(in: baseStore, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let clock = VirtualObservationClock()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        clock.record(query)
        if query.arguments.first == "rev-parse" {
          clock.advance(by: .seconds(2.8))
          return SubprocessOutput(status: 0, standardOutput: Data("\(repository.path)\n".utf8), standardError: Data())
        }
        return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/main\n".utf8), standardError: Data())
      })
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: baseStore.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now, checkoutDiscovery: discovery, busyWait: fixtureRuntime.wait))
    XCTAssertEqual(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).map(\.id), [claim.id])
    XCTAssertEqual(clock.queries.map(\.arguments), [["rev-parse", "--show-toplevel"], ["symbolic-ref", "--quiet", "HEAD"]])
    // A smaller cap per query would drop an observation when one Git query stalls on a busy Mac while the budget still has room.
    XCTAssertEqual(clock.queries.first?.timeout ?? 0, 3 - SubprocessCapture.readerCleanupReserve, accuracy: 0.001)
    XCTAssertLessThan(clock.queries[1].timeout, 0.25)
    XCTAssertGreaterThan(clock.queries[1].timeout, 0)
  }

  func testExpiredCheckoutEvidenceCannotAdoptOrMutateWork() throws {
    let (baseStore, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try baseStore.addWorkspace(path: directory.path)
    let claim = try registerWork(in: baseStore, sessionID: "fallback", repositoryPath: repository.path, branch: "main")
    let clock = VirtualObservationClock()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        if query.arguments.first == "rev-parse" {
          return SubprocessOutput(status: 0, standardOutput: Data("\(repository.path)\n".utf8), standardError: Data())
        }
        clock.expireAfterNextRead()
        return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/main\n".utf8), standardError: Data())
      })
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: baseStore.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now, checkoutDiscovery: discovery, busyWait: fixtureRuntime.wait))
    XCTAssertThrowsError(
      try store.observeActivity(sessionID: "new-owner", harness: "codex", workingDirectory: repository.path, fallbackSessionID: "fallback")
    ) { error in XCTAssertEqual(error.localizedDescription, "Harness activity observation timed out") }
    let unchanged = try baseStore.item(id: claim.id)
    XCTAssertEqual(unchanged.sessionID, "fallback")
    XCTAssertNil(unchanged.harnessActivityAt)
  }

  func testActivityObservationBudgetBoundsWALPreparationLock() throws {
    try assertActivityObservationTimesOutUnderLock(transitionToDeleteJournal: true)
  }

  func testActivityObservationBudgetBoundsWriteTransactionLock() throws {
    try assertActivityObservationTimesOutUnderLock(transitionToDeleteJournal: false)
  }

  func testActivityObservationBudgetInterruptsLongRunningSQLiteProgress() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        CREATE TRIGGER slow_activity_update BEFORE UPDATE OF harness_activity_at ON work_items
        BEGIN
          SELECT (WITH RECURSIVE counter(value) AS
            (VALUES(1) UNION ALL SELECT value + 1 FROM counter WHERE value < 100000000)
            SELECT sum(value) FROM counter);
        END;
        """)
    clock.set(Date(timeIntervalSince1970: 2_000))
    let virtualClock = VirtualObservationClock()
    let nativeInterruptionObserved = DispatchSemaphore(value: 0)
    let observingStore = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      observationOptions: sqliteObservationOptions(repository: repository, clock: virtualClock),
      activityCheckoutHook: {
        virtualClock.markAfterGit()
        virtualClock.expire(afterReads: 1_000)
      },
      testHooks: LogbookStoreTestHooks(connectionCleanup: { database, stage, _ in
        guard stage == .handlersRemoved, virtualClock.readsAfterGit > 1_000 else { return }
        XCTAssertEqual(sqlite3_errcode(database), SQLITE_INTERRUPT, "Native SQLite progress must interrupt the observation statement")
        nativeInterruptionObserved.signal()
      }))
    XCTAssertThrowsError(try observingStore.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)) {
      error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Harness activity observation timed out")
    }
    XCTAssertEqual(
      nativeInterruptionObserved.wait(timeout: .now()), .success, "Native interruption must be observed before connection closure")
    let unchanged = try store.item(id: claim.id)
    XCTAssertEqual(unchanged.sessionID, "owner")
    XCTAssertNil(unchanged.harnessActivityAt)
    XCTAssertEqual(unchanged.heartbeatAt.timeIntervalSince1970, 1_000)
    XCTAssertGreaterThan(virtualClock.readsAfterGit, 1_000)
  }

  private func assertActivityObservationTimesOutUnderLock(transitionToDeleteJournal: Bool) throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let lock = try ObservationSQLiteLock(databaseURL: store.databaseURL)
    let virtualClock = VirtualObservationClock()
    let observingStore = LogbookStore(
      runtime: fixtureRuntime, databaseURL: store.databaseURL,
      observationOptions: sqliteObservationOptions(
        repository: repository, clock: virtualClock, busyHandlerEntered: virtualClock.expireInBusyHandler),
      activityCheckoutHook: {
        if transitionToDeleteJournal { try lock.execute("PRAGMA journal_mode=DELETE") }
        try lock.execute(transitionToDeleteJournal ? "BEGIN EXCLUSIVE" : "BEGIN IMMEDIATE")
        virtualClock.markAfterGit()
      })
    XCTAssertThrowsError(try observingStore.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)) {
      error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertEqual(message, "Harness activity observation timed out")
    }
    try lock.execute("ROLLBACK")
    XCTAssertGreaterThan(virtualClock.busyHandlerCalls, 0)
    XCTAssertGreaterThan(virtualClock.readsAfterGit, 1)
    XCTAssertNil(try store.item(id: claim.id).harnessActivityAt)
  }

  private func sqliteObservationOptions(repository: URL, clock: VirtualObservationClock, busyHandlerEntered: (@Sendable () -> Void)? = nil)
    -> ActivityObservationOptions
  {
    let path = canonicalPath(repository)
    return ActivityObservationOptions(
      runtime: fixtureRuntime, timeSource: clock.now,
      checkoutDiscovery: GitCheckoutDiscovery(
        runtime: fixtureRuntime, capture: { _ in throw LogbookError.invalid("SQLite-budget fixture must use its injected checkout proof") }),
      checkout: { selectedPath, _, _ in
        XCTAssertEqual(canonicalPath(URL(fileURLWithPath: selectedPath)), path)
        return GitCheckout(path: selectedPath, branch: "main")
      }, busyHandlerEntered: busyHandlerEntered, busyWait: fixtureRuntime.wait)
  }

  func testBranchlessHookRejectsNestedDifferentBranchAndRepositoryBeforePersistence() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    let worktree = repository.appendingPathComponent(".worktrees/feature")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", "feature", worktree.path], at: repository)
    _ = try store.addWorkspace(path: directory.path)
    let claim = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    XCTAssertTrue(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: worktree.path).isEmpty)
    XCTAssertTrue(
      try store.observeActivity(sessionID: "new-owner", harness: "codex", workingDirectory: worktree.path, fallbackSessionID: "owner")
        .isEmpty)
    let nestedRepository = repository.appendingPathComponent("nested")
    try initializeRepository(at: nestedRepository)
    XCTAssertTrue(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: nestedRepository.path).isEmpty)
    XCTAssertNil(try store.item(id: claim.id).harnessActivityAt)
    XCTAssertEqual(try store.item(id: claim.id).sessionID, "owner")
    XCTAssertEqual(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).first?.id, claim.id)
    try runGit(["switch", "-c", "other"], at: repository)
    let recorded = try store.item(id: claim.id).harnessActivityAt
    XCTAssertTrue(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertEqual(try store.item(id: claim.id).harnessActivityAt, recorded)
  }

  func testHookRequiresAuthorizedGitCheckoutAndRejectsDetachedHead() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let claim = try registerWork(in: store, repositoryPath: repository.path, branch: "main")
    XCTAssertTrue(try store.observeActivity(sessionID: claim.sessionID, harness: "codex", workingDirectory: repository.path).isEmpty)
    _ = try store.addWorkspace(path: directory.path)
    XCTAssertTrue(try store.observeActivity(sessionID: claim.sessionID, harness: "codex", workingDirectory: directory.path).isEmpty)
    try runGit(["checkout", "--detach"], at: repository)
    XCTAssertTrue(try store.observeActivity(sessionID: claim.sessionID, harness: "codex", workingDirectory: repository.path).isEmpty)
    XCTAssertNil(try store.item(id: claim.id).harnessActivityAt)
  }

  func testUnrelatedSingleClaimActivityDoesNotAdoptOrRefreshIt() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let firstRepository = directory.appendingPathComponent("one")
    let secondRepository = directory.appendingPathComponent("two")
    try initializeRepository(at: firstRepository)
    try initializeRepository(at: secondRepository)
    _ = try store.addWorkspace(path: directory.path)
    let item = try registerWork(in: store, sessionID: "mcp-fallback", repositoryPath: firstRepository.path, branch: "main")
    clock.set(Date(timeIntervalSince1970: 2_000))
    XCTAssertTrue(
      try store.observeActivity(
        sessionID: "another-session", harness: "codex", workingDirectory: secondRepository.path, fallbackSessionID: "mcp-fallback"
      ).isEmpty)
    let unchanged = try store.item(id: item.id)
    XCTAssertEqual(unchanged.sessionID, "mcp-fallback")
    XCTAssertNil(unchanged.harnessActivityAt)
    XCTAssertEqual(unchanged.heartbeatAt.timeIntervalSince1970, 1_000)
    let observed = try store.observeActivity(
      sessionID: "another-session", harness: "codex", workingDirectory: firstRepository.path, fallbackSessionID: "mcp-fallback")
    XCTAssertEqual(observed.map(\.id), [item.id])
    XCTAssertEqual(try store.item(id: item.id).sessionID, "another-session")
    XCTAssertEqual(try store.item(id: item.id).harnessActivityAt?.timeIntervalSince1970, 2_000)
  }

  func testDefaultUpdateRefreshesReturnedAndCommittedHeartbeatWithAdvancedClock() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store)
    XCTAssertEqual(item.heartbeatAt, Date(timeIntervalSince1970: 1_000))
    clock.set(Date(timeIntervalSince1970: 2_000))

    let updated = try store.update(id: item.id, status: .waiting)
    XCTAssertEqual(updated.status, .waiting)
    XCTAssertEqual(updated.updatedAt, clock())
    XCTAssertEqual(updated.heartbeatAt, clock())
    let fresh = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: store.databaseURL)
    let committed = try fresh.item(id: item.id)
    XCTAssertEqual(committed.status, .waiting)
    XCTAssertEqual(committed.updatedAt, clock())
    XCTAssertEqual(committed.heartbeatAt, clock())
  }

  func testMetadataStatusEditDoesNotRenewOwnershipHeartbeat() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 1_000))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try registerWork(in: store)
    clock.set(Date(timeIntervalSince1970: 2_000))
    let updated = try store.update(id: item.id, status: .waiting, heartbeatPolicy: .preserve)
    XCTAssertEqual(updated.status, .waiting)
    XCTAssertEqual(updated.updatedAt.timeIntervalSince1970, 2_000)
    XCTAssertEqual(updated.heartbeatAt.timeIntervalSince1970, 1_000)
  }

  func testWorkspaceOrderHandlesMovesAndScanTimeDeterministically() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 10))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let urls = ["A", "B", "C"].map { directory.appendingPathComponent($0, isDirectory: true) }
    for url in urls { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let roots = try urls.map { try store.addWorkspace(path: $0.path) }

    try store.reorderWorkspaces(ids: [roots[2].id, roots[0].id, roots[1].id])
    XCTAssertEqual(try store.listWorkspaces().map(\.name), ["C", "A", "B"])
    clock.set(Date(timeIntervalSince1970: 20))
    try store.markWorkspaceScanned(id: roots[0].id)
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == roots[0].id }?.lastScannedAt?.timeIntervalSince1970, 20)
  }

  func testFailedWorkspaceAliasInsertRollsBackNewWorkspace() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let alias = directory.appendingPathComponent("selected-alias")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
    try store.prepare()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        CREATE TRIGGER reject_workspace_alias BEFORE INSERT ON workspace_aliases
        BEGIN SELECT RAISE(ABORT, 'alias insert rejected'); END;
        """)

    XCTAssertThrowsError(try store.addWorkspace(path: alias.path)) { error in
      XCTAssertTrue(error.localizedDescription.contains("alias insert rejected"))
    }
    XCTAssertTrue(try store.listWorkspaces().isEmpty)
    try runSQLite(databaseURL: store.databaseURL, sql: "DROP TRIGGER reject_workspace_alias;")
    XCTAssertEqual(try store.addWorkspace(path: alias.path).path, workspace.standardizedFileURL.resolvingSymlinksInPath().path)
    XCTAssertEqual(try store.listWorkspaces().count, 1)
  }

  func testPrepareMigratesLegacyTablesIdempotently() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("legacy.sqlite3")
    let repository = directory.appendingPathComponent("repository", isDirectory: true)
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    try runSQLite(
      databaseURL: databaseURL,
      sql: """
        CREATE TABLE work_items (
          id TEXT PRIMARY KEY, session_id TEXT NOT NULL, harness TEXT NOT NULL, repository_path TEXT NOT NULL,
          repository_name TEXT NOT NULL, branch TEXT NOT NULL, summary TEXT NOT NULL, worktree_path TEXT, pr_url TEXT,
          status TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, heartbeat_at REAL NOT NULL, closed_at REAL
        );
        CREATE TABLE workspaces (
          id TEXT PRIMARY KEY, path TEXT NOT NULL UNIQUE, name TEXT NOT NULL, added_at REAL NOT NULL, last_scanned_at REAL
        );
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          worktree_path, pr_url, status, created_at, updated_at, heartbeat_at)
        VALUES ('canonical', 'owner', 'codex', '\(repository.path)', 'repository', 'feature', 'Older',
          NULL, 'https://example.test/old', 'active', 20, 100, 230);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          worktree_path, pr_url, status, created_at, updated_at, heartbeat_at)
        VALUES ('alias', 'owner', 'codex', '\(alias.path)', 'alias', 'feature', 'Latest',
          '\(alias.path)/worktree', 'https://example.test/new', 'waiting', 10, 200, 220);
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at)
        VALUES ('alias-workspace', '\(alias.path)', 'alias', 10, 35);
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at)
        VALUES ('canonical-workspace', '\(repository.path)', 'repository', 20, 25);
        """)

    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL)
    try store.prepare()
    try store.prepare()
    let workColumns = try runSQLite(databaseURL: databaseURL, sql: "PRAGMA table_info(work_items);")
    let workspaceColumns = try runSQLite(databaseURL: databaseURL, sql: "PRAGMA table_info(workspaces);")
    XCTAssertTrue(workColumns.contains("theme"))
    XCTAssertTrue(workColumns.contains("pr_state"))
    XCTAssertTrue(workColumns.contains("check_status"))
    XCTAssertTrue(workColumns.contains("harness_activity_at"))
    XCTAssertTrue(workspaceColumns.contains("sort_order"))
    XCTAssertEqual(try store.list().count, 2)
    XCTAssertEqual(try store.listWorkspaces().count, 2)
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == "alias-workspace" }?.requiresReselection, true)
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == "alias-workspace" }?.lastScannedAt?.timeIntervalSince1970, 35)
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == "canonical-workspace" }?.lastScannedAt?.timeIntervalSince1970, 25)
    XCTAssertEqual(try store.repositoryPathForLookup(alias.path), alias.path)
    try store.prepare()
    XCTAssertEqual(try store.list().count, 2)
    let middle = directory.appendingPathComponent("middle-workspace")
    try FileManager.default.createDirectory(at: middle, withIntermediateDirectories: true)
    let middleWorkspace = try store.addWorkspace(path: middle.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql:
        "UPDATE workspaces SET sort_order = 2 WHERE id = 'canonical-workspace'; UPDATE workspaces SET sort_order = 1 WHERE id = '\(middleWorkspace.id)';"
    )
    let selectedTarget = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(selectedTarget.lastScannedAt?.timeIntervalSince1970, 25)
    for _ in 0..<2 {
      let items = try store.list()
      XCTAssertEqual(items.count, 1)
      let item = try XCTUnwrap(items.first)
      XCTAssertEqual(item.id, "alias")
      XCTAssertEqual(item.repositoryPath, canonicalWorkspacePath(repository.path))
      XCTAssertEqual(item.summary, "Latest", "Latest updatedAt must select legacy-table survivor details")
      XCTAssertEqual(item.worktreePath, alias.appendingPathComponent("worktree").path)
      XCTAssertEqual(item.pullRequestURL, "https://example.test/new")
      XCTAssertEqual(item.status, .waiting)
      XCTAssertEqual(item.createdAt.timeIntervalSince1970, 10)
      XCTAssertEqual(item.updatedAt.timeIntervalSince1970, 200)
      XCTAssertEqual(item.heartbeatAt.timeIntervalSince1970, 230)
      XCTAssertEqual(item.theme, "Unsorted")
      XCTAssertNil(item.pullRequestState)
      XCTAssertEqual(item.checkStatus, .unknown)
      XCTAssertNil(item.harnessActivityAt)
      let workspaces = try store.listWorkspaces()
      XCTAssertEqual(workspaces.count, 2)
      let workspace = try XCTUnwrap(workspaces.first)
      XCTAssertEqual(workspace.id, "canonical-workspace")
      XCTAssertEqual(workspace.path, repository.path)
      XCTAssertEqual(workspace.addedAt.timeIntervalSince1970, 10)
      XCTAssertEqual(workspace.lastScannedAt?.timeIntervalSince1970, 25)
      XCTAssertEqual(workspaces.map(\.id), ["canonical-workspace", middleWorkspace.id])
      XCTAssertEqual(try store.repositoryPathForLookup(alias.path), canonicalWorkspacePath(repository.path))
      try store.prepare()
    }
  }

  func testWorkspaceMigrationKeepsEarliestCreationAndLatestScanIndependentlyOfSurvivorOrder() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repository")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let lexical = repository.path
    let real = canonicalWorkspacePath(lexical)
    guard lexical.hasPrefix("/var/"), real == "/private" + lexical else {
      return XCTFail("The fixture needs the temporary directory spelled through macOS's /var alias, but \(lexical) resolves to \(real)")
    }
    let selectedAlias = directory.deletingLastPathComponent().appendingPathComponent("selected-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: selectedAlias) }
    try FileManager.default.createSymbolicLink(at: selectedAlias, withDestinationURL: repository)
    try store.prepare()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order)
        VALUES ('survivor', '\(lexical)', 'Chosen workspace', 90, 15, 0),
               ('earliest', '\(real)', 'Earlier workspace', 10, 25, 1);
        INSERT INTO workspace_aliases (path, workspace_id) VALUES ('\(selectedAlias.path)', 'earliest');
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          status, created_at, updated_at, heartbeat_at)
        VALUES ('old', 'owner', 'codex', '\(real)', 'repository', 'feature', 'Old', 'active', 5, 10, 30),
               ('new', 'owner', 'codex', '\(selectedAlias.path)', 'repository', 'feature', 'New', 'waiting', 8, 20, 25);
        PRAGMA user_version = 0;
        """)
    for _ in 0..<2 {
      try store.prepare()
      let workspaces = try store.listWorkspaces()
      XCTAssertEqual(workspaces.count, 1)
      XCTAssertEqual(workspaces.first?.id, "survivor")
      XCTAssertEqual(workspaces.first?.name, "Chosen workspace")
      XCTAssertEqual(workspaces.first?.addedAt.timeIntervalSince1970, 10)
      XCTAssertEqual(workspaces.first?.lastScannedAt?.timeIntervalSince1970, 25)
      XCTAssertEqual(workspaces.first?.aliases.contains(selectedAlias.path), true)
      XCTAssertEqual(try store.repositoryPathForLookup(selectedAlias.path), real)
      let claim = try XCTUnwrap(store.list().first)
      XCTAssertEqual(try store.list().count, 1)
      XCTAssertEqual(claim.id, "new")
      XCTAssertEqual(claim.summary, "New")
      XCTAssertEqual(claim.createdAt.timeIntervalSince1970, 5)
      XCTAssertEqual(claim.heartbeatAt.timeIntervalSince1970, 30)
    }
  }

  func testSingleLegacyCustomWorkspaceNameSurvivesMigrationAndReselection() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let target = directory.appendingPathComponent("orchard")
    let alias = directory.appendingPathComponent("selected-orchard")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql:
        "INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('custom', '\(alias.path)', 'North orchard', 10, 0); PRAGMA user_version = 0;"
    )
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().first?.name, "North orchard")
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, true)
    let returned = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(returned.name, "North orchard")
    XCTAssertEqual(try store.listWorkspaces().first?.name, "North orchard")
    XCTAssertEqual(returned.id, "custom")
    XCTAssertEqual(returned.path, target.path)
  }

  func testLiveStableMigrationChoiceNeverAuthorizesAnInterposedSymlinkTarget() throws {
    for mode in ["stable", "redirect-after-live-result", "initially-redirected"] {
      let fixture = try makeOwnedDirectoryFixture()
      defer { removeOwnedDirectoryFixture(fixture) }
      let root = fixture.url
      let selected = root.appendingPathComponent("A")
      let other = root.appendingPathComponent("B")
      let moved = root.appendingPathComponent("moved-A")
      for path in [selected, other] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) }
      let selectedOwned = try OwnedDirectory.open(path: selected.path)
      let otherOwned = try OwnedDirectory.open(path: other.path)
      XCTAssertFalse(selectedOwned.hasSameIdentity(as: otherOwned))
      let setup = LogbookStore(runtime: fixtureRuntime, databaseURL: root.appendingPathComponent("logbook.sqlite3"))
      try setup.prepare()
      try runSQLite(
        databaseURL: setup.databaseURL,
        sql:
          "INSERT INTO workspaces (id, path, name, added_at) VALUES ('selected', '\(selected.path)', 'Chosen A', 1); PRAGMA user_version = 0;"
      )
      if mode == "initially-redirected" {
        try FileManager.default.moveItem(at: selected, to: moved)
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: other)
      }
      let phases = MigrationIdentityObservations()
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: setup.databaseURL,
        testHooks: LogbookStoreTestHooks(
          workspaceMigrationIdentityWillChoose: { workspace, stable in
            XCTAssertEqual(workspace.path, selected.path)
            XCTAssertEqual(stable, mode != "initially-redirected", "Observer must follow the actual stable-path result")
            phases.record("will")
            if mode == "redirect-after-live-result" {
              do {
                try FileManager.default.moveItem(at: selected, to: moved)
                try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: other)
              } catch { XCTFail("Native workspace redirection failed: \(error)") }
              XCTAssertEqual(canonicalPath(selected), canonicalPath(other))
              XCTAssertFalse(selectedOwned.matchesCurrentPath)
            }
          },
          workspaceMigrationIdentityDidChoose: { _, identity in
            phases.record("did")
            XCTAssertEqual(identity, selected.path, "Interposed B must never become the chosen durable grant")
            if mode == "redirect-after-live-result" {
              do {
                try FileManager.default.removeItem(at: selected)
                try FileManager.default.moveItem(at: moved, to: selected)
              } catch { XCTFail("Native workspace restoration failed: \(error)") }
              XCTAssertTrue(selectedOwned.matchesCurrentPath)
            }
          }))
      try store.prepare()
      XCTAssertEqual(phases.values, ["will", "did"])
      let grants = try store.listWorkspaces()
      XCTAssertEqual(grants.map(\.path), [selected.path], "B must never become a durable authorized workspace")
      XCTAssertEqual(grants.map(\.name), ["Chosen A"])
      XCTAssertEqual(grants.map(\.requiresReselection), [mode == "initially-redirected"])
      XCTAssertEqual(grants.first?.hasStablePath, mode != "initially-redirected")
      XCTAssertFalse(pathIsInsideWorkspace(other.path, workspaces: grants.map(\.path)), "B must remain outside the selected grant")
      XCTAssertEqual(
        try LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL).listWorkspaces(), grants,
        "Fresh readers must retain A's grant")
      try store.prepare()
      XCTAssertEqual(try store.listWorkspaces(), grants)
    }
  }

  func testVersionZeroWithModernColumnsKeepsAliasesInertUntilWorkspaceReselection() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repository", isDirectory: true)
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    try store.prepare()
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          worktree_path, pr_url, pr_state, check_status, status, created_at, updated_at, heartbeat_at, harness_activity_at)
        VALUES ('canonical', 'owner', 'codex', '\(repository.path)', 'repository', 'Project', 'feature', 'Old',
          '\(repository.path)/old-worktree', 'https://github.com/acme/app/pull/1', 'draft', 'failing', 'active', 20, 100, 230, 90);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          worktree_path, pr_url, pr_state, check_status, status, created_at, updated_at, heartbeat_at, harness_activity_at)
        VALUES ('alias', 'owner', 'codex', '\(alias.path)', 'alias', 'Project', 'feature', 'New',
          '\(alias.path)/new-worktree', 'https://github.com/acme/app/pull/2', 'open', 'passing', 'waiting', 10, 200, 220, 80);
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order)
        VALUES ('workspace-alias', '\(alias.path)', 'alias', 10, 15, 0);
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order)
        VALUES ('workspace-canonical', '\(repository.path)', 'Custom canonical name', 20, 25, 1);
        PRAGMA user_version = 0;
        """)

    for _ in 0..<2 {
      try store.prepare()
      XCTAssertEqual(try store.list().count, 2)
      XCTAssertEqual(try store.listWorkspaces().count, 2)
      XCTAssertEqual(try store.listWorkspaces().first { $0.id == "workspace-alias" }?.requiresReselection, true)
      XCTAssertEqual(try store.repositoryPathForLookup(alias.path), alias.path)
    }
    let middle = directory.appendingPathComponent("middle-workspace")
    try FileManager.default.createDirectory(at: middle, withIntermediateDirectories: true)
    let middleWorkspace = try store.addWorkspace(path: middle.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql:
        "UPDATE workspaces SET sort_order = 2 WHERE id = 'workspace-canonical'; UPDATE workspaces SET sort_order = 1 WHERE id = '\(middleWorkspace.id)';"
    )
    let selectedWorkspace = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(selectedWorkspace.name, "Custom canonical name")
    for _ in 0..<2 {
      try store.prepare()
      let items = try store.list()
      XCTAssertEqual(items.count, 1)
      XCTAssertEqual(items.first?.id, "alias")
      XCTAssertEqual(items.first?.repositoryPath, canonicalWorkspacePath(repository.path))
      XCTAssertEqual(items.first?.summary, "New", "Latest updatedAt must select version-zero survivor details after reselection")
      XCTAssertEqual(items.first?.worktreePath, alias.appendingPathComponent("new-worktree").path)
      XCTAssertEqual(items.first?.pullRequestURL, "https://github.com/acme/app/pull/2")
      XCTAssertEqual(items.first?.pullRequestState, .open)
      XCTAssertEqual(items.first?.createdAt.timeIntervalSince1970, 10)
      XCTAssertEqual(items.first?.updatedAt.timeIntervalSince1970, 200)
      XCTAssertEqual(items.first?.heartbeatAt.timeIntervalSince1970, 230)
      XCTAssertEqual(items.first?.harnessActivityAt?.timeIntervalSince1970, 90)
      XCTAssertEqual(items.first?.status, .waiting)
      XCTAssertEqual(items.first?.checkStatus, .passing)
      let workspaces = try store.listWorkspaces()
      XCTAssertEqual(workspaces.count, 2)
      XCTAssertEqual(workspaces.first?.id, "workspace-canonical")
      XCTAssertEqual(workspaces.first?.path, repository.path)
      XCTAssertEqual(workspaces.first?.name, "Custom canonical name")
      XCTAssertEqual(workspaces.first?.addedAt.timeIntervalSince1970, 10)
      XCTAssertEqual(workspaces.first?.lastScannedAt?.timeIntervalSince1970, 25)
      XCTAssertEqual(workspaces.map(\.id), ["workspace-canonical", middleWorkspace.id])
      XCTAssertEqual(try store.repositoryPathForLookup(alias.path), canonicalWorkspacePath(repository.path))
    }
    XCTAssertEqual(
      try store.register(
        WorkRegistration(sessionID: "owner", harness: "codex", repositoryPath: alias.path, branch: "feature", summary: "Next")
      ).id, "alias")
  }

  func testLegacyMigrationKeepsUnselectedExternalAliasClaimInert() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    let repository = workspace.appendingPathComponent("repository", isDirectory: true)
    let externalAlias = directory.appendingPathComponent("external-alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: externalAlias, withDestinationURL: repository)
    _ = try store.addWorkspace(path: workspace.path)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          worktree_path, check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('canonical', 'owner', 'codex', '\(repository.path)', 'repository', 'Project', 'feature', 'Canonical',
          NULL, 'passing', 'active', 10, 20, 20);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          worktree_path, check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('external', 'owner', 'codex', '\(externalAlias.path)', 'external-alias', 'Project', 'feature', 'External',
          '\(externalAlias.path)', 'failing', 'waiting', 10, 30, 30);
        PRAGMA user_version = 0;
        """)

    try store.prepare()
    let claims = try store.list()
    XCTAssertEqual(claims.count, 2)
    XCTAssertEqual(claims.first { $0.id == "canonical" }?.repositoryPath, canonicalWorkspacePath(repository.path))
    XCTAssertEqual(claims.first { $0.id == "external" }?.repositoryPath, externalAlias.standardizedFileURL.path)
    XCTAssertEqual(claims.first { $0.id == "external" }?.worktreePath, externalAlias.standardizedFileURL.path)
    XCTAssertEqual(claims.first { $0.id == "external" }?.status, .waiting)
    XCTAssertEqual(claims.first { $0.id == "external" }?.checkStatus, .failing)
    try store.prepare()
    XCTAssertEqual(try store.list().count, 2)
  }

  func testUnprovableLegacyGrantStaysInertAfterRestorationUntilExplicitReselection() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let selected = directory.appendingPathComponent("selected")
    let original = directory.appendingPathComponent("original")
    let redirected = directory.appendingPathComponent("redirected")
    let unrelated = directory.appendingPathComponent("unrelated")
    let oldAlias = directory.appendingPathComponent("old-alias")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: original)
    try FileManager.default.createSymbolicLink(at: unrelated, withDestinationURL: redirected)
    try FileManager.default.createSymbolicLink(at: oldAlias, withDestinationURL: original)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('legacy', '\(selected.path)', 'selected', 10, 0);
        INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('other', '\(unrelated.path)', 'unrelated', 20, 1);
        INSERT INTO workspace_aliases (workspace_id, path) VALUES ('legacy', '\(oldAlias.path)');
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, theme, branch, summary,
          check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('claim', 'owner', 'codex', '\(selected.path)', 'selected', 'Theme', 'main', 'Keep', 'unknown', 'active', 10, 20, 30);
        PRAGMA user_version = 0;
        """)
    try FileManager.default.removeItem(at: selected)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: redirected)
    try store.prepare()
    try store.prepare()
    XCTAssertEqual(try store.list().map(\.id), ["claim"])
    XCTAssertEqual(try store.listWorkspaces().count, 2)
    XCTAssertTrue(try store.listWorkspaces().allSatisfy(\.requiresReselection))
    try FileManager.default.removeItem(at: selected)
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == "legacy" }?.requiresReselection, true)
    let authorized = try store.addWorkspace(path: selected.path)
    XCTAssertEqual(authorized.id, "legacy")
    XCTAssertEqual(authorized.addedAt.timeIntervalSince1970, 10)
    XCTAssertTrue(authorized.aliases.isEmpty)
    XCTAssertFalse(authorized.requiresReselection)
    XCTAssertEqual(try store.list().map(\.id), ["claim"])
    XCTAssertEqual(try store.listWorkspaces().first { $0.id == "other" }?.requiresReselection, true)
    XCTAssertEqual(try store.repositoryPathForLookup(oldAlias.path), oldAlias.path)
  }

  func testUnavailableLegacyWorkspaceRemainsInertUntilSelectedAgain() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let unavailable = directory.appendingPathComponent("unavailable")
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('legacy', '\(unavailable.path)', 'unavailable', 10, 0);
        PRAGMA user_version = 0;
        """)
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, true)
    XCTAssertEqual(try store.repositoryPathForLookup(unavailable.path), unavailable.path)
    try FileManager.default.createDirectory(at: unavailable, withIntermediateDirectories: true)
    let nested = unavailable.appendingPathComponent("nested")
    let alias = unavailable.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, true)
    XCTAssertEqual(try store.repositoryPathForLookup(alias.path), alias.path)
    XCTAssertEqual(try store.addWorkspace(path: unavailable.path).id, "legacy")
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, false)
    XCTAssertEqual(try store.repositoryPathForLookup(alias.path), canonicalWorkspacePath(nested.path))
  }

  func testReselectingUnprovenAliasRetainsIdentityAndOrderWithoutCanonicalTarget() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let target = directory.appendingPathComponent("target")
    let alias = directory.appendingPathComponent("alias")
    let later = directory.appendingPathComponent("later")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order) VALUES ('alias-id', '\(alias.path)', 'Preserved legacy name', 10, 35, 0);
        INSERT INTO workspaces (id, path, name, added_at, sort_order) VALUES ('later-id', '\(later.path)', 'later', 20, 1);
        PRAGMA user_version = 0;
        """)
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().map(\.id), ["alias-id", "later-id"])
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, true)
    let selected = try store.addWorkspace(path: alias.path)
    XCTAssertEqual(selected.id, "alias-id")
    XCTAssertEqual(selected.name, "Preserved legacy name")
    XCTAssertEqual(selected.path, target.path)
    XCTAssertEqual(selected.addedAt.timeIntervalSince1970, 10)
    XCTAssertEqual(try store.listWorkspaces().map(\.id), ["alias-id", "later-id"])
    XCTAssertEqual(try store.listWorkspaces().first?.name, "Preserved legacy name")
    XCTAssertFalse(selected.requiresReselection)
    XCTAssertNil(selected.lastScannedAt)
    XCTAssertNil(try store.listWorkspaces().first?.lastScannedAt)
  }

  func testReselectingRestoredLegacyFolderClearsItsUnprovenScanDate() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()
    let unavailable = directory.appendingPathComponent("restored")
    let later = directory.appendingPathComponent("later")
    try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order)
        VALUES ('restored-id', '\(unavailable.path)', 'Restored name', 10, 35, 0),
               ('later-id', '\(later.path)', 'Later name', 20, 25, 1);
        PRAGMA user_version = 0;
        """)
    try store.prepare()
    XCTAssertEqual(try store.listWorkspaces().first?.requiresReselection, true)
    XCTAssertEqual(try store.listWorkspaces().first?.lastScannedAt?.timeIntervalSince1970, 35)
    try FileManager.default.createDirectory(at: unavailable, withIntermediateDirectories: true)
    let selected = try store.addWorkspace(path: unavailable.path)
    XCTAssertEqual(selected.id, "restored-id")
    XCTAssertEqual(selected.name, "Restored name")
    XCTAssertNil(selected.lastScannedAt)
    XCTAssertEqual(try store.listWorkspaces().map(\.id), ["restored-id", "later-id"])
    XCTAssertEqual(try store.listWorkspaces().last?.lastScannedAt?.timeIntervalSince1970, 25)
    XCTAssertEqual(try store.addWorkspace(path: unavailable.path).id, "restored-id")
    XCTAssertNil(try store.listWorkspaces().first?.lastScannedAt)
  }

  func testCorruptDatabaseProducesAStorageError() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("corrupt.sqlite3")
    try Data("not a sqlite database".utf8).write(to: databaseURL)
    XCTAssertThrowsError(try LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL).prepare()) { error in
      guard case LogbookError.database = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertFalse(error.localizedDescription.isEmpty)
    }
  }

  func testConcurrentRegistrationOfSameIdentityIsIdempotent() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }

    try await withThrowingTaskGroup(of: WorkItem.self) { group in
      for index in 0..<12 { group.addTask { try registerWork(in: store, summary: "Attempt \(index)") } }
      var ids: Set<String> = []
      for try await item in group { ids.insert(item.id) }
      XCTAssertEqual(ids.count, 1)
    }
    XCTAssertEqual(try store.list().count, 1)
  }

  func testConcurrentHeartbeatCannotRevertAStatusChange() throws {
    let directory = try makeTemporaryDirectory(prefix: "LogbookHeartbeatOverlap")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let contender = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL, busyTimeoutMilliseconds: 25)
    let item = try registerWork(in: contender)
    let nestedWrite = NestedWriteResult()
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixtureRuntime.now() }), databaseURL: databaseURL,
      mutationReadHook: {
        do {
          _ = try contender.update(id: item.id, status: .waiting)
          nestedWrite.record("succeeded")
        } catch { nestedWrite.record(error.localizedDescription) }
      })
    _ = try store.heartbeat(id: item.id)
    XCTAssertTrue(nestedWrite.message?.localizedCaseInsensitiveContains("locked") == true, nestedWrite.message ?? "No nested write")
    _ = try contender.update(id: item.id, status: .waiting)
    XCTAssertEqual(try store.item(id: item.id).status, .waiting)
  }

  func testUpdateHoldsItsWriteTransactionBeforeReading() throws {
    let directory = try makeTemporaryDirectory(prefix: "LogbookTransactionOverlap")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let contender = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL, busyTimeoutMilliseconds: 25)
    let item = try registerWork(in: contender)
    let nestedWrite = NestedWriteResult()
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixtureRuntime.now() }), databaseURL: databaseURL,
      mutationReadHook: {
        do {
          _ = try contender.heartbeat(id: item.id)
          nestedWrite.record("succeeded")
        } catch { nestedWrite.record(error.localizedDescription) }
      })

    _ = try store.update(id: item.id, status: .waiting)
    XCTAssertTrue(nestedWrite.message?.localizedCaseInsensitiveContains("locked") == true, nestedWrite.message ?? "No nested write")
    XCTAssertEqual(try store.item(id: item.id).status, .waiting)
  }

  func testHandoffHoldsItsWriteTransactionBeforeReading() throws {
    let directory = try makeTemporaryDirectory(prefix: "LogbookHandoffOverlap")
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("logbook.sqlite3")
    let metadataStore = LogbookStore(runtime: fixtureRuntime, databaseURL: databaseURL, busyTimeoutMilliseconds: 25)
    let item = try registerWork(in: metadataStore, summary: "Before handoff")
    let nestedWrite = NestedWriteResult()
    let handoffStore = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixtureRuntime.now() }), databaseURL: databaseURL,
      mutationReadHook: {
        do {
          _ = try metadataStore.update(id: item.id, summary: "Concurrent metadata")
          nestedWrite.record("succeeded")
        } catch { nestedWrite.record(error.localizedDescription) }
      })

    _ = try handoffStore.handoff(id: item.id, toSessionID: "next-owner", harness: "claude-code")
    XCTAssertTrue(nestedWrite.message?.localizedCaseInsensitiveContains("locked") == true, nestedWrite.message ?? "No nested write")
    _ = try metadataStore.update(id: item.id, summary: "Concurrent metadata")
    let finalItem = try metadataStore.item(id: item.id)
    XCTAssertEqual(finalItem.sessionID, "next-owner")
    XCTAssertEqual(finalItem.harness, "claude-code")
    XCTAssertEqual(finalItem.summary, "Concurrent metadata")
  }

  func testFailedRegistrationRollsBackItsTransaction() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repository")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    _ = try store.addWorkspace(path: directory.path)
    let original = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    try runSQLite(
      databaseURL: store.databaseURL,
      sql: """
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          status, created_at, updated_at, heartbeat_at, harness_activity_at)
        VALUES ('alias-duplicate', 'owner', 'codex', '\(alias.path)', 'alias', 'main', 'Alias detail',
          'waiting', 1, 3000000000, 3000000001, 3000000002);
        CREATE TRIGGER reject_registration_update
        BEFORE UPDATE OF summary ON work_items WHEN NEW.summary = 'Replacement'
        BEGIN
          SELECT RAISE(ABORT, 'registration update rejected');
        END;
        """)
    let before = try runSQLite(
      databaseURL: store.databaseURL,
      sql: "SELECT id, repository_path, summary, created_at, updated_at, heartbeat_at, harness_activity_at FROM work_items ORDER BY id;")
    XCTAssertThrowsError(
      try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main", summary: "Replacement")
    ) { error in
      guard case LogbookError.database = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(error.localizedDescription.contains("registration update rejected"))
    }
    XCTAssertEqual(
      try runSQLite(
        databaseURL: store.databaseURL,
        sql: "SELECT id, repository_path, summary, created_at, updated_at, heartbeat_at, harness_activity_at FROM work_items ORDER BY id;"),
      before)
    XCTAssertEqual(try store.list().count, 2)
    XCTAssertEqual(try store.item(id: original.id).summary, original.summary)
  }

  private enum ExpectedError { case invalid, notFound }

  private func assertLogbookError<Value>(
    _ operation: @autoclosure () throws -> Value, kind: ExpectedError, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertThrowsError(try operation(), file: file, line: line) { error in
      guard let error = error as? LogbookError else {
        XCTFail("Expected LogbookError, got \(error)", file: file, line: line)
        return
      }
      switch (kind, error) {
      case (.invalid, .invalid), (.notFound, .notFound): break
      default: XCTFail("Wrong LogbookError case: \(error)", file: file, line: line)
      }
    }
  }
}

// The lock retains observer ordering across the Sendable native migration callbacks.
private final class MigrationIdentityObservations: @unchecked Sendable {
  private let lock = NSLock()
  private var observed: [String] = []
  func record(_ phase: String) { lock.withLock { observed.append(phase) } }
  var values: [String] { lock.withLock { observed } }
}

// The hook runs synchronously, and the lock keeps its captured result safe to inspect later.
private final class NestedWriteResult: @unchecked Sendable {
  private let lock = NSLock()
  private var storedMessage: String?

  func record(_ message: String) {
    lock.lock()
    storedMessage = message
    lock.unlock()
  }

  var message: String? {
    lock.lock()
    defer { lock.unlock() }
    return storedMessage
  }
}

// The lock protects the single refusal; the authorizer's unretained context lives through the store call that owns its connection.
private final class NativePrepareRefusal: @unchecked Sendable {
  private let lock = NSLock()
  private let site: String
  private var refusals = 0
  var refusalCount: Int { lock.withLock { refusals } }

  init(site: String) { self.site = site }

  func install(on database: OpaquePointer) {
    XCTAssertEqual(
      sqlite3_set_authorizer(
        database,
        { context, action, table, column, _, _ in
          guard let context, let table, let column, action == SQLITE_READ else { return SQLITE_OK }
          let refusal = Unmanaged<NativePrepareRefusal>.fromOpaque(context).takeUnretainedValue()
          return refusal.authorize(table: String(cString: table), column: String(cString: column))
        }, Unmanaged.passUnretained(self).toOpaque()), SQLITE_OK)
  }

  private func authorize(table: String, column: String) -> Int32 {
    let matches: Bool
    switch site {
    case "canonicalizer": matches = table == "workspaces" && column == "sort_order"
    case "aliases": matches = table == "workspace_aliases" && column == "path"
    default: matches = table == "workspaces" && column == "requires_reselection"
    }
    return lock.withLock {
      guard matches, refusals == 0 else { return SQLITE_OK }
      refusals += 1
      return SQLITE_DENY
    }
  }
}

extension LogbookStoreCoverageTests {
  func testInitiallyUnprovableMigrationGrantRemainsInertWhenRestoredDuringIdentityChoice() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let selected = fixture.url.appendingPathComponent("selected")
    let other = fixture.url.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: other)
    let repository = selected.appendingPathComponent("repo")
    let alias = selected.appendingPathComponent("alias")
    let setup = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.url.appendingPathComponent("claims.sqlite3"))
    try setup.prepare()
    try runSQLite(
      databaseURL: setup.databaseURL,
      sql: """
        INSERT INTO workspaces (id, path, name, added_at) VALUES ('legacy', '\(selected.path)', 'Selected', 1);
        INSERT INTO work_items (id, session_id, harness, repository_path, repository_name, branch, summary,
          check_status, status, created_at, updated_at, heartbeat_at)
        VALUES ('repository', 'owner', 'codex', '\(repository.path)', 'repo', 'main', 'Repository', 'unknown', 'active', 1, 2, 3),
          ('alias', 'owner', 'codex', '\(alias.path)', 'repo', 'main', 'Alias', 'unknown', 'active', 1, 4, 3);
        PRAGMA user_version = 0;
        """)
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(workspaceMigrationIdentityWillChoose: { workspace, stable in
        XCTAssertEqual(workspace.path, selected.path)
        XCTAssertFalse(stable)
        do {
          try FileManager.default.removeItem(at: selected)
          try initializeRepository(at: repository)
          try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
        } catch { XCTFail("Migration restoration failed: \(error)") }
      }))
    try store.prepare()
    let fresh = LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL)
    XCTAssertEqual(try fresh.listWorkspaces().map(\.requiresReselection), [true])
    XCTAssertEqual(Set(try fresh.list().map(\.id)), Set(["repository", "alias"]))
    XCTAssertEqual(try fresh.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path), [])
    XCTAssertTrue(try fresh.list().allSatisfy { $0.harnessActivityAt == nil && $0.heartbeatAt.timeIntervalSince1970 == 3 })
  }

  func testSuccessfulShortAuthorizationReadCannotEscapeExpiredObservationBudget() throws {
    let (base, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let claim = try registerWork(in: base)
    let clock = VirtualObservationClock()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: base.databaseURL,
      observationOptions: ActivityObservationOptions(runtime: fixtureRuntime, timeSource: clock.now, busyWait: fixtureRuntime.wait),
      testHooks: LogbookStoreTestHooks(beforeReadStep: { _, kind in if case .authorization = kind { clock.advance(by: .seconds(3.1)) } }))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: directory.path)) {
      XCTAssertEqual($0.localizedDescription, "Harness activity observation timed out")
    }
    XCTAssertEqual(try base.item(id: claim.id), claim)
  }

  func testNilCheckoutCannotEscapeExpiredObservationBudget() throws {
    let (base, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    _ = try base.addWorkspace(path: directory.path)
    let claim = try registerWork(in: base, repositoryPath: repository.path, branch: "main")
    let clock = VirtualObservationClock()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { _ in
        clock.advance(by: .seconds(3.1))
        return SubprocessOutput(status: 2, standardOutput: Data(), standardError: Data())
      })
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: base.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now, checkoutDiscovery: discovery, busyWait: fixtureRuntime.wait))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: repository.path)) {
      XCTAssertEqual($0.localizedDescription, "Harness activity observation timed out")
    }
    XCTAssertEqual(try base.item(id: claim.id), claim)
  }

  func testObservationSQLiteLockClosesActualFailedOpenHandle() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let path = fixture.url.appendingPathComponent("missing/database.sqlite3")
    var closeResults: [Int32] = []
    var retained: OpaquePointer?
    defer { if let retained { XCTAssertEqual(sqlite3_close(retained), SQLITE_OK) } }
    XCTAssertThrowsError(
      try ObservationSQLiteLock(
        databaseURL: path, failedOpenCreated: { retained = $0 },
        failedOpenClosed: { _, result in
          closeResults.append(result)
          if result == SQLITE_OK { retained = nil }
        })
    ) {
      let error = $0 as NSError
      XCTAssertEqual(error.domain, "ObservationSQLiteLock")
      XCTAssertEqual(error.code, Int(SQLITE_CANTOPEN))
      XCTAssertTrue(error.localizedDescription.contains("Open observation lock at \(path.path)"))
      XCTAssertEqual((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(SQLITE_CANTOPEN))
    }
    XCTAssertEqual(closeResults, [SQLITE_OK], "The actual allocated failed-open handle must reach native close")
  }
}
