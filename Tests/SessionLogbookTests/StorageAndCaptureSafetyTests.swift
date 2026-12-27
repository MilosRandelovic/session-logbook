import CSQLite
import Darwin
import Foundation
import XCTest

@testable import LogbookCore

// The lock protects the result written by the worker until the waiting test reads it.
private final class OrdinaryWriteResult: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Result<WorkItem, Error>?
  private var observedRetries: [Int32] = []
  private var attemptedWrite = false
  func set(_ value: Result<WorkItem, Error>) { lock.withLock { stored = value } }
  var value: Result<WorkItem, Error>? { lock.withLock { stored } }
  func recordRetry(_ result: Int32) -> Bool {
    lock.withLock {
      observedRetries.append(result)
      return observedRetries.count == 1
    }
  }
  var retries: [Int32] { lock.withLock { observedRetries } }
  func recordWriteAttempt() { lock.withLock { attemptedWrite = true } }
  var didAttemptWrite: Bool { lock.withLock { attemptedWrite } }
}

final class StorageAndCaptureSafetyTests: XCTestCase {
  func testHistoricalProofRejectsRegularMarkerRetargetWhileOldAdministrationStaysIntact() throws {
    let directory = try makeTemporaryDirectory(prefix: "AdministrationBinding")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("workspace/repo")
    let newer = directory.appendingPathComponent("newer")
    let oldAdministration = directory.appendingPathComponent("old-administration")
    try initializeRepository(at: repository)
    try FileManager.default.moveItem(at: repository.appendingPathComponent(".git"), to: oldAdministration)
    try initializeRepository(at: newer)
    let marker = repository.appendingPathComponent(".git")
    let newAdministration = newer.appendingPathComponent(".git")
    try Data("gitdir: \(oldAdministration.path)\n".utf8).write(to: marker)
    let oldDirectory = try OwnedDirectory.open(path: oldAdministration.path)
    let oldHead = try Data(contentsOf: oldAdministration.appendingPathComponent("HEAD"))
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    let control = try XCTUnwrap(
      discovery.activityCheckout(
        at: repository.path, inside: repository.deletingLastPathComponent().path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(control.branch, "main")
    let capture = discovery.capture
    let references = HeadSampleCounter()
    discovery.capture = { query in
      let output = try capture(query)
      if query.arguments == ["symbolic-ref", "--quiet", "HEAD"] && references.next() == 2 {
        try Data("gitdir: \(newAdministration.path)\n".utf8).write(to: marker)
      }
      return output
    }
    XCTAssertNil(
      try discovery.activityCheckout(
        at: repository.path, inside: repository.deletingLastPathComponent().path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
      "retargeted administrative binding")
    XCTAssertEqual(references.count, 2)
    XCTAssertTrue(oldDirectory.matchesCurrentPath)
    XCTAssertEqual(try Data(contentsOf: oldAdministration.appendingPathComponent("HEAD")), oldHead)
    XCTAssertEqual(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
        at: repository.path, inside: repository.deletingLastPathComponent().path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))?.branch, "main")
  }

  func testTransientNativePipeFailuresRetryToCompleteOutputAndJoinBothReaders() throws {
    for failure in ["poll EINTR", "read EINTR", "read EAGAIN"] {
      let calls = HeadSampleCounter()
      let exits = PipeReaderExits()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      if failure == "poll EINTR" {
        capture.pollPipe = { descriptor, count, timeout in
          if calls.next() == 1 {
            errno = EINTR
            return -1
          }
          return Darwin.poll(descriptor, count, timeout)
        }
      } else {
        capture.readPipe = { descriptor, buffer, count in
          if calls.next() == 1 {
            errno = failure == "read EINTR" ? EINTR : EAGAIN
            return -1
          }
          return Darwin.read(descriptor, buffer, count)
        }
      }
      let outcome = Result {
        try capture.run(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2; exit 7"], timeout: 2,
          afterLaunch: nil, onReaderExit: exits.record)
      }
      XCTAssertNoThrow(try outcome.get(), failure)
      XCTAssertEqual(exits.count, 2, failure)
      guard case .success(let result) = outcome else { continue }
      XCTAssertEqual(result.standardOutput, Data("stdout".utf8), failure)
      XCTAssertEqual(result.standardError, Data("stderr".utf8), failure)
      XCTAssertEqual(result.status, 7, failure)
      XCTAssertGreaterThan(calls.count, 1, failure)
    }
  }

  func testOrdinaryConnectionKeepsNativeBusyTimeoutAndCommitsAfterLeaseRelease() throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try setup.prepare()
    let retryArrived = DispatchSemaphore(value: 0)
    let allowRetry = DispatchSemaphore(value: 0)
    let outcome = OrdinaryWriteResult()
    let hooks = LogbookStoreTestHooks(
      connectionPrepared: { database in
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, "PRAGMA busy_timeout", -1, &statement, nil), SQLITE_OK)
        guard let statement else { return }
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 5_000)
      }, beforeRawExecution: { _, sql in if sql == "BEGIN IMMEDIATE" { outcome.recordWriteAttempt() } },
      rawRetry: { result, _ in
        if outcome.recordRetry(result) {
          retryArrived.signal()
          _ = allowRetry.wait(timeout: .now() + 30)
        }
      })
    let writer = LogbookStore(runtime: fixtureRuntime, databaseURL: setup.databaseURL, testHooks: hooks)
    var lease: OpaquePointer?
    XCTAssertEqual(sqlite3_open_v2(setup.databaseURL.path, &lease, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
    guard let lease else { return }
    defer {
      sqlite3_exec(lease, "ROLLBACK", nil, nil, nil);
      sqlite3_close(lease)
    }
    XCTAssertEqual(sqlite3_exec(lease, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
    let started = DispatchSemaphore(value: 0)
    let finished = DispatchGroup()
    defer {
      sqlite3_exec(lease, "ROLLBACK", nil, nil, nil)
      allowRetry.signal()
      XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
    }
    finished.enter()
    DispatchQueue.global().async {
      started.signal()
      outcome.set(Result { try registerWork(in: writer, sessionID: "ordinary", repositoryPath: "/work/repo") })
      finished.leave()
    }
    XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
    // The writer first waits out SQLite's own five-second busy timeout, so the bound leaves room for that on a loaded machine.
    // The test asserts that default timeout itself (connectionPrepared checks 5_000), so it cannot shorten the wait as `testCompetingRecipientGlobalContactAdmissionsAndDeliveryClaims` does.
    XCTAssertEqual(retryArrived.wait(timeout: .now() + 30), .success)
    XCTAssertTrue(outcome.didAttemptWrite)
    XCTAssertEqual(outcome.retries.first, SQLITE_BUSY)
    XCTAssertEqual(finished.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(sqlite3_exec(lease, "ROLLBACK", nil, nil, nil), SQLITE_OK)
    allowRetry.signal()
    XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
    XCTAssertNotNil(try outcome.value?.get())
    XCTAssertEqual(try setup.list().count, 1)
  }

  func testSelectedInRootWorktreeAliasCanonicalizesAndCreditsCurrentCheckout() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = directory.appendingPathComponent("selected")
    let repository = workspace.appendingPathComponent("repo")
    let worktree = workspace.appendingPathComponent("linked")
    let alias = workspace.appendingPathComponent("linked-alias")
    let external = directory.appendingPathComponent("external")
    let escape = workspace.appendingPathComponent("escape")
    try initializeRepository(at: repository)
    try runGit(["worktree", "add", "-b", "feature", worktree.path], at: repository)
    try initializeRepository(at: external)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: worktree)
    try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: external)
    _ = try store.addWorkspace(path: workspace.path)
    let claim = try registerWork(
      in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature", worktreePath: alias.path)
    XCTAssertEqual(claim.worktreePath, canonicalWorkspacePath(alias.path))
    let credited = try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: worktree.path)
    XCTAssertEqual(credited.map(\.id), [claim.id])
    XCTAssertNotNil(try store.item(id: claim.id).harnessActivityAt)
    let inert = try registerWork(
      in: store, sessionID: "outside", repositoryPath: repository.path, branch: "main", worktreePath: escape.path)
    XCTAssertEqual(inert.worktreePath, escape.standardizedFileURL.path)
    XCTAssertTrue(try store.observeActivity(sessionID: "outside", harness: "codex", workingDirectory: escape.path).isEmpty)
    XCTAssertNil(try store.item(id: inert.id).harnessActivityAt)
  }

  func testSharedWorkspaceContainmentUsesFixedAliasAndSelectedAliases() throws {
    let directory = try makeTemporaryDirectory(prefix: "SharedWorkspaceContainment")
    defer { try? FileManager.default.removeItem(at: directory) }
    let canonical = canonicalPath(directory)
    guard canonical.hasPrefix("/private/var/") else {
      return XCTFail("The fixture needs the temporary directory under macOS's fixed /var alias, but it is \(canonical)")
    }
    let selected = URL(fileURLWithPath: canonical).appendingPathComponent("selected")
    let inside = selected.appendingPathComponent("inside")
    let alias = directory.appendingPathComponent("selected-alias")
    let outside = directory.appendingPathComponent("outside")
    let escape = selected.appendingPathComponent("escape")
    try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
    try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)
    let varInside = inside.path.replacingOccurrences(of: "/private/var/", with: "/var/")
    XCTAssertTrue(pathIsInsideWorkspace(varInside, workspaces: [selected.path]))
    XCTAssertTrue(
      pathIsInsideWorkspace(alias.appendingPathComponent("inside").path, workspaces: [selected.path], aliases: [alias.path: selected.path]))
    XCTAssertFalse(pathIsInsideWorkspace(alias.appendingPathComponent("inside").path, workspaces: [selected.path]))
    XCTAssertFalse(pathIsInsideWorkspace(escape.path, workspaces: [selected.path]))
    XCTAssertFalse(pathIsInsideWorkspace(escape.appendingPathComponent("missing").path, workspaces: [selected.path]))
    XCTAssertFalse(pathIsInsideWorkspace(outside.path, workspaces: [selected.path]))
  }

  func testPrivateVarGrantAuthorizesVarSpellingWithoutStoredAlias() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let physical = canonicalPath(directory)
    guard physical.hasPrefix("/private/var/") else {
      return XCTFail("The fixture needs the temporary directory under macOS's fixed /var alias, but it is \(physical)")
    }
    let selected = URL(fileURLWithPath: physical).appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let link = selected.appendingPathComponent("repository-link")
    try initializeRepository(at: repository)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repository)
    let root = try store.addWorkspace(path: selected.path)
    XCTAssertTrue(root.aliases.isEmpty)
    let varLink = link.path.replacingOccurrences(of: "/private/var/", with: "/var/")
    let canonical = try registerWork(in: store, sessionID: "owner", repositoryPath: repository.path, branch: "main")
    let alias = try registerWork(in: store, sessionID: "owner", repositoryPath: varLink, branch: "main")
    XCTAssertEqual(alias.id, canonical.id)
    XCTAssertEqual(alias.repositoryPath, canonical.repositoryPath)
    XCTAssertNotEqual(alias.repositoryPath, varLink)
    XCTAssertEqual(try store.repositoryPathForLookup(varLink), canonical.repositoryPath)
    XCTAssertEqual(try store.repositoryPathForLookup(repository.path), canonical.repositoryPath)
    XCTAssertEqual(try store.list().count, 1)
    XCTAssertEqual(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: varLink).map(\.id), [canonical.id])
    XCTAssertNotNil(try store.item(id: canonical.id).harnessActivityAt)
  }

  func testPipeReadFailurePreservesExactStreamAndPOSIXCauseAfterBothReadersJoin() throws {
    for stream in ["stdout", "stderr"] {
      let probe = FatalPipeFailureProbe(stream: stream, operation: "Read")
      let exits = PipeReaderExits()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.pollPipe = probe.poll
      capture.readPipe = probe.read
      capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
      XCTAssertThrowsError(
        try capture.run(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2; while :; do :; done"],
          timeout: 5, afterLaunch: nil, onReaderExit: exits.record)
      ) { error in assertNativePOSIXRefusal(error, code: EIO, operation: "Read \(stream) for sh") }
      XCTAssertEqual(probe.failureCount, 1)
      XCTAssertTrue(probe.unaffectedNativeOperations)
      XCTAssertEqual(exits.count, 2)
      let pid = try XCTUnwrap(probe.pid)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD)
      XCTAssertEqual(Darwin.kill(pid, 0), -1)
      XCTAssertEqual(errno, ESRCH)
    }
  }
}

