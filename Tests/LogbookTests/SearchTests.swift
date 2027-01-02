import AppKit
import XCTest

@testable import Logbook
@testable import LogbookCore

private let now = Date(timeIntervalSince1970: 2_000_000_000)
private let personal = WorkspaceRoot(id: "personal", path: "/work", name: "personal", addedAt: now, repositories: [])

private func claim(_ session: String, title: String, updated age: TimeInterval) -> WorkItem {
  let date = now.addingTimeInterval(-age)
  return WorkItem(
    id: session, sessionID: session, sessionTitle: title, harness: "codex", theme: "Theme", repositoryPath: "/work/app",
    repositoryName: "app", branch: "main", summary: "Work", worktreePath: nil, pullRequestURL: nil, pullRequestState: nil,
    checkStatus: .unknown, status: .active, createdAt: date, updatedAt: date, heartbeatAt: date, closedAt: nil)
}

private func session(_ id: String, title: String, updated age: TimeInterval = 60) throws -> RepositorySession {
  try XCTUnwrap(RepositorySession([.init(item: claim(id, title: title, updated: age), checkout: nil)]))
}

/// The main checkout is on `main`, and each worktree is named after its branch.
private func repository(
  _ name: String, main: String = "main", worktrees: [(branch: String, age: TimeInterval)] = [], unfinished: [String] = [],
  sessions: [RepositorySession] = []
) -> RepositoryEntry {
  let path = "/work/" + name
  let checkouts =
    [CheckoutStatus(path: path, branch: main, head: "h")]
    + worktrees.map {
      CheckoutStatus(path: path + "-" + $0.branch, branch: $0.branch, head: "h", lastCommitAt: now.addingTimeInterval(-$0.age))
    }
  return RepositoryEntry(
    workspaceID: "personal", path: path,
    status: RepositoryStatus(workspaceID: "personal", path: path, defaultBranch: "main", checkouts: checkouts),
    checkouts: checkouts.map { CheckoutEntry(status: $0) }, sessions: sessions,
    unfinishedBranches: unfinished.map {
      DiscoveredWork(
        workspaceID: "personal", repositoryPath: path, repositoryName: name, branch: $0, lastCommitSubject: "",
        lastCommitAt: now.addingTimeInterval(-7_200))
    })
}

final class SearchResultsTests: XCTestCase {
  private func find(_ search: String, in repositories: [RepositoryEntry]) -> SearchResults {
    SearchResults(search, repositories: repositories, workspaces: [personal], at: now)
  }

  private func rows(_ results: SearchResults) -> [String] {
    results.sections.map { "\($0.title): " + $0.items.map(\.title).joined(separator: " | ") }
  }

  func testFindsEverythingThatCanBeOpened() throws {
    let app = repository(
      "app", worktrees: [("fix/scan-timeout", 60)], unfinished: ["fix/scan-retry"],
      sessions: [try session("one", title: "Slow scans block the list", updated: 660)])
    let scanner = repository("lan-scanner")
    let found = find("scan", in: [app, scanner])
    XCTAssertEqual(
      rows(found),
      [
        "Worktrees and branches: fix/scan-timeout | fix/scan-retry", "Repositories: lan-scanner", "Sessions: Slow scans block the list",
        "Commands: Rescan Workspaces",
      ])
    XCTAssertEqual(
      found.items.map(\.detail),
      ["app, No session, 1 min ago", "app, last commit 2 h ago", "personal, main", "Codex, updated 11 min ago", ""])
    XCTAssertEqual(
      found.items.map(\.target),
      [
        .repository(app, .checkout("/work/app-fix/scan-timeout")), .repository(app, .branch("local:fix/scan-retry")),
        .repository(scanner, nil), .repository(app, .session(app.sessions[0].id)), .command(.rescan),
      ])
    XCTAssertEqual(rows(find("nowhere", in: [app, scanner])), [])
  }

  func testTheMainCheckoutIsFoundByItsBranchOnlyWhenThatIsUnusual() {
    let found = find("", in: [repository("app"), repository("site", main: "feature/home")])
    XCTAssertEqual(rows(found).first, "Worktrees and branches: feature/home")
  }

  func testTheBestMatchesComeFirstAndThenTheLatestWork() {
    let app = repository("app", worktrees: [("old/fix", 300), ("fix/a", 200), ("new/fix", 100), ("else", 1)])
    XCTAssertEqual(rows(find("FIX", in: [app])), ["Worktrees and branches: fix/a | new/fix | old/fix"])
    XCTAssertEqual(rows(find(" app fix ", in: [app])), ["Worktrees and branches: new/fix | fix/a | old/fix"], "In any order, in all names")
    XCTAssertEqual(rows(find("app", in: [app])).first, "Worktrees and branches: else | new/fix | fix/a | old/fix")
    let latest = repository("fixtures", worktrees: [("latest", 0)])
    XCTAssertEqual(rows(find("fix", in: [app, latest])).first, "Worktrees and branches: fix/a | new/fix | old/fix | latest")
    XCTAssertEqual(rows(find("personal", in: [app])), ["Repositories: app"])
    XCTAssertEqual(rows(find("café", in: [repository("cafe")])), ["Repositories: cafe"])
  }

  func testAShortSearchShowsTheFirstFewOfEach() {
    let worktrees = (1...9).map { (branch: "fix/\($0)", age: TimeInterval($0)) }
    let found = find("", in: [repository("app", worktrees: worktrees)])
    XCTAssertEqual(found.sections.first?.items.map(\.title), ["fix/1", "fix/2", "fix/3", "fix/4", "fix/5"])
    XCTAssertEqual(found.sections.last?.items.count, SearchResults.Command.allCases.count)
  }

