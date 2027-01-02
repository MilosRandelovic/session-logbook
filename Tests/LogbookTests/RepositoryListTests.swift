import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

private let now = Date(timeIntervalSince1970: 2_000_000_000)
private let commitHash = String(repeating: "a", count: 40)

private func claim(
  _ id: String = "claim", harness: String = "codex", repository: String = "/work/app", branch: String = "main", worktree: String? = nil,
  session: String? = nil, status: WorkStatus = .active, updated: TimeInterval = 0
) -> WorkItem {
  let date = now.addingTimeInterval(updated)
  return WorkItem(
    id: id, sessionID: session ?? id, harness: harness, theme: "Theme", repositoryPath: repository,
    repositoryName: URL(fileURLWithPath: repository).lastPathComponent, branch: branch, summary: "Work", worktreePath: worktree,
    pullRequestURL: nil, pullRequestState: nil, checkStatus: .unknown, status: status, createdAt: date, updatedAt: date, heartbeatAt: date,
    closedAt: nil)
}

private func session(_ harness: String = "claude-code", at path: String = "/work/app", age: TimeInterval = 60) -> DetectedHarnessActivity {
  DetectedHarnessActivity(
    sessionID: "found", harness: harness, workingDirectory: path, activityAt: now.addingTimeInterval(-age),
    verifiedCheckout: GitCheckout(path: path, branch: "main"))
}

/// A repository at `/work/<name>` whose worktrees are at `/work/<name>-<branch>`.
private func repository(
  _ name: String = "app", workspace: String = "personal", main: CheckoutEntry? = nil, worktrees: [CheckoutEntry] = [],
  remotes: [String]? = ["origin"]
) -> RepositoryEntry {
  let path = "/work/" + name
  let main = main ?? checkout(path, upstream: .init(name: "origin/main"))
  return RepositoryEntry(
    workspaceID: workspace, path: path,
    status: RepositoryStatus(
      workspaceID: workspace, path: path, defaultBranch: "main", remotes: remotes, checkouts: ([main] + worktrees).map(\.status)),
    checkouts: [main] + worktrees)
}

private func checkout(
  _ path: String = "/work/app", branch: String? = "main", upstream: CheckoutStatus.Upstream? = nil, ahead: Int? = nil, merged: Bool = false,
  changes: CheckoutStatus.Changes? = .init(count: 0), committed: TimeInterval = 0, claims: [WorkItem] = [],
  detected: DetectedHarnessActivity? = nil
) -> CheckoutEntry {
  CheckoutEntry(
    status: CheckoutStatus(
      path: path, branch: branch, head: commitHash, upstream: upstream, aheadOfDefault: ahead, isMerged: merged, changes: changes,
      lastCommitAt: now.addingTimeInterval(committed)), claims: claims, detected: detected)
}

private let personal = WorkspaceRoot(id: "personal", path: "/work", name: "personal", addedAt: now)
private let other = WorkspaceRoot(id: "other", path: "/other", name: "other", addedAt: now)

private func names(_ list: RepositoryList) -> [String] {
  list.sections.flatMap(\.rows).flatMap { row in [row.repository.name] + row.worktrees.map { "  " + ($0.status.branch ?? "-") } }
}

private func list(
  _ repositories: [RepositoryEntry], filter: RepositoryStatusFilter = .all, options: RepositoryViewOptions = RepositoryViewOptions(),
  search: String = ""
) -> RepositoryList {
  RepositoryList(workspaces: [personal, other], repositories: repositories, filter: filter, options: options, search: search, at: now)
}

private func options(_ change: (_ options: inout RepositoryViewOptions) -> Void) -> RepositoryViewOptions {
  var options = RepositoryViewOptions()
  change(&options)
  return options
}

final class RepositoryListTests: XCTestCase {
  func testActiveMeansASessionSaysSoOrOneRanAShortWhileAgo() {
    let day: TimeInterval = 24 * 60 * 60
    let cases: [(name: String, checkout: CheckoutEntry, isActive: Bool)] = [
      ("nobody", checkout(), false), ("active", checkout(claims: [claim()]), true),
      ("waiting", checkout(claims: [claim(status: .waiting)]), false), ("blocked", checkout(claims: [claim(status: .blocked)]), false),
      ("quiet for days", checkout(claims: [claim(updated: -3 * day)]), false),
      ("one of two", checkout(claims: [claim(status: .waiting), claim("second")]), true),
      ("a minute ago", checkout(detected: session(age: 60)), true), ("an hour ago", checkout(detected: session(age: 60 * 60)), true),
      ("longer ago", checkout(detected: session(age: 60 * 60 + 1)), false), ("in the future", checkout(detected: session(age: -60)), false),
    ]
    for (name, checkout, isActive) in cases { XCTAssertEqual(checkout.isActive(at: now), isActive, name) }
  }

  func testNamesTheAgentThatWorksInACheckoutBeforeTheOnesThatDid() {
    let waiting = claim(harness: "codex", status: .waiting)
    let earlier = claim("earlier", harness: "claude-code", updated: -60)
    let cases: [(CheckoutEntry, String?)] = [
      (checkout(claims: [claim(harness: "codex")], detected: session("grok")), "codex"), (checkout(detected: session("grok")), "grok"),
      (checkout(claims: [waiting, earlier]), "claude-code"), (checkout(claims: [waiting], detected: session("grok")), "grok"),
      (checkout(claims: [waiting], detected: session("grok", age: 2 * 3_600)), "codex"),
      (checkout(detected: session("grok", age: 2 * 3_600)), "grok"), (checkout(), nil),
    ]
    for (entry, harness) in cases { XCTAssertEqual(entry.harness(at: now), harness) }
  }

