import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

private let now = Date(timeIntervalSince1970: 2_000_000_000)

private func commit(_ id: String, _ parents: [String] = [], references: [Commit.Reference] = []) -> Commit {
  Commit(id: id, parents: parents, subject: id, author: "Author", authoredAt: now, references: references)
}

private func checkout(_ path: String, branch: String?, head: String, changes: Int? = 0, upstream: CheckoutStatus.Upstream? = nil)
  -> CheckoutEntry
{
  CheckoutEntry(
    status: CheckoutStatus(
      path: path, branch: branch, head: head, upstream: upstream, changes: changes.map { CheckoutStatus.Changes(count: $0) }))
}

private func repository(_ checkouts: [CheckoutEntry], defaultBranch: String? = "main") -> RepositoryEntry {
  RepositoryEntry(
    workspaceID: "personal", path: "/work/app",
    status: RepositoryStatus(
      workspaceID: "personal", path: "/work/app", defaultBranch: defaultBranch, remotes: ["origin"], checkouts: checkouts.map(\.status)),
    checkouts: checkouts)
}

/// Each row as its lane, then its lines as edge lane, middle lane and colour: `1 a[0-0:0] b[0-1:0]`.
private func drawing(_ graph: CommitGraph) -> [String] {
  let text: (_ lines: [CommitGraph.Line]) -> String = { lines in
    lines.sorted { ($0.edgeLane, $0.middleLane) < ($1.edgeLane, $1.middleLane) }.map { "\($0.edgeLane)-\($0.middleLane):\($0.color)" }
      .joined(separator: " ")
  }
  return graph.rows.map { "\($0.lane):\($0.color) a[\(text($0.above))] b[\(text($0.below))]" }
}

final class CommitGraphTests: XCTestCase {
  private func graph(_ nodes: [(id: String, parents: [String])], mainline: String? = nil) -> CommitGraph {
    CommitGraph(nodes: nodes.map { .init(id: $0.id, parents: $0.parents) }, mainline: mainline)
  }

  func testAStraightHistoryIsOneLineFromTheFirstDotToTheLast() {
    let graph = graph([("c", ["b"]), ("b", ["a"]), ("a", [])])
    XCTAssertEqual(drawing(graph), ["0:0 a[] b[0-0:0]", "0:0 a[0-0:0] b[0-0:0]", "0:0 a[0-0:0] b[]"])
    XCTAssertEqual(graph.laneCount, 1)
    XCTAssertEqual(self.graph([]).rows, [])
  }

  func testABranchKeepsItsLaneUntilTheCommitItCameFrom() {
    let graph = graph([("feature", ["base"]), ("main", ["base"]), ("base", [])])
    XCTAssertEqual(drawing(graph), ["0:0 a[] b[0-0:0]", "1:1 a[0-0:0] b[0-0:0 1-1:1]", "0:0 a[0-0:0 1-0:1] b[]"])
    XCTAssertEqual(graph.laneCount, 2)
  }

  func testTheMainlineHasTheFirstLaneAndIsNotDrawnAboveItsNewestCommit() {
    let graph = graph([("feature", ["base"]), ("main", ["base"]), ("base", [])], mainline: "main")
    XCTAssertEqual(drawing(graph), ["1:1 a[] b[1-1:1]", "0:0 a[1-1:1] b[0-0:0 1-1:1]", "0:0 a[0-0:0 1-0:1] b[]"])
    XCTAssertEqual(
      self.graph([("only", [])], mainline: "elsewhere").rows.map(\.lane), [0], "No lane is kept for a commit that isn’t in the list")
  }