// The lock protects the reader-exit count shared between output queues and the test.
private final class PipeReaderExits: @unchecked Sendable {
  private let lock = NSLock()
  private var storedCount = 0
  func record() { lock.withLock { storedCount += 1 } }
  var count: Int { lock.withLock { storedCount } }
}

// The lock owns the one-shot progress-handler state across SQLite's read callback and test assertions.
private final class ReadInterruption: @unchecked Sendable {
  private let lock = NSLock()
  private var installed = false
  private var fired = false
  var didInstall: Bool { lock.withLock { installed } }
  var didFire: Bool { lock.withLock { fired } }
  private func interruptOnce() -> Int32 {
    lock.withLock {
      guard !fired else { return 0 }
      fired = true
      return 1
    }
  }
  func beforeStep(_ database: OpaquePointer, kind: LogbookStoreReadKind, target: LogbookStoreReadKind) {
    clear(database)
    guard String(describing: kind) == String(describing: target) else { return }
    let shouldInstall = lock.withLock { () -> Bool in
      if installed { return false }
      installed = true
      return true
    }
    if shouldInstall {
      sqlite3_progress_handler(
        database, 1,
        { context in
          guard let context else { return 0 }
          return Unmanaged<ReadInterruption>.fromOpaque(context).takeUnretainedValue().interruptOnce()
        }, Unmanaged.passUnretained(self).toOpaque())
    }
  }
  func clear(_ database: OpaquePointer) { sqlite3_progress_handler(database, 0, nil, nil) }
}