  func testBadgesSayWhatACheckoutNeeds() {
    let badges: (_ main: CheckoutEntry, _ remotes: [String]?) -> [RepositoryBadge] = {
      RepositoryBadge.badges(for: $0, in: repository(main: $0, remotes: $1))
    }
    let origin = ["origin"]
    XCTAssertEqual(badges(checkout(upstream: .init(name: "origin/main")), origin), [])
    XCTAssertEqual(
      badges(checkout(upstream: .init(name: "origin/main", ahead: 2, behind: 3), changes: .init(count: 4, conflictCount: 1)), origin),
      [.conflicts(1), .changes(4), .ahead(2, of: "origin/main"), .behind(3, of: "origin/main")])
    XCTAssertEqual(badges(checkout(upstream: .init(name: "origin/x", isGone: true)), origin), [.upstreamGone("origin/x")])
    XCTAssertEqual(badges(checkout(branch: "feature", ahead: 5), origin), [.ahead(5, of: "main"), .unpublished])
    XCTAssertEqual(badges(checkout(), []), [.noRemote])
    XCTAssertEqual(badges(checkout(), nil), [], "Nothing is said about remotes that couldn’t be read")
    XCTAssertEqual(badges(checkout(branch: nil), origin), [], "Without a branch there is nothing to publish")
    XCTAssertEqual(badges(checkout(changes: nil), origin), [.unpublished], "Unknown changes are not shown as none or some")

    let merged = checkout(
      "/work/app-done", branch: "done", upstream: .init(name: "origin/done", behind: 1), merged: true, changes: .init(count: 1))
    let local = checkout("/work/app-local", branch: "local", ahead: 3)
    let fresh = checkout("/work/app-fresh", branch: "fresh", ahead: 0)
    let app = repository(worktrees: [merged, local, fresh])
    XCTAssertEqual(app.worktrees.map { RepositoryBadge.badges(for: $0, in: app) }, [[.changes(1), .merged], [.ahead(3, of: "main")], []])
    XCTAssertEqual(
      [RepositoryBadge.conflicts(1), .conflicts(2), .changes(1), .changes(2), .ahead(1, of: "origin/main"), .behind(2, of: "origin/main")]
        .map(\.explanation),
      [
        "1 file with conflicts", "2 files with conflicts", "1 uncommitted change", "2 uncommitted changes", "1 commit not on origin/main",
        "2 commits on origin/main not here yet",
      ])
  }

  func testAStatusFilterKeepsARepositoryForTheWorktreeThatMatches() {
    let behind = CheckoutStatus.Upstream(name: "origin/main", behind: 2)
    let repositories = [
      repository(
        "app",
        worktrees: [
          checkout("/work/app-one", branch: "one", changes: .init(count: 1)),
          checkout("/work/app-two", branch: "two", merged: true, claims: [claim(branch: "two")]),
        ]), repository("busy", main: checkout("/work/busy", upstream: behind, changes: .init(count: 1))), repository("quiet"),
      repository("unknown", main: checkout("/work/unknown", changes: nil)),
    ]
    XCTAssertEqual(names(list(repositories)), ["app", "  one", "  two", "busy", "quiet", "unknown"])
    XCTAssertEqual(names(list(repositories, filter: .active)), ["app", "  two"])
    XCTAssertEqual(names(list(repositories, filter: .changed)), ["app", "  one", "busy"])
    XCTAssertEqual(names(list(repositories, filter: .behind)), ["busy"])
    XCTAssertEqual(names(list(repositories, filter: .merged)), ["app", "  two"])
    let hidden = options { $0.showsWorktrees = false }
    XCTAssertEqual(names(list(repositories, filter: .merged, options: hidden)), ["app"], "Hidden worktrees still count")
    XCTAssertEqual(names(list(repositories, options: hidden)), ["app", "busy", "quiet", "unknown"])
    let section = list(repositories).sections[0]
    XCTAssertEqual(section.behind.map(\.id), ["/work/busy"])
    XCTAssertEqual(section.merged, [CleanupTarget(repositoryPath: "/work/app", branch: "two", worktreePath: "/work/app-two")])
    XCTAssertEqual([section.isPart, list(repositories, filter: .behind).sections[0].isPart], [false, true])
  }

  func testAWorkspacePullsOnlyWhatNeedsNoQuestion() {
    let behind = { (ahead: Int) in CheckoutStatus.Upstream(name: "origin/main", ahead: ahead, behind: 2) }
    let section = list([
      repository(
        "app", main: checkout("/work/app", upstream: behind(0)), worktrees: [checkout("/work/app-one", branch: "one", upstream: behind(0))]),
      repository("both", main: checkout("/work/both", upstream: behind(1))),
      repository("busy", main: checkout("/work/busy", upstream: behind(0), claims: [claim()])),
      repository("local", main: checkout("/work/local"), remotes: []), RepositoryEntry(workspaceID: "personal", path: "/work/unread"),
    ]).sections[0]
    XCTAssertEqual(section.behind.map(\.id), ["/work/app", "/work/app-one", "/work/both", "/work/busy"])
    XCTAssertEqual(
      section.pulled(at: now), [.init(checkouts: ["/work/app", "/work/app-one"], repository: ["/work/app", "/work/app-one"])])
    XCTAssertEqual(section.fetched.map(\.checkouts), [["/work/app"], ["/work/both"], ["/work/busy"]])
    XCTAssertFalse(section.isPart)
  }