  func testAMergeDrawsALineToEachParentAndReusesTheLaneThatAlreadyLeadsThere() {
    let graph = graph([("merge", ["main", "side"]), ("side", ["base"]), ("main", ["base"]), ("base", [])])
    XCTAssertEqual(
      drawing(graph),
      ["0:0 a[] b[0-0:0 1-0:1]", "1:1 a[0-0:0 1-1:1] b[0-0:0 1-1:1]", "0:0 a[0-0:0 1-1:1] b[0-0:0 1-1:1]", "0:0 a[0-0:0 1-0:1] b[]"])
    let shared = self.graph([("tip", ["base"]), ("merge", ["other", "base"]), ("other", ["base"]), ("base", [])])
    XCTAssertEqual(drawing(shared)[1], "1:1 a[0-0:0] b[0-0:0 0-1:0 1-1:1]")
    XCTAssertEqual(shared.laneCount, 2)
    let kept = self.graph([("feature", ["x", "main"]), ("main", ["x"]), ("x", [])], mainline: "main")
    XCTAssertEqual(drawing(kept)[0], "1:1 a[] b[1-1:1 2-1:2]", "A lane that isn’t drawn yet can’t be joined")
    XCTAssertEqual(drawing(kept)[1], "0:0 a[1-1:1 2-0:2] b[0-0:0 1-1:1]")
  }

  func testALaneIsUsedAgainOnceItsBranchHasEnded() {
    let graph = graph([("a", ["root"]), ("b", ["root"]), ("c", []), ("d", ["root"]), ("root", [])])
    XCTAssertEqual(graph.rows.map(\.lane), [0, 1, 2, 2, 0])
    XCTAssertEqual(graph.rows.map(\.color), [0, 1, 2, 3, 0])
    XCTAssertEqual(graph.laneCount, 3)
  }
}

final class HistoryTableTests: XCTestCase {
  private let main = Commit.Reference(kind: .branch, name: "main")

  func testUncommittedChangesComeFirstAndLeadToTheirCommit() {
    let app = repository([
      checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "f", changes: 4),
      checkout("/work/clean", branch: "clean", head: "f"), checkout("/work/unknown", branch: "unknown", head: "f", changes: nil),
      checkout("/work/older", branch: "older", head: "not-loaded", changes: 2),
    ])
    let table = HistoryTable(
      history: History(commits: [commit("f", ["m"]), commit("m", references: [main])], hasMore: true), repository: app)
    XCTAssertEqual(table.rows.map(\.id), ["uncommitted:/work/one", "f", "m"])
    guard case .uncommitted(let changed, let count) = table.rows[0], case .commit(_, let checkouts) = table.rows[1] else {
      return XCTFail("Unexpected rows")
    }
    XCTAssertEqual(changed.id, "/work/one")
    XCTAssertEqual(count, 4)
    XCTAssertEqual(checkouts.map(\.id), ["/work/one", "/work/clean", "/work/unknown"])
    XCTAssertEqual(table.graph.rows.map(\.lane), [1, 1, 0])
    XCTAssertTrue(table.hasMore)
    XCTAssertEqual(table.initialRow(for: app.checkouts[1])?.id, "uncommitted:/work/one")
    XCTAssertEqual(table.initialRow(for: app.checkouts[0])?.id, "m")
    XCTAssertEqual(table.initialRow(for: app.checkouts[4])?.id, "uncommitted:/work/one")
  }

  func testTheDefaultBranchHasTheFirstLane() {
    let lanes: (_ references: [Commit.Reference], _ checkouts: [CheckoutEntry], _ defaultBranch: String?) -> [Int] = {
      HistoryTable(
        history: History(commits: [commit("f", ["b"]), commit("m", ["b"], references: $0), commit("b")]),
        repository: repository($1, defaultBranch: $2)
      ).graph.rows.map(\.lane)
    }
    let feature = checkout("/work/app", branch: "feature", head: "f")
    XCTAssertEqual(lanes([main], [feature], "main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/main")], [feature], "main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/release/main")], [feature], "release/main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/not/main")], [feature], "main"), [0, 1, 0])
    XCTAssertEqual(lanes([.init(kind: .tag, name: "main")], [feature], "main"), [0, 1, 0])
    XCTAssertEqual(lanes([main], [feature], nil), [0, 1, 0])
    let changed = checkout("/work/main", branch: "main", head: "m", changes: 1)
    XCTAssertEqual(lanes([main], [feature, changed], "main"), [0, 1, 0, 0], "Its uncommitted changes are where the line starts")
    let detached = checkout("/work/main", branch: nil, head: "m", changes: 1)
    let changedFeature = checkout("/work/app", branch: "feature", head: "f", changes: 1)
    XCTAssertEqual(
      lanes([main], [changedFeature, detached], nil), [0, 1, 0, 1, 0], "A checkout without a branch isn’t on a default branch nobody knows")
  }

  func testChangesInARepositoryWithoutCommitsHaveNoLine() {
    let empty = repository([checkout("/work/app", branch: "main", head: String(repeating: "0", count: 40), changes: 3)])
    let table = HistoryTable(history: History(commits: []), repository: empty)
    XCTAssertEqual(table.rows.map(\.id), ["uncommitted:/work/app"])
    XCTAssertEqual(drawing(table.graph), ["0:0 a[] b[]"])
  }

  func testHistoryStartsFromEveryCheckoutAndTheBranchesTheyFollow() {
    let app = repository([
      checkout("/work/app", branch: "main", head: "m", upstream: .init(name: "origin/main")),
      checkout("/work/one", branch: "one", head: "m", upstream: .init(name: "origin/one", isGone: true)),
      checkout("/work/two", branch: "two", head: "t", upstream: .init(name: "origin/main")),
      checkout("/work/empty", branch: "empty", head: String(repeating: "0", count: 40)),
    ])
    XCTAssertEqual(app.historyTips, ["m", "origin/main", "t", "refs/heads/main", "refs/remotes/origin/main"])
  }
}

