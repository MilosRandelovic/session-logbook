import CSQLite
import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

private struct ArchiveDiscovery: WorkDiscovering {
  let discovery: DiscoveredWork
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: [discovery]) }
}

final class ThemeArchiveTests: XCTestCase {
  func testCancellationAfterArchiveInsertAndRestoreDeleteRollsBackInFreshConnection() async throws {
    for archived in [true, false] {
      let (seed, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
      defer { try? FileManager.default.removeItem(at: directory) }
      try seed.setThemeArchived("Control", archived: true)
      if !archived { try seed.setThemeArchived("Shared", archived: true) }
      let before = try seed.snapshot().archivedThemes
      let writes = DispatchSemaphore(value: 0)
      let store = LogbookStore(
        runtime: fixtureRuntime, databaseURL: seed.databaseURL,
        testHooks: LogbookStoreTestHooks(connectionPrepared: { database in
          sqlite3_update_hook(
            database,
            { context, operation, _, table, _ in
              if [SQLITE_INSERT, SQLITE_DELETE].contains(operation), let table, String(cString: table) == "archived_themes", let context {
                Unmanaged<DispatchSemaphore>.fromOpaque(context).takeUnretainedValue().signal()
                withUnsafeCurrentTask { $0?.cancel() }
              }
            }, Unmanaged.passUnretained(writes).toOpaque())
        }))
      try await Task.detached {
        XCTAssertThrowsError(try store.setThemeArchived("Shared", archived: archived)) { XCTAssertTrue($0 is CancellationError) }
      }.value
      XCTAssertEqual(writes.wait(timeout: .now()), .success)
      XCTAssertEqual(writes.wait(timeout: .now()), .timedOut)
      XCTAssertEqual(try LogbookStore(runtime: fixtureRuntime, databaseURL: seed.databaseURL).snapshot().archivedThemes, before)
    }
  }

  func testArchiveWriteDuringRootsReadRemainsOutsideStartedSnapshot() throws {
    let (seed, directory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 2_000_000_000) })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = try seed.addWorkspace(path: directory.path)
    let item = try registerWork(in: seed, theme: "Shared", repositoryPath: directory.path)
    let reader = LogbookStore(
      runtime: fixtureRuntime, databaseURL: seed.databaseURL,
      testHooks: LogbookStoreTestHooks(snapshotRootsRead: { try seed.setThemeArchived("Shared", archived: true) }))
    let snapshot = try reader.snapshot()
    XCTAssertEqual(snapshot.workspaces, [root])
    XCTAssertEqual(snapshot.items, [item])
    XCTAssertTrue(snapshot.archivedThemes.isEmpty)
    XCTAssertEqual(try seed.snapshot().archivedThemes, ["Shared"])
  }

  @MainActor func testArchiveWorkspaceLensesCountsAndClosedHistory() async throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let (store, directory) = try makeTemporaryStore(now: { now })
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("one")
    let second = directory.appendingPathComponent("two")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    let roots = [try store.addWorkspace(path: first.path), try store.addWorkspace(path: second.path)]
    var shared: [WorkItem] = []
    var other: [WorkItem] = []
    var history: [WorkItem] = []
    for (index, path) in [first, second].enumerated() {
      shared.append(try registerWork(in: store, sessionID: "shared-\(index)", theme: "Shared", repositoryPath: path.path))
      other.append(try registerWork(in: store, sessionID: "other-\(index)", theme: "Other", repositoryPath: path.path, branch: "other"))
      let closed = try registerWork(in: store, sessionID: "closed-\(index)", theme: "History", repositoryPath: path.path, branch: "closed")
      history.append(try store.update(id: closed.id, status: .completed))
    }
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ now }), store: store, discovery: FolderDiscovery(GitDiscovery(runtime: fixtureRuntime)),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("no-codex"),
        claudeProjectsURL: directory.appendingPathComponent("no-claude")))
    await model.refresh()
    for archive in [false, true, false] {
      if model.archivedThemes.contains("Shared") != archive {
        model.setThemeArchived("Shared", archived: archive)
        try await waitUntil { model.archivedThemes.contains("Shared") == archive }
        await model.cancelActions()
      }
      for (index, root) in roots.enumerated() {
        model.selectedWorkspaceID = root.id
        XCTAssertEqual(model.currentCount, archive ? 1 : 2)
        XCTAssertEqual(model.workCount(in: root), archive ? 1 : 2)
        XCTAssertEqual(model.allWorkspaceWorkCount, archive ? 2 : 4)
        for lens in WorkspaceLens.allCases {
          model.selectedLens = lens
          for scope in [EntryScope.current, .archived, .all] {
            model.selectedScope = scope
            let expected: Set<String>
            switch scope {
            case .current: expected = archive ? [other[index].id] : [shared[index].id, other[index].id]
            case .archived: expected = archive ? [shared[index].id, history[index].id] : [history[index].id]
            case .all: expected = [shared[index].id, other[index].id, history[index].id]
            }
            XCTAssertEqual(Set(model.visibleItems.map(\.id)), expected, "\(archive), \(root.name), \(lens), \(scope)")
            XCTAssertEqual(model.count(for: lens), lens == .repositories ? 1 : expected.count)
          }
        }
      }
    }
    XCTAssertEqual(Set(try store.list().map(\.id)), Set((shared + other + history).map(\.id)))
    await model.cancelActions()
  }

  @MainActor func testArchiveAttentionCountsAndRowsRestoreWithInjectedClock() async throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let clock = TestDateProvider(now.addingTimeInterval(-3 * 86_400))
    let (store, directory) = try makeTemporaryStore(now: { clock() })
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    var stale: [WorkItem] = []
    var drifted: [WorkItem] = []
    for theme in ["Shared", "Control"] {
      stale.append(try registerWork(in: store, sessionID: "stale-\(theme)", theme: theme, repositoryPath: directory.path, branch: "stale"))
    }
    clock.set(now.addingTimeInterval(-7_200))
    for theme in ["Shared", "Control"] {
      let item = try registerWork(in: store, sessionID: "drifted-\(theme)", theme: theme, repositoryPath: directory.path, branch: "drifted")
      drifted.append(item)
    }
    let root = try XCTUnwrap(try store.listWorkspaces().first)
    let discovery = DiscoveredWork(
      workspaceID: root.id, repositoryPath: directory.path, repositoryName: "repo", branch: "drifted", lastCommitSubject: "Activity",
      lastCommitAt: now.addingTimeInterval(-30))
    let model = LogbookModel(
      runtime: fixtureRuntime.replacingNow({ now }), store: store, discovery: ArchiveDiscovery(discovery: discovery),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("no-codex"),
        claudeProjectsURL: directory.appendingPathComponent("no-claude")))
    await model.refresh()
    for archive in [false, true, false] {
      if model.archivedThemes.contains("Shared") != archive {
        model.setThemeArchived("Shared", archived: archive)
        try await waitUntil { model.archivedThemes.contains("Shared") == archive }
        await model.cancelActions()
      }
      XCTAssertEqual(model.staleCount, archive ? 1 : 2)
      XCTAssertEqual(model.driftedCount, archive ? 1 : 2)
      for lens in WorkspaceLens.allCases {
        model.selectedLens = lens
        for (attention, claims) in [(AttentionFilter.stale, stale), (.drifted, drifted)] {
          model.selectedScope = .current
          model.selectedAttention = attention
          XCTAssertEqual(Set(model.visibleItems.map(\.id)), Set((archive ? [claims[1]] : claims).map(\.id)))
          model.selectedScope = .archived
          XCTAssertEqual(model.visibleItems.map(\.id), archive ? [claims[0].id] : [])
        }
      }
    }
    await model.cancelActions()
  }

  func testThemeArchivePersistsAndRestoresWithoutMutatingClaimsOrClocks() throws {
    let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
    let runtime = fixtureRuntime.replacingNow(clock.callAsFunction)
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = LogbookStore(runtime: runtime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let item = try registerWork(in: store, theme: "Export")
    clock.set(Date(timeIntervalSince1970: 200))
    try store.setThemeArchived("Export", archived: true)
    try store.setThemeArchived("Export", archived: true)
    let reopened = LogbookStore(runtime: runtime, databaseURL: store.databaseURL)
    XCTAssertEqual(try reopened.snapshot().archivedThemes, ["Export"])
    XCTAssertEqual(try reopened.list(), [item])
    clock.set(Date(timeIntervalSince1970: 300))
    try reopened.setThemeArchived("Export", archived: false)
    try reopened.setThemeArchived("Export", archived: false)
    XCTAssertTrue(try store.snapshot().archivedThemes.isEmpty)
    XCTAssertEqual(try LogbookStore(runtime: runtime, databaseURL: store.databaseURL).list(), [item])
    for invalid in ["", "invalid\0theme"] {
      XCTAssertThrowsError(try store.setThemeArchived(invalid, archived: true)) { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected input validation, received \(error)") }
        XCTAssertEqual(message, "Expected a theme name")
      }
      XCTAssertTrue(try store.snapshot().archivedThemes.isEmpty)
      XCTAssertEqual(try store.list(), [item])
    }
    XCTAssertTrue(try store.snapshot().archivedThemes.isEmpty)
  }

  func testCanonicallyEquivalentThemeNamesRestoreTheSameArchive() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.setThemeArchived("é", archived: true)
    try store.setThemeArchived("e\u{301}", archived: true)
    XCTAssertEqual(try store.snapshot().archivedThemes, ["é"])
    try store.setThemeArchived("e\u{301}", archived: false)
    XCTAssertTrue(try store.snapshot().archivedThemes.isEmpty)
  }

  @MainActor func testArchiveAppliesAcrossLensesAndKeepsDiscoveriesClaimed() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = try store.addWorkspace(path: directory.path)
    let repository = directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    let item = try registerWork(in: store, theme: "Export", repositoryPath: repository.path, branch: "feature/export")
    let discovery = DiscoveredWork(
      workspaceID: workspace.id, repositoryPath: canonicalPath(repository), repositoryName: "repo", branch: item.branch,
      lastCommitSubject: "Export")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: ArchiveDiscovery(discovery: discovery),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("no-codex"),
        claudeProjectsURL: directory.appendingPathComponent("no-claude")))
    await model.refresh()
    XCTAssertEqual(model.visibleItems.map(\.id), [item.id])
    XCTAssertEqual(model.currentCount, 1)
    XCTAssertTrue(model.unclaimedDiscoveries.isEmpty)
    model.setThemeArchived("Export", archived: true)
    try await waitUntil { model.archivedThemes.contains("Export") }
    for lens in WorkspaceLens.allCases {
      model.selectedLens = lens
      model.selectedScope = .current
      XCTAssertTrue(model.visibleItems.isEmpty)
      XCTAssertFalse(model.hasVisibleContent)
      model.selectedScope = .archived
      XCTAssertEqual(model.visibleItems.map(\.id), [item.id])
      XCTAssertTrue(model.hasVisibleContent)
      model.selectedScope = .all
      XCTAssertEqual(model.visibleItems.map(\.id), [item.id])
    }
    XCTAssertEqual(model.currentCount, 0)
    XCTAssertEqual(model.allWorkspaceWorkCount, 0)
    XCTAssertEqual(model.workCount(in: workspace), 0)
    XCTAssertTrue(model.unclaimedDiscoveries.isEmpty)
    XCTAssertEqual(try store.list(), [item])
    model.setThemeArchived("Export", archived: false)
    try await waitUntil { model.archivedThemes.isEmpty }
    model.selectedScope = .current
    XCTAssertEqual(model.visibleItems.map(\.id), [item.id])
    XCTAssertEqual(model.currentCount, 1)
    await model.cancelActions()
  }
}