extension StorageAndCaptureSafetyTests {
  private func assertReaderPropagatesInterruption(_ target: LogbookStoreReadKind) throws {
    let (setup, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
    let root = try setup.addWorkspace(path: selected.path)
    let item = try registerWork(in: setup, repositoryPath: selected.appendingPathComponent("repo").path)
    let interruption = ReadInterruption()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(
        beforeReadStep: { database, kind in interruption.beforeStep(database, kind: kind, target: target) },
        beforeRawExecution: { database, _ in interruption.clear(database) }))
    XCTAssertThrowsError(
      try {
        switch target {
        case .workspaces, .aliases: _ = try store.listWorkspaces()
        case .items: _ = try store.list()
        case .item: _ = try store.item(id: item.id)
        case .workspace: _ = try store.addWorkspace(path: selected.path)
        case .scalar:
          let another = directory.appendingPathComponent("another")
          try FileManager.default.createDirectory(at: another, withIntermediateDirectories: true)
          _ = try store.addWorkspace(path: another.path)
        case .columns: try store.prepare()
        case .authorization: _ = try store.repositoryPathForLookup(root.path)
        }
      }()
    ) { error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Expected storage interruption, got \(error)") }
      XCTAssertTrue(message.localizedCaseInsensitiveContains("interrupt"), message)
    }
    XCTAssertTrue(interruption.didInstall, "No read step observed for \(target)")
    XCTAssertTrue(interruption.didFire, "No native interruption fired for \(target)")
  }