@MainActor final class LoaderTests: XCTestCase {
  private struct Refused: LocalizedError { var errorDescription: String? { "Refused" } }

  func testKeepsTheValueWhileReadingAgainButNeverUnderAnotherSubject() async throws {
    let loader = Loader<String, Int>()
    await loader.load("a") { 1 }
    XCTAssertEqual(loader.value, 1)
    let release = DispatchSemaphore(value: 0)
    let started = LockedValues<Int>()
    let again = Task {
      await loader.load("a") {
        started.append(2)
        release.wait()
        return 2
      }
    }
    try await waitUntil { started.values == [2] }
    XCTAssertEqual(loader.value, 1)
    release.signal()
    await again.value
    XCTAssertEqual(loader.value, 2)

    let other = Task {
      await loader.load("b") {
        release.wait()
        return 3
      }
    }
    try await waitUntil { loader.subject == "b" }
    XCTAssertNil(loader.value)
    // The first subject is read again before the second has an answer, which then comes too late.
    await loader.load("a") { 4 }
    release.signal()
    await other.value
    XCTAssertEqual(loader.subject, "a")
    XCTAssertEqual(loader.value, 4)
  }

  func testAFailureReplacesTheValueAndTheNextValueReplacesTheFailure() async {
    let loader = Loader<String, Int>()
    await loader.load("a") { 1 }
    await loader.load("a") { throw Refused() }
    XCTAssertNil(loader.value)
    XCTAssertEqual(loader.failure, "Refused")
    await loader.load("a") { 2 }
    XCTAssertEqual(loader.value, 2)
    XCTAssertNil(loader.failure)
    await loader.load("a") { throw CancellationError() }
    XCTAssertEqual(loader.value, 2)
    XCTAssertNil(loader.failure)
    await loader.load("a") { throw Refused() }
    await loader.load("b") { throw CancellationError() }
    XCTAssertNil(loader.failure)
    loader.clear()
    XCTAssertNil(loader.subject)
  }
}

@MainActor final class RepositoryBrowserTests: XCTestCase {
  private func makeRepository() async throws -> (model: LogbookModel, root: URL) {
    let (store, directory) = try makeTemporaryStore(now: { now })
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("workspace")
    let app = root.appendingPathComponent("app")
    try initializeRepository(at: app)
    try runGit(["branch", "side"], at: app)
    try runGit(["worktree", "add", "-q", "-b", "work", root.appendingPathComponent("app-work").path], at: app)
    _ = try store.addWorkspace(path: root.path)
    try store.writeFixtureConfiguration()
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: GitDiscovery(runtime: fixtureRuntime),
      harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    await model.refresh()
    return (model, root)
  }