  func testASessionInSeveralRepositoriesSaysWhichIsWhich() throws {
    let both = try session("both", title: "Rename it")
    let found = find("rename", in: [repository("app", sessions: [both]), repository("site", sessions: [both])])
    XCTAssertEqual(found.items.map(\.detail), ["app, Codex, updated 1 min ago", "site, Codex, updated 1 min ago"])
    XCTAssertEqual(Set(found.items.map(\.id)).count, 2)
  }
}

@MainActor final class SearchPanelTests: RepositoryWindowTestCase {
  /// A window takes the shortcut a moment after it opened, and the field the keys a moment after it appeared.
  private func search(_ text: String, until name: String) async throws {
    try await waitUntil { self.window.pressCommand("k") }
    try await type(text, until: name)
  }

  private func type(_ text: String, until name: String) async throws {
    try await window.waitFor("window-search")
    try await waitUntil { self.window.panel.firstResponder is NSTextView }
    window.type(text)
    try await window.waitFor(name)
  }

  func testOpensWhatIsPickedWithTheKeyboard() async throws {
    open()
    try await window.waitFor(row("app"))
    try await search("work", until: "found-checkout-\(entry("app").id)-\(work)")
    window.press(.returnKey)
    try await waitUntil { self.window.isSelected("tab-\(self.entry("app").id)") && self.window.isSelected("worktree-\(self.work)") }
    XCTAssertNil(window.element("window-search"))
  }

  func testTheArrowKeysMoveThroughAllSections() async throws {
    open()
    try await window.waitFor(row("app"))
    try await search("a", until: "found-repository-\(entry("app").id)")
    let found = SearchResults("a", repositories: model.repositories, workspaces: model.workspaces, at: model.activityEvaluationDate).items
    XCTAssertGreaterThan(found.count, 3)
    window.press(.upArrow)
    for (index, item) in found.enumerated() {
      try await waitUntil { self.window.isSelected("found-\(item.id)") }
      XCTAssertEqual(found.count { self.window.isSelected("found-\($0.id)") }, 1, "\(index)")
      window.press(.downArrow)
    }
    try await waitUntil { self.window.isSelected("found-\(found[found.count - 1].id)") }
    for _ in 2..<found.count { window.press(.upArrow) }
    try await waitUntil { self.window.isSelected("found-repository-\(self.entry("app").id)") }
    window.type("pp")
    try await waitUntil { self.window.isSelected("found-checkout-\(self.entry("app").id)-\(self.work)") }
  }

  func testAnArrowKeyMovesInWhatTheTextFindsByThen() async throws {
    open()
    try await window.waitFor(row("app"))
    try await search("a", until: "found-repository-\(entry("app").id)")
    // The text before has another second result.
    let found = SearchResults("a work", repositories: model.repositories, workspaces: model.workspaces, at: model.activityEvaluationDate)
      .items
    window.type(" work")
    window.press(.downArrow)
    try await waitUntil { self.window.isSelected("found-\(found[1].id)") }
  }

  func testReturnOpensWhatTheTextFindsByThen() async throws {
    open()
    try await window.waitFor(row("app"))
    try await search("a", until: "found-repository-\(entry("app").id)")
    window.type(" library")
    window.press(.returnKey)
    try await waitUntil { self.window.isSelected("tab-\(self.entry("library").id)") }
    XCTAssertNil(window.element("tab-\(entry("app").id)"), "The first result of the text before")
  }

  func testClosesWithoutOpeningAnything() async throws {
    open()
    try await window.waitFor(row("app"))
    try await search("nowhere", until: "Nothing Found")
    window.press(.returnKey)
    await window.settle()
    XCTAssertNotNil(window.element("window-search"))
    window.press(.escape)
    try await waitUntil { self.window.element("window-search") == nil }
    XCTAssertEqual(tabs.repositories.map(\.id), [])
    XCTAssertTrue(window.pressCommand("k"))
    try await window.waitFor("window-search")
    XCTAssertTrue(window.pressCommand("k"), "The shortcut closes it as well")
    try await waitUntil { self.window.element("window-search") == nil }
  }

  func testShowsABranchThatIsNotCheckedOutAndRunsCommands() async throws {
    let repository = root.appendingPathComponent("library")
    try runGit(["checkout", "-q", "-b", "idle"], at: repository)
    try Data("idle\n".utf8).write(to: repository.appendingPathComponent("idle.txt"))
    try runGit(["add", "idle.txt"], at: repository)
    try runGit(["commit", "-q", "-m", "Idle work"], at: repository)
    try runGit(["checkout", "-q", "main"], at: repository)
    await model.rescan()
    open()
    try await window.waitFor(row("app"))
    try await window.press("window-search-open")
    try await window.press("found-branch-\(entry("library").id)-idle")
    try await waitUntil { self.window.isSelected("branch-local:idle") && self.window.outline.contains("Not checked out") }
    XCTAssertEqual(tabs.repositories[0].browser.subject?.place, "local:idle")

    try await window.press("window-search-open")
    try await window.press("found-command-activity")
    try await window.waitFor("activity-search")
    let revision = model.scanRevision
    try await window.press("window-search-open")
    try await window.press("found-command-rescan")
    try await waitUntil { self.model.scanRevision > revision }
    try await window.press("window-search-open")
    try await window.press("found-command-repositories")
    try await window.waitFor("repository-search")
  }
}