  func testWorkspaceReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.workspaces) }
  func testAliasReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.aliases) }
  func testItemsReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.items) }
  func testItemReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.item) }
  func testWorkspaceGuardPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.workspace) }
  func testScalarReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.scalar) }
  func testColumnsReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.columns) }
  func testAuthorizationReaderPropagatesNativeInterruption() throws { try assertReaderPropagatesInterruption(.authorization) }

  func testVersionZeroCanonicalWorkspaceReadInterruptionRollsBackClaimsGrantsAliasesAndSchema() throws {
    let (setup, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 100) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = try setup.addWorkspace(path: directory.path)
    _ = try registerWork(in: setup, repositoryPath: directory.path)
    try runSQLite(
      databaseURL: setup.databaseURL,
      sql: """
        INSERT INTO workspace_aliases (path, workspace_id) VALUES ('/legacy/alias', '\(root.id)');
        PRAGMA user_version = 0;
        """)
    let snapshotSQL = """
      SELECT * FROM work_items ORDER BY id;
      SELECT * FROM workspaces ORDER BY id;
      SELECT * FROM workspace_aliases ORDER BY path;
      SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name;
      PRAGMA user_version;
      """
    let before = try runSQLite(databaseURL: setup.databaseURL, sql: snapshotSQL)
    let interruption = ReadInterruption()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      testHooks: LogbookStoreTestHooks(
        beforeReadStep: { database, kind in interruption.beforeStep(database, kind: kind, target: .workspaces) },
        beforeRawExecution: { database, _ in interruption.clear(database) }))
    XCTAssertThrowsError(try store.prepare()) { error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Wrong error: \(error)") }
      XCTAssertTrue(message.localizedCaseInsensitiveContains("interrupt"), message)
    }
    XCTAssertTrue(interruption.didInstall)
    XCTAssertTrue(interruption.didFire)
    XCTAssertEqual(try runSQLite(databaseURL: setup.databaseURL, sql: snapshotSQL), before)
  }

  func testSnapshotKeepsOldGrantsAndClaimsWhileWalWriterConvergesNewAlias() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let (store, directory) = try makeTemporaryStore(now: clock.callAsFunction)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selected = directory.appendingPathComponent("selected")
    let repository = selected.appendingPathComponent("repo")
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
    _ = try store.addWorkspace(path: selected.path)
    let canonical = try registerWork(
      in: store, sessionID: "owner", repositoryPath: repository.path, branch: "feature", summary: "Canonical")
    clock.set(Date(timeIntervalSince1970: 200))
    let oldAlias = try registerWork(
      in: store, sessionID: "owner", repositoryPath: alias.appendingPathComponent("repo").path, branch: "feature", summary: "Alias")
    XCTAssertNotEqual(canonical.id, oldAlias.id)
    let baselineGrants = try store.listWorkspaces()
    XCTAssertFalse(baselineGrants[0].aliases.contains(alias.path))
    let writer = LogbookStore(runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: store.databaseURL)
    let reader = LogbookStore(
      runtime: fixtureRuntime.replacingNow(clock.callAsFunction), databaseURL: store.databaseURL,
      testHooks: LogbookStoreTestHooks(snapshotRootsRead: { _ = try writer.addWorkspace(path: alias.path) }))
    let old = try reader.snapshot(repositoryPath: alias.appendingPathComponent("repo").path)
    XCTAssertEqual(old.workspaces, baselineGrants)
    XCTAssertFalse(old.workspaces[0].aliases.contains(alias.path))
    XCTAssertEqual(old.workspaces.count, 1)
    XCTAssertEqual(Set(old.items.map(\.id)), Set([canonical.id, oldAlias.id]))
    XCTAssertEqual(old.repositoryPath, alias.appendingPathComponent("repo").path)
    let current = try store.snapshot(repositoryPath: alias.appendingPathComponent("repo").path)
    XCTAssertEqual(current.workspaces.count, 1)
    XCTAssertTrue(current.workspaces[0].aliases.contains(alias.path))
    XCTAssertEqual(current.items.count, 1)
    XCTAssertEqual(current.items[0].summary, "Alias")
    XCTAssertEqual(current.repositoryPath, canonicalWorkspacePath(repository.path))
  }
}

// The lock serializes HEAD sample numbering when the descriptor reader is called from an injected callback.
private final class HeadSampleCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var storedCount = 0
  func next() -> Int {
    lock.withLock {
      storedCount += 1;
      return storedCount
    }
  }
  var count: Int { lock.withLock { storedCount } }
}