  func testWhatIsDoneInAWorkspaceLeavesOutWhatIsNotShown() {
    let behind = CheckoutStatus.Upstream(name: "origin/main", ahead: 0, behind: 2)
    let repositories = [
      repository(
        "app", main: checkout("/work/app", upstream: behind),
        worktrees: ["one", "two", "twofold"].map { checkout("/work/app-" + $0, branch: $0, upstream: behind, merged: $0 != "twofold") }),
      repository("library", main: checkout("/work/library", upstream: behind)),
    ]
    let section = list(repositories, search: "two").sections[0]
    XCTAssertTrue(section.isPart)
    let all = ["/work/app", "/work/app-one", "/work/app-two", "/work/app-twofold"]
    XCTAssertEqual(section.fetched, [.init(checkouts: ["/work/app"], repository: all)], "All of them are waited for")
    XCTAssertEqual(section.pulled(at: now), [.init(checkouts: ["/work/app", "/work/app-two", "/work/app-twofold"], repository: all)])
    XCTAssertEqual(section.merged, [CleanupTarget(repositoryPath: "/work/app", branch: "two", worktreePath: "/work/app-two")])
    let withoutWorktrees = list(repositories, options: options { $0.showsWorktrees = false }).sections[0]
    XCTAssertEqual(withoutWorktrees.pulled(at: now).map(\.checkouts), [["/work/app"], ["/work/library"]])
    XCTAssertEqual(withoutWorktrees.merged, [])
  }

  func testEachViewOptionLeavesOutWhatItSays() {
    let repositories = [
      repository("app", worktrees: [checkout("/work/app-one", branch: "one", claims: [claim(harness: "claude")])]),
      repository("feature", main: checkout("/work/feature", branch: "feature", upstream: .init(name: "origin/feature", isGone: true))),
      repository("local", main: checkout("/work/local", claims: [claim(harness: "codex", status: .waiting)]), remotes: []),
      repository("elsewhere", workspace: "other"), RepositoryEntry(workspaceID: "personal", path: "/work/unread"),
    ]
    let shown: (_ change: (_ options: inout RepositoryViewOptions) -> Void) -> [String] = {
      names(list(repositories, options: options($0))).filter { !$0.hasPrefix(" ") }
    }
    XCTAssertEqual(shown { _ in }, ["app", "feature", "local", "unread", "elsewhere"])
    XCTAssertEqual(shown { $0.worktrees = .with }, ["app"])
    XCTAssertEqual(shown { $0.worktrees = .without }, ["feature", "local", "unread", "elsewhere"])
    XCTAssertEqual(shown { $0.hiddenWorkspaces = ["/work"] }, ["elsewhere"])
    XCTAssertEqual(shown { $0.checkedOut = .defaultBranch }, ["app", "local", "elsewhere"])
    XCTAssertEqual(shown { $0.checkedOut = .otherBranch }, ["feature", "unread"])
    XCTAssertEqual(shown { $0.agent = .harness("claude-code") }, ["app"], "One agent can be recorded under several names")
    XCTAssertEqual(shown { $0.agent = .harness("codex") }, ["local"])
    XCTAssertEqual(shown { $0.agent = .none }, ["feature", "unread", "elsewhere"])
    XCTAssertEqual(shown { $0.remote = .published }, ["app", "elsewhere"])
    XCTAssertEqual(shown { $0.remote = .unpublished }, ["feature", "local", "unread"])
  }

  func testEveryFilterInTheOptionsIsNamedAndCanBeRemoved() throws {
    let all = options {
      $0.worktrees = .with
      $0.showsWorktrees = false
      $0.hiddenWorkspaces = ["/work"]
      $0.checkedOut = .otherBranch
      $0.agent = .harness("codex")
      $0.remote = .unpublished
      $0.order = .mostBehind
    }
    let filters = all.filters(among: [personal, other])
    XCTAssertEqual(filters.map(\.name), ["With worktrees", "other only", "Not on default branch", "Codex", "Not published"])
    XCTAssertEqual(all.filters(among: [other]).map(\.id), [.worktrees, .checkedOut, .agent, .remote], "That workspace is gone")
    XCTAssertEqual(all.filters(among: [personal])[1].name, "Some workspaces", "None is left to name")
    var cleared = all
    for filter in filters { filter.remove(&cleared) }
    XCTAssertEqual(
      cleared,
      options {
        $0.showsWorktrees = false
        $0.order = .mostBehind
      }, "How the list looks isn’t a filter")
    XCTAssertEqual(
      options {
        $0.worktrees = .without
        $0.checkedOut = .defaultBranch
        $0.agent = .none
        $0.remote = .published
      }.filters(among: [personal]).map(\.name), ["Without worktrees", "On default branch", "No agent", "Published"])
    XCTAssertEqual(try JSONDecoder().decode(RepositoryViewOptions.self, from: JSONEncoder().encode(all)), all)
  }

