import Foundation
import LogbookCore
import XCTest

final class LogbookStoreTests: XCTestCase {
  func testRegistersAndGroupsWorkBySession() throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    _ = try store.register(
      WorkRegistration(
        sessionID: "codex-123", harness: "codex", repositoryPath: "/work/API", branch: "feat/export", summary: "Add invoice export"))
    _ = try store.register(
      WorkRegistration(
        sessionID: "codex-123", harness: "codex", repositoryPath: "/work/Web", branch: "feat/export-ui", summary: "Build the export form"))
    _ = try store.register(
      WorkRegistration(
        sessionID: "claude-456", harness: "claude-code", repositoryPath: "/work/Jobs", branch: "fix/retry", summary: "Repair retry handling"
      ))

    let items = try store.list()
    XCTAssertEqual(items.count, 3)
    XCTAssertEqual(items.groupedBySession().count, 2)
    XCTAssertEqual(items.groupedBySession().first { $0.sessionID == "codex-123" }?.items.count, 2)
  }

  func testRegisteringSameWorkRefreshesInsteadOfDuplicating() throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = try store.register(
      WorkRegistration(
        sessionID: "session-1", harness: "codex", repositoryPath: "/work/API", branch: "feat/export", summary: "First summary"))
    _ = try store.update(id: first.id, status: .waiting)
    let refreshed = try store.register(
      WorkRegistration(
        sessionID: "session-1", harness: "codex", repositoryPath: "/work/API", branch: "feat/export", summary: "Updated summary",
        pullRequestURL: "https://github.com/acme/api/pull/42"))

    XCTAssertEqual(try store.list().count, 1)
    XCTAssertEqual(refreshed.id, first.id)
    XCTAssertEqual(refreshed.status, .active)
    XCTAssertEqual(refreshed.summary, "Updated summary")
    XCTAssertEqual(refreshed.pullRequestURL, "https://github.com/acme/api/pull/42")
  }

  func testGroupsThemeAcrossRepositoriesAndSeparatesPullRequests() throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    _ = try store.register(
      WorkRegistration(
        sessionID: "codex-123", harness: "codex", theme: "xlsx export", repositoryPath: "/work/API", branch: "feat/xlsx-api",
        summary: "Add export endpoint", pullRequestURL: "https://github.com/acme/api/pull/42", pullRequestState: .open,
        checkStatus: .failing))
    _ = try store.register(
      WorkRegistration(
        sessionID: "claude-456", harness: "claude-code", theme: "xlsx export", repositoryPath: "/work/Web", branch: "feat/xlsx-ui",
        summary: "Build export UI"))

    let theme = try XCTUnwrap(try store.list().groupedByTheme().first)
    XCTAssertEqual(theme.name, "xlsx export")
    XCTAssertEqual(theme.repositories.count, 2)
    XCTAssertEqual(theme.pullRequests.count, 1)
    XCTAssertEqual(theme.localBranches.count, 1)
    XCTAssertEqual(theme.openPullRequestCount, 1)
    XCTAssertEqual(theme.failingCheckCount, 1)

    let api = try XCTUnwrap(theme.repositories.first { $0.name == "API" })
    XCTAssertEqual(api.pullRequests.count, 1)
    XCTAssertTrue(api.localBranches.isEmpty)
  }

  func testUpdateHandoffAndCompletionLifecycle() throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let original = try store.register(
      WorkRegistration(
        sessionID: "session-1", harness: "codex", repositoryPath: "/work/API", branch: "fix/auth", summary: "Fix authentication"))
    let blocked = try store.update(id: original.id, status: .blocked, summary: "Waiting on credentials")
    XCTAssertEqual(blocked.status, .blocked)

    let handedOff = try store.handoff(id: original.id, toSessionID: "session-2", harness: "claude-code")
    XCTAssertEqual(handedOff.sessionID, "session-2")
    XCTAssertEqual(handedOff.harness, "claude-code")
    XCTAssertEqual(handedOff.status, .active)

    let completed = try store.update(id: original.id, status: .completed, summary: "Authentication fixed")
    XCTAssertEqual(completed.status, .completed)
    XCTAssertNotNil(completed.closedAt)
    XCTAssertEqual(try store.list(statuses: Set(WorkStatus.allCases.filter(\.isOpen))).count, 0)
  }

  func testConcurrentWritersShareTheWALDatabase() async throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.prepare()

    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 0..<20 {
        group.addTask {
          _ = try store.register(
            WorkRegistration(
              sessionID: "session-\(index % 4)", harness: "codex", repositoryPath: "/work/Repo-\(index)", branch: "feat/task-\(index)",
              summary: "Task \(index)"))
        }
      }
      try await group.waitForAll()
    }

    XCTAssertEqual(try store.list().count, 20)
  }

  func testPersistsWorkspaceRootsWithoutDuplicates() throws {
    let (store, directory) = makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspaceURL = directory.appendingPathComponent("workspace", isDirectory: true)
    let secondWorkspaceURL = directory.appendingPathComponent("second-workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: secondWorkspaceURL, withIntermediateDirectories: true)

    let first = try store.addWorkspace(path: workspaceURL.path)
    let duplicate = try store.addWorkspace(path: workspaceURL.path + "/")
    let second = try store.addWorkspace(path: secondWorkspaceURL.path)

    XCTAssertEqual(first.id, duplicate.id)
    XCTAssertEqual(try store.listWorkspaces().map(\.id), [first.id, second.id])
    try store.reorderWorkspaces(ids: [second.id, first.id])
    XCTAssertEqual(try store.listWorkspaces().map(\.id), [second.id, first.id])
    try store.markWorkspaceScanned(id: first.id, at: Date(timeIntervalSince1970: 1234))
    XCTAssertEqual(try XCTUnwrap(store.listWorkspaces().first { $0.id == first.id }).lastScannedAt?.timeIntervalSince1970, 1234)
    try store.removeWorkspace(id: first.id)
    XCTAssertEqual(try store.listWorkspaces().map(\.id), [second.id])
  }

  func testDiscoversBranchesAndWorktreesInsideConfiguredWorkspace() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "SessionLogbookDiscoveryTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspaceURL = directory.appendingPathComponent("workspace", isDirectory: true)
    let repositoryURL = workspaceURL.appendingPathComponent("example-repo", isDirectory: true)
    let externalWorktreeURL = directory.appendingPathComponent("external-worktree", isDirectory: true)
    try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)

    try runGit(["init", "-b", "main"], at: repositoryURL)
    try runGit(["config", "user.name", "Session Logbook Tests"], at: repositoryURL)
    try runGit(["config", "user.email", "tests@session-logbook.local"], at: repositoryURL)
    try Data("initial\n".utf8).write(to: repositoryURL.appendingPathComponent("README.md"))
    try runGit(["add", "README.md"], at: repositoryURL)
    try runGit(["commit", "-m", "Initial commit"], at: repositoryURL)
    try runGit(["switch", "-c", "feature/export"], at: repositoryURL)
    try Data("feature\n".utf8).write(to: repositoryURL.appendingPathComponent("export.txt"))
    try runGit(["add", "export.txt"], at: repositoryURL)
    try runGit(["commit", "-m", "Build export flow"], at: repositoryURL)
    try Data("modified\n".utf8).write(to: repositoryURL.appendingPathComponent("export.txt"))
    try runGit(["branch", "feature/external", "main"], at: repositoryURL)
    try runGit(["worktree", "add", externalWorktreeURL.path, "feature/external"], at: repositoryURL)

    let workspace = WorkspaceRoot(id: "workspace-1", path: workspaceURL.path, name: "workspace", addedAt: fixtureRuntime.now())
    let items = GitDiscovery(runtime: fixtureRuntime, maximumDepth: 3).discover(in: [workspace])

    let export = try XCTUnwrap(items.first { $0.branch == "feature/export" })
    XCTAssertEqual(export.repositoryName, "example-repo")
    XCTAssertEqual(
      export.worktreePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, repositoryURL.resolvingSymlinksInPath().path)
    XCTAssertTrue(export.isDirty)
    XCTAssertFalse(export.isOutsideWorkspace)

    let external = try XCTUnwrap(items.first { $0.branch == "feature/external" })
    XCTAssertEqual(
      external.worktreePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
      externalWorktreeURL.resolvingSymlinksInPath().path)
    XCTAssertTrue(external.isOutsideWorkspace)
    XCTAssertFalse(items.contains { $0.branch == "main" })
  }

  private func makeStore() -> (LogbookStore, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "SessionLogbookTests-\(UUID().uuidString)", isDirectory: true)
    return (LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3")), directory)
  }

}