extension StorageAndCaptureSafetyTests {
  func testHistoricalHeadProofRejectsEachChangedStatComponent() throws {
    let directory = try makeTemporaryDirectory(prefix: "PreciseHeadProof")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    for component in ["unchanged", "device", "inode", "mtime-seconds", "ctime-seconds", "mtime-fraction", "ctime-fraction"] {
      let counter = HeadSampleCounter()
      var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
      discovery.headInformation = { administration in
        guard var information = try administration.information(named: "HEAD") else { return nil }
        information.st_mtimespec.tv_sec = 1_700_000_000
        information.st_ctimespec.tv_sec = 1_700_000_000
        information.st_mtimespec.tv_nsec = 500_000_000
        information.st_ctimespec.tv_nsec = 500_000_000
        if counter.next() == 2 {
          switch component {
          case "device": information.st_dev += 1
          case "inode": information.st_ino += 1
          case "mtime-seconds": information.st_mtimespec.tv_sec += 1
          case "ctime-seconds": information.st_ctimespec.tv_sec += 1
          case "mtime-fraction": information.st_mtimespec.tv_nsec += 1
          case "ctime-fraction": information.st_ctimespec.tv_nsec += 1
          default: break
          }
        }
        return information
      }
      let result = try discovery.activityCheckout(
        at: repository.path, inside: directory.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      XCTAssertEqual(result != nil, component == "unchanged", component)
      XCTAssertEqual(counter.count, 2, component)
    }
  }
}

// The lock owns the injected monotonic instant and the observed shutdown waits.
private final class VirtualCaptureClock: @unchecked Sendable {
  private let lock = NSLock()
  private var reads = 0
  var readCount: Int { lock.withLock { reads } }
  private var instant = ContinuousClock().now
  private var recordedWaits: [TimeInterval] = []
  private var readsBeforeExpiry: Int?
  private var scheduledAdvance: Duration = .seconds(2)
  func now() -> ContinuousClock.Instant {
    lock.withLock {
      reads += 1
      if let readsBeforeExpiry {
        if readsBeforeExpiry == 0 {
          instant = instant.advanced(by: scheduledAdvance)
          self.readsBeforeExpiry = nil
        } else {
          self.readsBeforeExpiry = readsBeforeExpiry - 1
        }
      }
      return instant
    }
  }
  func expireAfterNextRead() { lock.withLock { readsBeforeExpiry = 1 } }
  func advanceAfterNextRead(by duration: Duration) {
    lock.withLock {
      scheduledAdvance = duration
      readsBeforeExpiry = 1
    }
  }
  func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
  func record(wait: TimeInterval) { lock.withLock { recordedWaits.append(wait) } }
  var waits: [TimeInterval] { lock.withLock { recordedWaits } }
}

// The lock owns the native shared-cache reader and observations made by SQLite callbacks.
private final class SharedCacheRetryProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var reader: OpaquePointer?
  private var statement: OpaquePointer?
  private var attempts = 0
  private var retries: [(Int32, Int32)] = []
  private var readerResult: Int32?
  private var transactionStarted = false
  private var closeTraceInstalled = false
  private let nativeCloses = HeadSampleCounter()
  private var nativeCloseResults: [Int32] = []
  private let observeCloseTrace: Bool
  private let closeNative: (_ handle: OpaquePointer) -> Int32
  private let handleCreated: ((_ handle: OpaquePointer) -> Void)?

  init(
    observeCloseTrace: Bool = true, handleCreated: ((_ handle: OpaquePointer) -> Void)? = nil,
    closeNative: @escaping (_ handle: OpaquePointer) -> Int32 = { sqlite3_close($0) }
  ) {
    self.observeCloseTrace = observeCloseTrace
    self.closeNative = closeNative
    self.handleCreated = handleCreated
  }

  var closeResults: [Int32] { lock.withLock { nativeCloseResults } }

  var ownedHandleCount: Int { lock.withLock { reader == nil ? 0 : 1 } }
  var closeCount: Int { nativeCloses.count }

  func beforeRawExecution(_ sql: String, databaseURL: URL, clock: VirtualCaptureClock) {
    guard sql == "CREATE INDEX IF NOT EXISTS idx_work_status_updated ON work_items(status, updated_at DESC)" else { return }
    lock.withLock {
      attempts += 1
      guard attempts == 1 else { return }
      var handle: OpaquePointer?
      readerResult = sqlite3_open_v2(
        databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_SHAREDCACHE, nil)
      reader = handle
      if let handle { handleCreated?(handle) }
      guard readerResult == SQLITE_OK, let handle else { return }
      let traceResult = sqlite3_trace_v2(
        handle, UInt32(SQLITE_TRACE_CLOSE),
        { _, context, _, _ in
          guard let context else { return 0 }
          _ = Unmanaged<HeadSampleCounter>.fromOpaque(context).takeUnretainedValue().next()
          return 0
        }, observeCloseTrace ? Unmanaged.passUnretained(nativeCloses).toOpaque() : nil)
      XCTAssertEqual(traceResult, SQLITE_OK)
      guard traceResult == SQLITE_OK else { return }
      closeTraceInstalled = true
      readerResult = sqlite3_exec(handle, "BEGIN", nil, nil, nil)
      guard readerResult == SQLITE_OK else { return }
      transactionStarted = true
      var cursor: OpaquePointer?
      readerResult = sqlite3_prepare_v2(handle, "SELECT count(*) FROM work_items", -1, &cursor, nil)
      statement = cursor
      guard readerResult == SQLITE_OK, let cursor else { return }
      readerResult = sqlite3_step(cursor)
      clock.advance(by: .milliseconds(2_995))
    }
  }