  func testOrdersRepositoriesAndBreaksTiesByName() {
    let behind: (_ name: String, _ count: Int, _ committed: TimeInterval) -> RepositoryEntry = { name, count, committed in
      repository(
        name, main: checkout("/work/" + name, upstream: .init(name: "origin/main", behind: count), committed: -100),
        worktrees: [checkout("/work/\(name)-work", branch: "work", committed: committed)])
    }
    let repositories = [behind("b10", 3, -50), behind("b9", 3, -10), behind("a", 0, -50)]
    let order: (_ order: RepositoryViewOptions.Order) -> [String] = { order in
      names(
        list(
          repositories,
          options: options {
            $0.order = order
            $0.showsWorktrees = false
          }))
    }
    XCTAssertEqual(order(.name), ["a", "b9", "b10"])
    XCTAssertEqual(order(.lastCommit), ["b9", "a", "b10"])
    XCTAssertEqual(order(.mostBehind), ["b9", "b10", "a"])
    let twins = ["/work/z/app", "/work/a/app"].map { RepositoryEntry(workspaceID: "personal", path: $0) }
    XCTAssertEqual(list(twins).sections[0].rows.map(\.repository.path), ["/work/a/app", "/work/z/app"])
  }

  func testSearchFindsARepositoryOrOneOfItsBranches() {
    let repositories = [
      repository(
        "bioskop-server",
        worktrees: [checkout("/work/b-delete", branch: "feature/delete-items"), checkout("/work/b-crop", branch: "feature/crop")]),
      repository("casa", main: checkout("/work/casa", branch: "release")),
    ]
    XCTAssertEqual(names(list(repositories, search: "BIOSKOP")), ["bioskop-server", "  feature/crop", "  feature/delete-items"])
    XCTAssertEqual(names(list(repositories, search: "delete")), ["bioskop-server", "  feature/delete-items"])
    XCTAssertEqual(names(list(repositories, search: "bioskop crop")), ["bioskop-server", "  feature/crop"])
    XCTAssertEqual(names(list(repositories, search: "release")), ["casa"])
    XCTAssertTrue(list(repositories, search: "nothing").isEmpty)
  }

  func testRepositoriesNobodyListedShowOnlyWithoutAFilter() {
    let unlisted = [UnlistedRepository(workspaceID: "personal", path: "/work/new", claims: [claim()])]
    let shown: (_ filter: RepositoryStatusFilter, _ options: RepositoryViewOptions, _ search: String) -> [String] = {
      RepositoryList(workspaces: [personal, other], repositories: [], unlisted: unlisted, filter: $0, options: $1, search: $2, at: now)
        .sections.flatMap(\.unlisted).map(\.name)
    }
    XCTAssertEqual(shown(.all, RepositoryViewOptions(), ""), ["new"])
    XCTAssertEqual(shown(.all, RepositoryViewOptions(), "ne"), ["new"])
    XCTAssertEqual(shown(.all, options { $0.hiddenWorkspaces = ["/other"] }, ""), ["new"])
    XCTAssertEqual(shown(.all, options { $0.hiddenWorkspaces = ["/work"] }, ""), [])
    XCTAssertEqual(shown(.active, RepositoryViewOptions(), ""), [])
    XCTAssertEqual(shown(.all, options { $0.worktrees = .with }, ""), [])
    XCTAssertEqual(shown(.all, RepositoryViewOptions(), "other"), [])
  }
}

final class RepositoryDescriptionTests: XCTestCase {
  func testSaysWhoWorksInAWorktreeOrWhatIsLeftOfIt() {
    let cases: [(CheckoutEntry, String)] = [
      (checkout(claims: [claim(harness: "claude-code")]), "Claude Code, working"), (checkout(detected: session("codex")), "Codex, working"),
      (checkout(claims: [claim(status: .waiting)]), "Codex, waiting"),
      (checkout(claims: [claim(status: .waiting)], detected: session()), "Claude Code, working"),
      (checkout(claims: [claim(updated: -3 * 86_400)]), "Codex, quiet since 3 days ago"),
      (checkout(claims: [claim(status: .waiting, updated: -3 * 86_400)]), "Codex, quiet since 3 days ago"),
      (checkout(merged: true), "Ready to clean up"),
      (checkout(merged: true, changes: .init(count: 1), committed: -120), "No session, 2 min ago"),
      (checkout(merged: true, changes: nil, committed: -120), "No session, 2 min ago"),
      (checkout(committed: -3 * 3_600), "No session, 3 h ago"),
      (CheckoutEntry(status: CheckoutStatus(path: "/work/app", branch: "main", head: commitHash)), "No session"),
      (
        CheckoutEntry(status: CheckoutStatus(path: "/else", location: .outsideWorkspaces, branch: "main", head: commitHash)),
        "Outside the workspaces"
      ),
      (
        CheckoutEntry(status: CheckoutStatus(path: "/gone", location: .unreachable, branch: "main", head: commitHash)), "Its folder is gone"
      ),
    ]
    for (entry, expected) in cases { XCTAssertEqual(entry.summary(at: now), expected) }
    XCTAssertEqual(checkout(branch: nil).branchName, "Detached at aaaaaaa")
  }

  func testGivesADateAsAnAgeForAWeek() {
    let ages: [(TimeInterval, String)] = [
      (0, "just now"), (59, "just now"), (60, "1 min ago"), (3_599, "59 min ago"), (3_600, "1 h ago"), (86_399, "23 h ago"),
      (86_400, "1 day ago"), (2 * 86_400, "2 days ago"), (604_799, "6 days ago"),
    ]
    for (age, expected) in ages { XCTAssertEqual(now.addingTimeInterval(-age).briefly(at: now), expected) }
    let old = now.addingTimeInterval(-604_800)
    XCTAssertEqual(old.briefly(at: now), old.formatted(date: .abbreviated, time: .omitted))
    let later = now.addingTimeInterval(60)
    XCTAssertEqual(later.briefly(at: now), later.formatted(date: .abbreviated, time: .shortened))
  }