  func testShowsTheHistoryBranchesAndFilesOfTheChosenCheckout() async throws {
    let (model, _) = try await makeRepository()
    let app = try XCTUnwrap(model.repositories.first)
    let work = try XCTUnwrap(app.worktrees.first)
    let browser = RepositoryBrowser(reader: RepositoryReader(runtime: fixtureRuntime))
    await browser.loadHistory(of: app, in: model.workspaces)
    XCTAssertNil(browser.history.subject, "Nothing is read before a checkout is chosen")

    browser.show(work.id, of: app)
    await browser.loadHistory(of: app, in: model.workspaces)
    await browser.loadBranches(of: app, in: model.workspaces)
    let history = try XCTUnwrap(browser.history.value)
    XCTAssertEqual(history.commits.map(\.id), [work.status.head])
    XCTAssertEqual(browser.branches.value?.map(\.name).sorted(), ["main", "side", "work"])

    let source = ChangesBrowser.Source.commit(work.status.head, at: work.id)
    await browser.picked.load(source, in: model.workspaces)
    XCTAssertEqual(browser.picked.contents.value?.commit?.id, work.status.head)
    await browser.picked.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.picked.difference.subject?.file, browser.picked.file?.id)

    for name in ["first", "second"] { try Data("new\n".utf8).write(to: URL(fileURLWithPath: work.id).appendingPathComponent(name)) }
    await browser.uncommitted.load(.workingTree(work.id), in: model.workspaces)
    XCTAssertEqual(browser.uncommitted.contents.value?.files.map(\.path), ["first", "second"])
    XCTAssertNil(browser.uncommitted.contents.value?.commit)
    browser.uncommitted.pickedFile = "second"
    await browser.uncommitted.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.uncommitted.difference.subject?.file, "second")
    XCTAssertEqual(
      browser.uncommitted.difference.value, .text([.init(heading: "", lines: [.init(kind: .added, text: "new", newNumber: 1)])]))

    try FileManager.default.removeItem(at: URL(fileURLWithPath: work.id).appendingPathComponent("second"))
    await browser.uncommitted.load(.workingTree(work.id), in: model.workspaces)
    XCTAssertEqual(browser.uncommitted.file?.path, "first", "A file that is gone gives way to the first one")
    await browser.uncommitted.load(.workingTree(app.path), in: model.workspaces)
    XCTAssertNil(browser.uncommitted.pickedFile)
    await browser.uncommitted.loadDifference(in: model.workspaces)
    XCTAssertNil(browser.uncommitted.difference.subject)
    await browser.uncommitted.load(nil, in: model.workspaces)
    XCTAssertNil(browser.uncommitted.contents.subject)
  }

  func testAnotherRepositoryStartsOverAndAnotherCheckoutKeepsTheHistory() {
    let browser = RepositoryBrowser(reader: RepositoryReader(runtime: fixtureRuntime))
    let app = repository([checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "o")])
    let other = RepositoryEntry(workspaceID: "personal", path: "/work/other")
    browser.show("/work/app", of: app)
    browser.pickedRow = "m"
    browser.showMoreHistory()
    browser.show("/work/app", of: app)
    XCTAssertEqual(browser.pickedRow, "m", "The same checkout again changes nothing")
    browser.show("/work/one", of: app)
    XCTAssertNil(browser.pickedRow)
    XCTAssertEqual(browser.historyLimit, 2 * RepositoryBrowser.historyPage)
    browser.show("/work/other", of: other)
    XCTAssertEqual(browser.historyLimit, RepositoryBrowser.historyPage)
  }

  func testReadsSharedHistoryFromACheckoutThatCanBeRead() {
    let outside = CheckoutEntry(status: CheckoutStatus(path: "/outside", location: .outsideWorkspaces, branch: "out", head: "o"))
    let app = repository([checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "o"), outside])
    XCTAssertEqual(app.readablePath(preferring: "/work/one"), "/work/one")
    XCTAssertEqual(app.readablePath(preferring: "/outside"), "/work/app")
    XCTAssertNil(repository([outside]).readablePath(preferring: "/outside"))
  }
}