  func recordRetry(result: Int32, milliseconds: Int32) { lock.withLock { retries.append((result, milliseconds)) } }
  var observation: (Int32?, Int, [(Int32, Int32)]) { lock.withLock { (readerResult, attempts, retries) } }
  @discardableResult func close() -> Bool {
    lock.withLock {
      if let statement {
        let result = sqlite3_finalize(statement)
        XCTAssertEqual(result, SQLITE_OK, "Native reader finalize must succeed")
        if let reader, sqlite3_next_stmt(reader, nil) == statement {
          XCTAssertFalse(sqlite3_next_stmt(reader, nil) == statement, "Native reader statement must be finalized")
          XCTAssertEqual(sqlite3_finalize(statement), SQLITE_OK)
        }
        self.statement = nil
      }
      if let reader {
        XCTAssertNil(sqlite3_next_stmt(reader, nil), "Native reader must own no remaining statements")
        if transactionStarted {
          let result = sqlite3_exec(reader, "ROLLBACK", nil, nil, nil)
          XCTAssertEqual(result, SQLITE_OK, "Native reader rollback must succeed")
          XCTAssertEqual(sqlite3_get_autocommit(reader), 1)
          transactionStarted = false
        }
        let expectedCloses = nativeCloses.count + (closeTraceInstalled ? 1 : 0)
        let result = closeNative(reader)
        nativeCloseResults.append(result)
        XCTAssertEqual(result, SQLITE_OK, "Native reader close must succeed")
        if result == SQLITE_OK {
          self.reader = nil
          return nativeCloses.count == expectedCloses
        }
      }
      return true
    }
  }
}

extension StorageAndCaptureSafetyTests {
  func testSharedCacheRetryProbeOwnsAndClosesActualFailedOpenHandle() throws {
    let fixture = try NativeOwnershipFixture(prefix: "FailedSQLiteOpen")
    defer { fixture.clean() }
    var retained: OpaquePointer?
    defer { if let retained { XCTAssertEqual(sqlite3_close(retained), SQLITE_OK) } }
    let probe = SharedCacheRetryProbe(
      handleCreated: { retained = $0 },
      closeNative: { handle in
        let result = sqlite3_close(handle)
        if result == SQLITE_OK { retained = nil }
        return result
      })
    defer { probe.close() }
    probe.beforeRawExecution(
      "CREATE INDEX IF NOT EXISTS idx_work_status_updated ON work_items(status, updated_at DESC)",
      databaseURL: fixture.directory.appendingPathComponent("missing/database.sqlite3"), clock: VirtualCaptureClock())
    XCTAssertEqual(probe.observation.0, SQLITE_CANTOPEN)
    XCTAssertEqual(probe.ownedHandleCount, 1, "Failed native open must retain its nonnil handle")
    probe.close()
    XCTAssertEqual(probe.ownedHandleCount, 0)
    probe.close()
    XCTAssertEqual(probe.closeResults, [SQLITE_OK], "Failed-open native handle must be closed exactly once")
  }

  func testBusyHandlerCapsActualWaitToPositiveRemainingBudget() throws {
    let clock = VirtualCaptureClock()
    let waits = QueryTimeouts()
    let budget = ObservationBudget(timeSource: clock.now, busyWait: { waits.append(Double($0)) })
    clock.advance(by: .milliseconds(2_995))
    XCTAssertEqual(sqliteObservationBusyHandler(Unmanaged.passUnretained(budget).toOpaque(), 0), 1)
    XCTAssertEqual(waits.values, [5], "Positive remaining busy budget must cap the actual callback wait")
  }

  func testSharedCacheLockedRawRetryCapsWaitAndChecksBudgetBeforeReexecution() throws {
    let fixture = try NativeOwnershipFixture(prefix: "SharedCacheRetry")
    defer { fixture.clean() }
    let directory = fixture.directory
    let setup = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    try setup.prepare()
    var schema: OpaquePointer?
    defer { if let schema { XCTAssertEqual(sqlite3_close(schema), SQLITE_OK) } }
    let openResult = sqlite3_open_v2(setup.databaseURL.path, &schema, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    XCTAssertEqual(openResult, SQLITE_OK)
    guard openResult == SQLITE_OK, let handle = schema else { return }
    XCTAssertEqual(sqlite3_exec(handle, "DROP INDEX idx_work_status_updated", nil, nil, nil), SQLITE_OK)
    let closeResult = sqlite3_close(handle)
    XCTAssertEqual(closeResult, SQLITE_OK)
    if closeResult == SQLITE_OK { schema = nil }
    let clock = VirtualCaptureClock()
    let actualWaits = QueryTimeouts()
    let probe = SharedCacheRetryProbe()
    defer { probe.close() }
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: setup.databaseURL,
      observationOptions: ActivityObservationOptions(
        runtime: fixtureRuntime, timeSource: clock.now,
        busyWait: {
          actualWaits.append(Double($0));
          clock.advance(by: .milliseconds(10))
        }),
      testHooks: LogbookStoreTestHooks(
        sharedCache: true, beforeRawExecution: { _, sql in probe.beforeRawExecution(sql, databaseURL: setup.databaseURL, clock: clock) },
        rawRetry: { result, milliseconds in probe.recordRetry(result: result, milliseconds: milliseconds) }))
    XCTAssertThrowsError(try store.observeActivity(sessionID: "owner", harness: "codex", workingDirectory: directory.path)) { error in
      guard case LogbookError.database(let message) = error else { return XCTFail("Expected database timeout, got \(error)") }
      XCTAssertEqual(message, "Harness activity observation timed out")
    }
    let (readerResult, attempts, retries) = probe.observation
    XCTAssertEqual(readerResult, SQLITE_ROW)
    XCTAssertEqual(attempts, 1)
    XCTAssertEqual(retries.count, 1)
    XCTAssertEqual(retries.first?.0, SQLITE_LOCKED)
    XCTAssertTrue(
      (retries.first?.1 ?? 10) >= 0 && (retries.first?.1 ?? 10) <= 5, "Raw retry must cap its wait to the remaining budget: \(retries)")
    XCTAssertEqual(actualWaits.values, [5], "Actual wait must receive the remaining budget cap independently of retry reporting")
    XCTAssertTrue(probe.close(), "Native reader close trace must confirm closure")
    XCTAssertEqual(probe.ownedHandleCount, 0)
    XCTAssertEqual(probe.closeCount, 1, "Native reader must emit exactly one close trace")
  }