  func testSaysWhyARepositoryHasNoBranchToShow() {
    let status: (RepositoryStatus.Condition) -> RepositoryEntry = {
      RepositoryEntry(
        workspaceID: "personal", path: "/work/app", status: RepositoryStatus(workspaceID: "personal", path: "/work/app", condition: $0))
    }
    XCTAssertEqual(repository().summary, "main")
    XCTAssertEqual(RepositoryEntry(workspaceID: "personal", path: "/work/app").summary, "Not read yet")
    XCTAssertEqual(status(.absent).summary, "Not on this Mac")
    XCTAssertEqual(status(.unreadable).summary, "Couldn’t be read")
    XCTAssertEqual(status(.read).summary, "No checkout")
  }

  func testABranchThatFollowsAnotherOneHasNoUpstreamOfItsOwn() {
    let branch: (_ name: String, _ upstream: String?) -> Branch = { name, upstream in
      Branch(name: name, head: commitHash, upstream: upstream.map { .init(name: $0, behind: 5) }, lastCommitSubject: "")
    }
    let entry = repository()
    let others = [nil, "main", "work", "origin/main", "origin/fix/work"]
    for upstream in others { XCTAssertNil(entry.ownUpstream(of: branch("work", upstream))) }
    XCTAssertEqual(entry.ownUpstream(of: branch("work", "origin/work"))?.name, "origin/work")
    XCTAssertEqual(entry.ownUpstream(of: branch("main", "origin/main"))?.behind, 5)
  }

  func testAHunkIsNamedByItsPlaceAndCopiedAsAPatch() {
    let line: (FileDifference.Line.Kind, String, Int?, Int?) -> FileDifference.Line = {
      .init(kind: $0, text: $1, oldNumber: $2, newNumber: $3)
    }
    let lines = [line(.context, "a", 4, 4), line(.removed, "b", 5, nil), line(.added, "c", nil, 5), line(.context, "", 6, 6)]
    let hunk = FileDifference.Hunk(heading: "", lines: lines)
    XCTAssertEqual(hunk.title, "Lines 4 to 6")
    XCTAssertEqual(hunk.patchText, " a\n-b\n+c\n \n")
    XCTAssertEqual(FileDifference.Hunk(heading: "func a()", lines: lines).title, "func a()")
    XCTAssertEqual(FileDifference.Hunk(heading: "", lines: [lines[1]]).title, "Line 5")
    let moved = [line(.removed, "b", 90, nil), line(.context, "a", 91, 4), line(.added, "c", nil, 5)]
    XCTAssertEqual(
      FileDifference.Hunk(heading: "", lines: moved).title, "Lines 4 to 5", "Never from a number of one file to one of the other")
    XCTAssertEqual(FileDifference.Hunk(heading: "", lines: []).title, "")
  }

  func testAChangedFileIsShownByItsNameAndFolder() {
    let file: (String, ChangedFile.Kind) -> ChangedFile = { ChangedFile(path: $0, kind: $1) }
    XCTAssertEqual(file("Sources/App/Main.swift", .modified).name, "Main.swift")
    XCTAssertEqual(file("Sources/App/Main.swift", .modified).folder, "Sources/App")
    XCTAssertEqual(file("notes.txt", .added).folder, "")
    XCTAssertEqual(file("Sources/New/", .untracked).name, "New")
    XCTAssertEqual(file("Sources/New/", .untracked).folder, "Sources")
    XCTAssertEqual(Array(file("Sources/\u{301}a", .added).name.utf8), Array("\u{301}a".utf8), "The mark belongs to the name")
    XCTAssertEqual(file("Sources/\u{301}a", .added).folder, "Sources")
  }

  func testAFileWithoutLinesSaysWhy() {
    let texts: [ChangedFile.Kind: String] = [
      .added: "is empty", .untracked: "is empty", .deleted: "was empty", .renamed: "name or permissions",
    ]
    for (kind, text) in texts { XCTAssertTrue(kind.emptyDifference.contains(text), "\(kind)") }
  }
}

/// Changes to the list of repositories, which are changes to the configuration file.
@MainActor final class RepositoryListingTests: XCTestCase {
  private var model: LogbookModel!
  private var store: LogbookStore!
  private var root: URL!

  override func setUp() async throws {
    let (store, directory) = try makeTemporaryStore(now: { now })
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    self.store = store
    root = URL(fileURLWithPath: canonicalPath(directory)).appendingPathComponent("code")
    for name in ["listed", "new", "other", "inner/deep/repo"] { try initializeRepository(at: root.appendingPathComponent(name)) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("plain"), withIntermediateDirectories: false)
    try initializeRepository(at: root.deletingLastPathComponent().appendingPathComponent("code-outside"))
    var text = ""
    for workspace in [
      LogbookConfiguration.Workspace(name: "code", root: root.path, repositories: [.init(name: "listed")]),
      .init(name: "inner", root: root.path + "/inner"),
    ] { text = try LogbookConfiguration.editing(text, with: .addWorkspace(workspace)).text }
    try Data(text.utf8).write(to: store.fixtureConfiguration.fileURL)
    try store.fixtureConfiguration.synchronize(store)
    model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
  }

  override func tearDown() async throws { await model.cancelActions() }