  func testCheckoutQueriesReserveReaderCleanupFromSharedBudget() throws {
    let directory = try makeTemporaryDirectory(prefix: "CheckoutCleanupReserve")
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let clock = VirtualCaptureClock()
    let budget = ObservationBudget(timeSource: clock.now, busyWait: fixtureRuntime.wait)
    clock.advance(by: .milliseconds(2_840))
    let timeouts = QueryTimeouts()
    let discovery = GitCheckoutDiscovery(
      runtime: fixtureRuntime,
      capture: { query in
        timeouts.append(query.timeout)
        let value = query.arguments.first == "rev-parse" ? repository.path : "refs/heads/main"
        return SubprocessOutput(status: 0, standardOutput: Data("\(value)\n".utf8), standardError: Data())
      })
    XCTAssertEqual(try discovery.checkout(at: repository.path, inside: directory.path, budget: budget)?.branch, "main")
    XCTAssertEqual(timeouts.values.count, 2)
    XCTAssertTrue(timeouts.values.allSatisfy { $0 > 0 && $0 <= 0.011 }, "\(timeouts.values)")
  }

  func testExpiredCaptureDeadlineSkipsTermGraceAndReapsOwnedChild() throws {
    let directory = try makeTemporaryDirectory(prefix: "ExpiredCaptureGrace")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("ignore-term.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let clock = VirtualCaptureClock()
    let exits = PipeReaderExits()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.timeSource = clock.now
    capture.shutdownWait = { clock.record(wait: $0) }
    XCTAssertThrowsError(
      try capture.run(
        executable: executable, arguments: [ready.path], timeout: 1,
        afterLaunch: {
          // The shell creates the file before it writes the PID, so the wait is for the line, not for the file.
          func written() -> Bool { (try? String(contentsOf: ready, encoding: .utf8))?.hasSuffix("\n") ?? false }
          let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(3))
          while !written() && fixtureRuntime.monotonicNow() < deadline { Thread.sleep(forTimeInterval: 0.01) }
          XCTAssertTrue(written())
          clock.expireAfterNextRead()
        }, onReaderExit: exits.record)
    ) { error in guard case SubprocessError.timedOut = error else { return XCTFail("Expected timedOut, got \(error)") } }
    XCTAssertEqual(clock.waits, [0])
    let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
    XCTAssertEqual(exits.count, 2)
  }

  func testShortShutdownGraceIssuesNativeKillAtItsExpiry() throws {
    let fixture = try NativeOwnershipFixture(prefix: "ShortShutdownGrace")
    defer { fixture.clean() }
    let ready = fixture.directory.appendingPathComponent("ready")
    let clock = VirtualCaptureClock()
    let shutdownStarted = TestInstantProvider(ContinuousClock().now)
    let child = FatalPipeFailureProbe(stream: "stdout", operation: "none")
    let exits = PipeReaderExits()
    let expected = NSError(domain: "ShortShutdownGrace", code: 42)
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.timeSource = clock.now
    capture.processOptions.waitForChild = child.wait
    capture.shutdownWait = { seconds in
      XCTAssertEqual(seconds, 0.1, accuracy: 0.000_001)
      shutdownStarted.set(ContinuousClock().now)
    }
    capture.processOptions.sendSignal = { pid, signal in
      if signal == SIGKILL {
        let elapsed = shutdownStarted().duration(to: ContinuousClock().now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(70), "Native kill must wait for the short shutdown expiry")
        XCTAssertLessThan(elapsed, .milliseconds(500), "Native kill must consume the short shutdown expiry")
      }
      return Darwin.kill(pid, signal) == 0 ? 0 : errno
    }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' TERM; echo $$ > \"$1\"; while :; do :; done", "fixture", ready.path], timeout: 1, environment: [:],
        afterLaunch: {
          let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(3))
          while !FileManager.default.fileExists(atPath: ready.path) && fixtureRuntime.monotonicNow() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
          }
          XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
          clock.advance(by: .milliseconds(900))
          throw expected
        }, onReaderExit: exits.record)
    ) { error in
      XCTAssertEqual((error as NSError).domain, expected.domain)
      XCTAssertEqual((error as NSError).code, expected.code)
    }
    XCTAssertEqual(exits.count, 2)
    let pid = try XCTUnwrap(child.pid)
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD)
    print("NATIVE_CHILD short-shutdown joined pid=\(pid) readers=\(exits.count)")
  }

  func testReaderWaitUsesRemainingDeadlineAndJoinsReaders() throws {
    let fixture = try NativeOwnershipFixture(prefix: "ExactReaderGrace")
    defer { fixture.clean() }
    for descriptor in [nil, fixture.owned.descriptor] as [Int32?] {
      for shortDeadline in [false, true] {
        let clock = VirtualCaptureClock()
        let exits = PipeReaderExits()
        let child = FatalPipeFailureProbe(stream: "stdout", operation: "none")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let disarm = DispatchSemaphore(value: 0)
        let emergency = DispatchGroup()
        let observation = DispatchGroup()
        let expired = DispatchSemaphore(value: 0)
        let readerStarted = TestInstantProvider(ContinuousClock().now)
        emergency.enter()
        DispatchQueue.global().async {
          defer { emergency.leave() }
          if disarm.wait(timeout: .now() + 4) == .timedOut {
            XCTFail("Emergency reader-deadline release must not be needed")
            release.signal()
            release.signal()
          }
        }
        defer {
          release.signal()
          release.signal()
          disarm.signal()
          emergency.wait()
          observation.wait()
        }
        var capture = SubprocessCapture(runtime: fixtureRuntime)
        capture.timeSource = clock.now
        capture.processOptions.waitForChild = child.wait
        capture.afterChildJoin = { if shortDeadline { clock.advance(by: .milliseconds(900)) } }
        capture.readerWait = { seconds in
          clock.record(wait: seconds)
          XCTAssertEqual(seconds, shortDeadline ? 0.1 : 2, accuracy: 0.000_001, "Actual readerWait must receive the exact capped grace")
          XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
          XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
          XCTAssertEqual(exits.count, 0)
          readerStarted.set(ContinuousClock().now)
          if shortDeadline {
            let before = clock.now()
            let reads = clock.readCount
            observation.enter()
            DispatchQueue.global().async {
              defer { observation.leave() }
              let bound = ContinuousClock().now.advanced(by: .milliseconds(500))
              while clock.readCount < reads + 3 && ContinuousClock().now < bound { Thread.sleep(forTimeInterval: 0.002) }
              XCTAssertGreaterThanOrEqual(clock.readCount, reads + 3, "Held reader loop must progress before virtual expiry")
              XCTAssertEqual(expired.wait(timeout: .now()), .timedOut, "Reader grace must not expire while injected time is held")
              XCTAssertEqual(exits.count, 0, "Both readers must remain held before virtual expiry")
              clock.advance(by: .milliseconds(100))
              XCTAssertEqual(before.duration(to: clock.now()), .milliseconds(100))
            }
            return
          }
          release.signal()
          release.signal()
        }
        capture.beforeExpiredReaderJoin = {
          expired.signal()
          XCTAssertTrue(shortDeadline)
          let elapsed = readerStarted().duration(to: ContinuousClock().now)
          XCTAssertLessThan(elapsed, .milliseconds(700), "Held readers must expire before the two-second fallback")
          XCTAssertEqual(exits.count, 0)
          release.signal()
          release.signal()
        }
        do {
          let output = try capture.run(
            executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["ready"], timeout: shortDeadline ? 1 : 10,
            workingDirectoryDescriptor: descriptor, environment: [:], afterLaunch: nil,
            onReaderExit: {
              entered.signal()
              XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
              exits.record()
            })
          XCTAssertFalse(shortDeadline, "Held readers must consume their deadline before returning")
          XCTAssertEqual(output.status, 0)
          XCTAssertEqual(String(data: output.standardOutput, encoding: .utf8), "ready\n")
        } catch {
          XCTAssertTrue(shortDeadline)
          guard case SubprocessError.pipeRead = error else { return XCTFail("Expected pipeRead, got \(error)") }
        }
        XCTAssertEqual(exits.count, 2)
        XCTAssertEqual(clock.waits.count, 1)
        let pid = try XCTUnwrap(child.pid)
        var status: Int32 = 0
        XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
        XCTAssertEqual(Darwin.kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        print("NATIVE_CHILD reader-deadline joined pid=\(pid) readers=\(exits.count)")
      }
    }
  }

}

// The lock protects timeout observations written by Git capture callbacks and read by the test.
private final class QueryTimeouts: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [TimeInterval] = []
  func append(_ value: TimeInterval) { lock.withLock { stored.append(value) } }
  var values: [TimeInterval] { lock.withLock { stored } }
}

extension StorageAndCaptureSafetyTests {
  func testSuccessfulCloseRetiresNativeReaderWithoutTraceObservation() throws {
    let fixture = try NativeOwnershipFixture(prefix: "MissingSQLiteCloseTrace")
    defer { fixture.clean() }
    let setup = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    try setup.prepare()
    var closeCalls = 0
    let probe = SharedCacheRetryProbe(
      observeCloseTrace: false,
      closeNative: { handle in
        closeCalls += 1
        guard closeCalls == 1 else { return SQLITE_MISUSE }
        return sqlite3_close(handle)
      })
    defer { probe.close() }
    probe.beforeRawExecution(
      "CREATE INDEX IF NOT EXISTS idx_work_status_updated ON work_items(status, updated_at DESC)", databaseURL: setup.databaseURL,
      clock: VirtualCaptureClock())
    XCTAssertEqual(probe.observation.0, SQLITE_ROW)
    XCTAssertFalse(probe.close(), "Missing close trace must be reported independently of successful native close")
    XCTAssertEqual(probe.ownedHandleCount, 0)
    XCTAssertTrue(probe.close())
    XCTAssertEqual(probe.closeResults, [SQLITE_OK], "Successful native close must retire ownership exactly once")
    XCTAssertEqual(closeCalls, 1, "A released native pointer must never reach close again")
  }
}