  private func listed() throws -> [String: [String]] {
    let workspaces = try store.fixtureConfiguration.read()?.configuration.workspaces ?? []
    return Dictionary(uniqueKeysWithValues: workspaces.map { ($0.name, $0.repositories.map(\.name)) })
  }

  func testAddsEachRepositoryToTheWorkspaceClosestAroundIt() async throws {
    model.addRepositories(["new", "inner/deep/repo", "listed", "other"].map { root.appendingPathComponent($0) })
    try await waitUntil { self.model.repositories.count == 4 }
    XCTAssertEqual(try listed(), ["code": ["listed", "new", "other"], "inner": ["deep/repo"]])
    XCTAssertNil(model.refusedChange)
  }

  func testAMarkAtTheStartOfANameStaysInIt() async throws {
    let name = "\u{301}accent"
    let folder = root.appendingPathComponent(name)
    try initializeRepository(at: folder)
    model.addRepositories([folder])
    try await waitUntil { self.model.repositories.count == 2 }
    XCTAssertEqual(try listed()["code"]?.map { Array($0.utf8) }, [Array("listed".utf8), Array(name.utf8)])
    model.askToRemove(try XCTUnwrap(model.repositories.last))
    model.remove(try XCTUnwrap(model.removal))
    try await waitUntil { self.model.repositories.count == 1 }
    XCTAssertEqual(try listed()["code"], ["listed"])
  }

  func testSaysWhyAFolderCannotBeAddedAndAddsNoneOfThem() async throws {
    let before = try listed()
    for (folder, reason) in [("plain", "isn’t a Git repository."), ("../code-outside", "isn’t inside a workspace.")] {
      let path = canonicalWorkspacePath(root.appendingPathComponent(folder).path)
      model.addRepositories([root.appendingPathComponent("new"), URL(fileURLWithPath: path)])
      try await waitUntil { self.model.refusedChange != nil }
      XCTAssertTrue(model.refusedChange?.hasPrefix("\(path.abbreviatedPath) \(reason)") == true, model.refusedChange ?? "")
      XCTAssertEqual(try listed(), before)
      model.refusedChange = nil
    }
  }

  func testRemovesARepositoryFromTheListAndLeavesItsFolder() async throws {
    let entry = try XCTUnwrap(model.repositories.first)
    let before = try listed()
    model.askToRemove(entry)
    let removal = try XCTUnwrap(model.removal)
    XCTAssertEqual(removal, .repository("listed", from: "code"))
    XCTAssertEqual(try listed(), before, "It asks first")
    model.remove(removal)
    try await waitUntil { self.model.repositories.isEmpty }
    XCTAssertEqual(try listed(), ["code": [], "inner": []])
    XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path))
    // Asked for again from a menu that was open meanwhile.
    model.remove(removal)
    model.addRepositories([root.appendingPathComponent("new")])
    try await waitUntil { self.model.repositories.count == 1 }
    XCTAssertNil(model.refusedChange)
  }
}

final class RepositoryInventoryTests: XCTestCase {
  func testPairsEachCheckoutWithTheOpenClaimsAndTheLatestSessionThere() throws {
    let root = canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryInventory"))
    defer { try? FileManager.default.removeItem(atPath: root) }
    for folder in ["app/.git", "app-work", "app-other", "new/.git", "inner/deep/.git", "unread/.git", "plain", "unread-work", "new-work"] {
      try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
    }
    for name in ["unread", "new"] {
      try Data("gitdir: \(root)/\(name)/.git/worktrees/\(name)-work\n".utf8).write(to: URL(fileURLWithPath: root + "/\(name)-work/.git"))
    }
    // Only the scan can tell where this one belongs, because its repository has its Git folder somewhere else.
    try Data("gitdir: \(root)/store/app.git/worktrees/app-work\n".utf8).write(to: URL(fileURLWithPath: root + "/app-work/.git"))
    let app = root + "/app"
    let work = root + "/app-work"
    var workspace = WorkspaceRoot(id: "personal", path: root, name: "personal", addedAt: now, repositories: [app, root + "/unread"])
    let inner = WorkspaceRoot(id: "inner", path: root + "/inner", name: "inner", addedAt: now, repositories: [])
    let status = RepositoryStatus(
      workspaceID: "personal", path: app, defaultBranch: "main",
      checkouts: [
        CheckoutStatus(path: app, branch: "main", head: commitHash), CheckoutStatus(path: work, branch: "feature", head: commitHash),
        CheckoutStatus(path: root + "/app-other", branch: nil, head: commitHash),
      ])
    let gone = RepositoryStatus(workspaceID: "personal", path: root + "/unread", condition: .absent)
    // Leads from the folder the tests run in to the top, so that the relative path of a claim would find the repository `new` if it were looked
    // up. The claim then would be among those of `new` below.
    let upwards = FileManager.default.currentDirectoryPath.split(separator: "/").map { _ in ".." }.joined(separator: "/")
    let items = [
      claim("older", repository: app, branch: "feature", worktree: work, updated: -20),
      claim("newer", repository: app, branch: "feature", worktree: work, updated: -10),
      claim("closed", repository: app, branch: "feature", worktree: work, status: .completed),
      claim("elsewhere", repository: app, branch: "feature", worktree: root + "/app-other"), claim("main", repository: app),
      claim("unlisted", repository: root + "/new"), claim("inner", repository: root + "/inner/deep"),
      claim("closed-unlisted", repository: root + "/inner", status: .completed), claim("outside", repository: "/outside/repo"),
      claim("by-worktree-path", repository: work, branch: "other"), claim("deleted", repository: root + "/deleted"),
      claim("plain", repository: root + "/plain"), claim("worktree", repository: root + "/new-work"),
      claim("worktree-of-listed", repository: root + "/unread-work"), claim("relative", repository: upwards + root + "/new"),
      claim("relative-worktree", repository: root + "/new", worktree: "new-work"),
    ]
    let sessions = [session(at: work, age: 50), session("grok", at: work, age: 20), session("cursor", at: work, age: -20)]
    let read: (_ workspace: WorkspaceRoot, _ statuses: [RepositoryStatus]) -> WorkspaceInventory = {
      WorkspaceInventory(items: items, workspaces: [$0, inner], discoveries: [], repositories: $1, harnessActivity: sessions, at: now)
    }
    let inventory = read(workspace, [status, gone])
    XCTAssertEqual(inventory.repositories.map(\.path), workspace.repositories)
    let entry = try XCTUnwrap(inventory.repositories.first)
    XCTAssertEqual(entry.status, status)
    XCTAssertEqual(entry.main?.claims.map(\.id), ["main"])
    XCTAssertNil(entry.main?.detected)
    XCTAssertEqual(entry.worktrees.map(\.id), [work, root + "/app-other"])
    XCTAssertEqual(entry.worktrees[0].claims.map(\.id), ["newer", "older"])
    XCTAssertEqual(entry.worktrees[0].detected?.harness, "grok")
    XCTAssertEqual(entry.worktrees[1].claims, [])
    XCTAssertEqual(inventory.repositories[1], RepositoryEntry(workspaceID: "personal", path: gone.path, status: gone))
    XCTAssertEqual(inventory.unlisted.map(\.path), [root + "/inner/deep", root + "/new"])
    XCTAssertEqual(inventory.unlisted.map(\.workspaceID), ["inner", "personal"])
    XCTAssertEqual(inventory.unlisted.map { $0.claims.map(\.id) }, [["inner"], ["unlisted", "worktree", "relative-worktree"]])

    let partial = read(workspace, [status])
    XCTAssertEqual(partial.repositories[1], RepositoryEntry(workspaceID: "personal", path: gone.path))
    XCTAssertEqual(partial.unlisted, inventory.unlisted, "A worktree says itself what it belongs to, also before that was read")
    let unreadable = read(workspace, [status, RepositoryStatus(workspaceID: "personal", path: gone.path, condition: .unreadable)])
    XCTAssertEqual(unreadable.unlisted, inventory.unlisted)
    workspace.repositories.append(root + "/new")
    let listed = read(workspace, [status, gone, RepositoryStatus(workspaceID: "personal", path: root + "/new")])
    XCTAssertEqual(listed.unlisted.map(\.workspaceID), ["inner"])

    // Where a folder was replaced by a link, nothing is granted, and so nothing is looked at.
    try FileManager.default.moveItem(atPath: root + "/inner", toPath: root + "/moved")
    try FileManager.default.createSymbolicLink(atPath: root + "/inner", withDestinationPath: root + "/moved")
    XCTAssertEqual(read(WorkspaceRoot(id: "other", path: root + "/plain", name: "other", addedAt: now), []).unlisted, [])
  }

  func testFindsTheSessionInARepositoryThatIsListedThroughALink() throws {
    let root = canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryInventory"))
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createDirectory(atPath: root + "/app", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/app")
    let workspace = WorkspaceRoot(id: "personal", path: root, name: "personal", addedAt: now, repositories: [root + "/link"])
    let status = RepositoryStatus(
      workspaceID: "personal", path: root + "/link", checkouts: [CheckoutStatus(path: root + "/link", branch: "main", head: commitHash)])
    let inventory = WorkspaceInventory(
      items: [], workspaces: [workspace], discoveries: [], repositories: [status], harnessActivity: [session(at: root + "/app")], at: now)
    XCTAssertEqual(inventory.repositories.first?.main?.detected?.harness, "claude-code")
  }

  func testARepositoryHasTheSessionsThatNameItOrOneOfItsCheckouts() throws {
    let directory = canonicalPath(try makeTemporaryDirectory(prefix: "RepositorySessions"))
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (root, app, work) = (directory + "/root", directory + "/root/app", directory + "/root/app-work")
    for folder in [app + "/.git", work, root + "/other/.git"] {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    // A link inside the workspace is followed. One outside isn’t looked at, although it leads inside.
    for (link, folder) in [(root + "/link", app), (directory + "/outside", app), (directory + "/other", root + "/other")] {
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
    }
    let workspace = WorkspaceRoot(id: "personal", path: root, name: "personal", addedAt: now, repositories: [app])
    let status = RepositoryStatus(
      workspaceID: "personal", path: app, defaultBranch: "main",
      checkouts: [
        CheckoutStatus(path: app, branch: "main", head: commitHash), CheckoutStatus(path: work, branch: "feature", head: commitHash),
      ])
    let day: TimeInterval = 86_400
    let items = [
      claim("a", repository: app, branch: "feature", worktree: work, session: "one", updated: -50),
      claim("b", repository: app, branch: "gone", worktree: work, session: "one", updated: -60),
      claim("c", repository: root + "/link", session: "linked", updated: -40), claim("d", repository: work, branch: "x", updated: -70),
      claim("e", repository: root + "/other"), claim("f", repository: directory + "/outside"), claim("i", repository: directory + "/other"),
      claim("g", repository: app, status: .completed, updated: -day), claim("h", repository: app, status: .completed, updated: -40 * day),
      claim("j", repository: app, session: "one", status: .completed, updated: -day),
    ]
    let inventory = WorkspaceInventory(
      items: items, workspaces: [workspace], discoveries: [], repositories: [status], harnessActivity: [], at: now)
    let sessions = try XCTUnwrap(inventory.repositories.first).sessions
    XCTAssertEqual(sessions.map { $0.claims.map(\.id) }, [["c"], ["a", "b"], ["d"], ["g"]])
    XCTAssertEqual(
      sessions.map { $0.claims.map(\.checkout) }, [[app], [work, nil], [nil], [app]], "A claim on another branch has no checkout")
    let location = { (item: WorkItem, isAsking: Bool) in inventory.repositories.location(of: item, isAskingForReview: isAsking)?.item }
    let rows = items.map { location($0, false) }
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: zip(items.map(\.id), rows)),
      [
        "a": .checkout(work), "b": .session(sessions[1].id), "c": .checkout(app), "d": .session(sessions[2].id), "e": nil, "f": nil,
        "i": nil, "g": .checkout(app), "h": nil, "j": .checkout(app),
      ])
    XCTAssertEqual(location(items[1], true), .session(sessions[1].id), "Its branch is gone")
    let elsewhere = claim("k", repository: app, branch: "feature", worktree: app, session: "one")
    let branch = DiscoveredWork(workspaceID: "personal", repositoryPath: app, repositoryName: "app", branch: "x", lastCommitSubject: "")
    let asking = WorkspaceInventory(
      items: [elsewhere, items[3]], workspaces: [workspace], discoveries: [branch], repositories: [status], harnessActivity: [], at: now)
    let places = { (isAsking: Bool) in
      [elsewhere, items[3]].map { asking.repositories.location(of: $0, isAskingForReview: isAsking)?.item }
    }
    let own = try XCTUnwrap(asking.repositories.first).sessions.map { RepositoryOutline.Item.session($0.id) }
    XCTAssertEqual(places(false), own)
    XCTAssertEqual(places(true), [.checkout(work), .branch(Branch.id("x"))], "They are where their branches are by now")
    XCTAssertEqual(inventory.unlisted.map(\.path), [root + "/other"])
    XCTAssertEqual(inventory.unlisted.first?.claims.map(\.id), ["e"])
  }

  func testARepositoryHasTheUnfinishedBranchesThatAreNotCheckedOut() throws {
    let workspace = WorkspaceRoot(id: "personal", path: "/work", name: "personal", addedAt: now, repositories: ["/work/app", "/work/side"])
    let branch = { (name: String, repository: String, workspace: String, worktree: String?, isDetached: Bool) in
      DiscoveredWork(
        workspaceID: workspace, repositoryPath: repository, repositoryName: "app", branch: name, worktreePath: worktree,
        lastCommitSubject: "", isDetachedCheckout: isDetached)
    }
    let statuses = [
      RepositoryStatus(
        workspaceID: "personal", path: "/work/app", checkouts: [CheckoutStatus(path: "/work/app", branch: "main", head: "h")]),
      // Listed by one of its worktrees, while the scan names the repository after its main checkout.
      RepositoryStatus(
        workspaceID: "personal", path: "/work/side",
        checkouts: [
          CheckoutStatus(path: "/work/whole", branch: "main", head: "h"), CheckoutStatus(path: "/work/side", branch: "s", head: "h"),
        ]),
    ]
    let inventory = WorkspaceInventory(
      items: [], workspaces: [workspace],
      discoveries: [
        branch("idle", "/work/app", "personal", nil, false), branch("open", "/work/app", "personal", "/work/app-open", false),
        branch("Detached", "/work/app", "personal", nil, true), branch("theirs", "/work/app", "other", nil, false),
        branch("whole", "/work/whole", "personal", nil, false), branch("main", "/work/app", "personal", nil, false),
      ], repositories: statuses, harnessActivity: [], at: now)
    XCTAssertEqual(inventory.repositories.map { $0.unfinishedBranches.map(\.branch) }, [["idle"], ["whole"]])
  }

  @MainActor func testTheListKeepsAStatusOnlyForTheWorkspacesItWasReadFor() async throws {
    let (store, directory) = try makeTemporaryStore(now: { now })
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("workspace")
    for name in ["first", "second"] { try initializeRepository(at: root.appendingPathComponent(name)) }
    let discovery = HeldDiscovery()
    _ = try store.addWorkspace(path: root.path)
    try store.writeFixtureConfiguration()
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
    XCTAssertEqual(model.repositories.map(\.name), ["first", "second"])
    XCTAssertEqual(model.repositories.map(\.main?.status.branch), ["main", "main"])
    await model.refresh()
    XCTAssertEqual(model.repositories.compactMap(\.status).count, 2, "Reading the store again keeps what the scan found")

    await discovery.hold()
    let third = root.appendingPathComponent("third")
    try initializeRepository(at: third)
    model.addRepositories([third])
    try await waitUntil { await discovery.isWaiting }
    XCTAssertEqual(model.repositories.map(\.name), ["first", "second", "third"])
    XCTAssertEqual(model.repositories.compactMap(\.status), [], "What was read for other workspaces isn’t shown")
    await discovery.release()
    try await waitUntil { model.repositories.compactMap(\.status).count == 3 }
    await model.cancelActions()
  }
}
