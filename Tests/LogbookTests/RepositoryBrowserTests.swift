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

private func branch(
  _ name: String, isRemote: Bool = false, head: String = "b", upstream: CheckoutStatus.Upstream? = nil, aheadOfDefault: Int? = nil,
  isMerged: Bool = false
) -> Branch {
  Branch(
    name: name, isRemote: isRemote, head: head, upstream: upstream, lastCommitSubject: "", aheadOfDefault: aheadOfDefault,
    isMerged: isMerged)
}

private extension Loader {
  /// What was read last, whatever it is about.
  var latest: Value? { value(for: subject) }
  var latestFailure: String? { failure(for: subject) }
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

  func testACommitShowsAFewOfItsNamesWithTheBranchesFirst() {
    let tags = ["v3", "v2", "v1"].map { Commit.Reference(kind: .tag, name: $0) }
    let remote = Commit.Reference(kind: .remoteBranch, name: "origin/main")
    let (shown, others) = commit("m", references: [tags[0], main, tags[1], tags[2], remote]).shownReferences
    XCTAssertEqual(shown, [main, remote, tags[0]])
    XCTAssertEqual(others, [tags[1], tags[2]])
    XCTAssertEqual(commit("m", references: [tags[0], main]).shownReferences.others, [])
  }

  func testUncommittedChangesComeFirstAndLeadToTheirCommit() {
    let app = repository([
      checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "f", changes: 4),
      checkout("/work/clean", branch: "clean", head: "f"), checkout("/work/unknown", branch: "unknown", head: "f", changes: nil),
      checkout("/work/older", branch: "older", head: "not-loaded", changes: 2),
    ])
    let table = HistoryTable(
      history: History(commits: [commit("f", ["m"]), commit("m", references: [main])], hasMore: true), of: .checkout(app.checkouts[0]),
      in: app)
    XCTAssertEqual(table.rows.map(\.id), ["uncommitted:/work/one", "f", "m"])
    guard case .uncommitted(let changed, let count) = table.rows[0], case .commit(_, let checkouts) = table.rows[1] else {
      return XCTFail("Unexpected rows")
    }
    XCTAssertEqual(changed.id, "/work/one")
    XCTAssertEqual(count, 4)
    XCTAssertEqual(checkouts.map(\.id), ["/work/one", "/work/clean", "/work/unknown"])
    XCTAssertEqual(table.graph.rows.map(\.lane), [1, 1, 0])
    XCTAssertTrue(table.hasMore)
    XCTAssertEqual(table.initialRow(for: .checkout(app.checkouts[1]))?.id, "uncommitted:/work/one")
    XCTAssertEqual(table.initialRow(for: .checkout(app.checkouts[0]))?.id, "m")
    XCTAssertNil(table.initialRow(for: .checkout(app.checkouts[4])), "Never the state of another checkout")
  }

  func testSaysThatACommitIsFurtherDownOnlyInAHistoryThatCouldHaveIt() {
    let app = repository([
      checkout("/work/app", branch: "main", head: "m"), checkout("/work/new", branch: "new", head: String(repeating: "0", count: 40)),
    ])
    let place = RepositoryPlace.checkout(app.checkouts[0])
    let missing = { (tips: [String], place: RepositoryPlace) in
      HistoryTable(history: History(commits: [commit("before")], tips: tips), of: place, in: app).missingCommit(of: place)
    }
    XCTAssertEqual(missing(app.historyTips, place), "The last commit of main is further down in the history.")
    XCTAssertNil(missing(["before", "refs/heads/main", "refs/remotes/origin/main"], place), "It was read before the commit was made")
    XCTAssertEqual(missing([], .checkout(app.checkouts[1])), "new has no commits yet.")
  }

  func testTheHistoryOfABranchHasNoUncommittedChanges() {
    let app = repository([checkout("/work/app", branch: "main", head: "m", changes: 2)])
    let side = RepositoryPlace.branch(branch("side", head: "s"))
    let table = HistoryTable(history: History(commits: [commit("s", ["m"]), commit("m", references: [main])]), of: side, in: app)
    XCTAssertEqual(table.rows.map(\.id), ["s", "m"])
    XCTAssertEqual(table.initialRow(for: side)?.id, "s")
    XCTAssertEqual(app.historyTips(of: side), ["s"])
  }

  func testTheDefaultBranchHasTheFirstLane() {
    let lanes: (_ references: [Commit.Reference], _ checkouts: [CheckoutEntry], _ defaultBranch: String?) -> [Int] = {
      HistoryTable(
        history: History(commits: [commit("f", ["b"]), commit("m", ["b"], references: $0), commit("b")]), of: .checkout($1[0]),
        in: repository($1, defaultBranch: $2)
      ).graph.rows.map(\.lane)
    }
    let feature = checkout("/work/app", branch: "feature", head: "f")
    XCTAssertEqual(lanes([main], [feature], "main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/main")], [feature], "main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/release/main")], [feature], "release/main"), [1, 0, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/not/main")], [feature], "main"), [0, 1, 0])
    XCTAssertEqual(lanes([.init(kind: .remoteBranch, name: "origin/\u{301}a")], [feature], "\u{301}a"), [1, 0, 0])
    let (composed, decomposed) = ("\u{E9}", "e\u{301}")
    XCTAssertEqual(lanes([.init(kind: .branch, name: decomposed)], [feature], decomposed), [1, 0, 0])
    for kind in [Commit.Reference.Kind.branch, .remoteBranch] {
      let prefix = kind == .branch ? "" : "origin/"
      XCTAssertEqual(
        lanes([.init(kind: kind, name: prefix + decomposed)], [feature], composed), [0, 1, 0], "Git has these as two branches")
    }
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
    let table = HistoryTable(history: History(commits: []), of: .checkout(empty.checkouts[0]), in: empty)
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
    XCTAssertEqual(loader.latest, 1)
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
    XCTAssertEqual(loader.latest, 1)
    release.signal()
    await again.value
    XCTAssertEqual(loader.latest, 2)

    let other = Task {
      await loader.load("b") {
        release.wait()
        return 3
      }
    }
    try await waitUntil { loader.subject == "b" }
    XCTAssertNil(loader.latest)
    // The first subject is read again before the second has an answer, which then comes too late.
    await loader.load("a") { 4 }
    release.signal()
    await other.value
    XCTAssertEqual(loader.subject, "a")
    XCTAssertEqual(loader.latest, 4)
  }

  func testAFailureReplacesTheValueAndTheNextValueReplacesTheFailure() async {
    let loader = Loader<String, Int>()
    await loader.load("a") { 1 }
    await loader.load("a") { throw Refused() }
    XCTAssertNil(loader.latest)
    XCTAssertEqual(loader.latestFailure, "Refused")
    XCTAssertEqual(loader.failure(for: "a"), "Refused")
    XCTAssertNil(loader.failure(for: "b"))
    await loader.load("a") { 2 }
    XCTAssertEqual(loader.value(for: "a"), 2)
    XCTAssertNil(loader.value(for: "b"), "It isn’t what was read")
    XCTAssertEqual(loader.latest, 2)
    XCTAssertNil(loader.latestFailure)
    await loader.load("a") { throw CancellationError() }
    XCTAssertEqual(loader.latest, 2)
    XCTAssertNil(loader.latestFailure)
    await loader.load("a") { throw Refused() }
    await loader.load("b") { throw CancellationError() }
    XCTAssertNil(loader.latestFailure)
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
    let browser = RepositoryBrowser(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    browser.show(work.id, of: app)
    await browser.loadHistory(of: .checkout(work), in: app, workspaces: model.workspaces)
    await browser.loadBranches(of: app, in: model.workspaces)
    let history = try XCTUnwrap(browser.history.latest)
    XCTAssertEqual(history.commits.map(\.id), [work.status.head])
    XCTAssertEqual(history.tips, app.historyTips)
    XCTAssertEqual(browser.branches.latest?.map(\.name).sorted(), ["main", "side", "work"])

    let source = ChangesBrowser.Source.commit(work.status.head, at: work.id)
    await browser.picked.load(source, in: model.workspaces)
    XCTAssertEqual(browser.picked.contents.latest?.commit?.id, work.status.head)
    await browser.picked.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.picked.difference.subject?.file.path, "README.md")

    for name in ["first", "second"] { try Data("new\n".utf8).write(to: URL(fileURLWithPath: work.id).appendingPathComponent(name)) }
    await browser.uncommitted.load(.workingTree(work.id), in: model.workspaces)
    XCTAssertEqual(browser.uncommitted.contents.latest?.files.map(\.path), ["first", "second"])
    XCTAssertNil(browser.uncommitted.contents.latest?.commit)
    browser.uncommitted.pickedFile = .init(path: "second")
    await browser.uncommitted.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.uncommitted.difference.subject?.file.path, "second")
    XCTAssertEqual(
      browser.uncommitted.difference.latest, .text([.init(heading: "", lines: [.init(kind: .added, text: "new", newNumber: 1)])]))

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

  func testShowsTheHistoryOfABranchAndWhatItChanged() async throws {
    let (model, root) = try await makeRepository()
    let app = root.appendingPathComponent("app")
    try runGit(["checkout", "-q", "side"], at: app)
    try Data("new\n".utf8).write(to: app.appendingPathComponent("first"))
    try runGit(["add", "first"], at: app)
    try runGit(["commit", "-q", "-m", "On the side"], at: app)
    try runGit(["checkout", "-q", "main"], at: app)
    await model.rescan()
    let repository = try XCTUnwrap(model.repositories.first)
    let browser = RepositoryBrowser(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    await browser.loadBranches(of: repository, in: model.workspaces)
    let side = try XCTUnwrap(browser.branches.latest?.first { $0.name == "side" })
    XCTAssertEqual(side.aheadOfDefault, 1)
    XCTAssertEqual(repository.place(of: side), .branch(side))

    await browser.loadHistory(of: repository.place(of: side), in: repository, workspaces: model.workspaces)
    XCTAssertEqual(browser.history.latest?.commits.map(\.subject), ["On the side", "Initial commit"])
    XCTAssertEqual(browser.history.subject?.place, side.id, "It must not stay on screen while the history of a checkout is read")
    let main = try XCTUnwrap(repository.main)
    await browser.loadHistory(of: .checkout(main), in: repository, workspaces: model.workspaces)
    XCTAssertEqual(browser.history.latest?.commits.map(\.subject), ["Initial commit"], "It is no part of what is checked out")

    await browser.compared.load(.comparison(side.head, with: "main", at: repository.path), in: model.workspaces)
    let contents = try XCTUnwrap(browser.compared.contents.latest)
    XCTAssertEqual(contents.comparison?.base, main.status.head)
    XCTAssertEqual(contents.comparison?.commits.map(\.id), [side.head])
    XCTAssertEqual(contents.files, [ChangedFile(path: "first", kind: .added, lines: .init(added: 1, removed: 0))])
    await browser.compared.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.compared.difference.latest, .text([.init(heading: "", lines: [.init(kind: .added, text: "new", newNumber: 1)])]))
  }

  func testACommitThatIsLookedForStaysWithItsRepository() async throws {
    let (model, _) = try await makeRepository()
    let repository = try XCTUnwrap(model.repositories.first)
    let browser = RepositoryBrowser(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    browser.show("/other", of: RepositoryEntry(workspaceID: "w", path: "/other"))
    browser.show(commit: "0123456")
    browser.show(repository.path, of: repository)
    await browser.loadHistory(of: .checkout(try XCTUnwrap(repository.main)), in: repository, workspaces: model.workspaces)
    XCTAssertEqual(browser.searchedText, "")
    browser.show(commit: "0123456")
    await browser.loadHistory(of: .checkout(try XCTUnwrap(repository.main)), in: repository, workspaces: model.workspaces)
    XCTAssertEqual(browser.searchedText, "0123456")
  }

  func testShowsWhatAStashHolds() async throws {
    let (model, root) = try await makeRepository()
    let app = root.appendingPathComponent("app")
    try Data("new\n".utf8).write(to: app.appendingPathComponent("first"))
    try runGit(["stash", "push", "-q", "--include-untracked"], at: app)
    let reader = RepositoryReader(runtime: fixtureRuntime)
    let stash = try XCTUnwrap(reader.stashes(at: app.path, in: model.workspaces).first)
    let browser = ChangesBrowser(reader: reader)
    await browser.load(.stash(stash, at: app.path), in: model.workspaces)
    XCTAssertEqual(browser.contents.latest?.files.map(\.path), ["first"])
    await browser.loadDifference(in: model.workspaces)
    XCTAssertEqual(browser.difference.latest, .text([.init(heading: "", lines: [.init(kind: .added, text: "new", newNumber: 1)])]))
  }

  func testABranchIsShownThroughItsCheckout() {
    let app = repository([checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "o", changes: 1)])
    XCTAssertEqual(app.place(of: branch("one")), .checkout(app.checkouts[1]))
    XCTAssertEqual(app.place(of: branch("one", isRemote: true)), .branch(branch("one", isRemote: true)))
  }

  func testOnlyWhatASquashStagedCanBeTakenOutAgain() {
    let file = ChangedFile(path: "a", kind: .modified, isStaged: true)
    for (kind, canToggle) in [(UnfinishedMerge.Kind.merge, false), (.cherryPick, false), (.revert, false), (.squash, true)] {
      let contents = ChangesBrowser.Contents(files: [file], unfinished: .init(kind: kind, source: nil, message: ""))
      XCTAssertEqual(contents.canToggle(file), canToggle, "\(kind)")
      XCTAssertEqual(contents.isMergedByGit, !canToggle, "\(kind)")
    }
  }

  func testAPlaceHasTheViewsThatFitIt() {
    let app = repository([checkout("/work/app", branch: "main", head: "m"), checkout("/work/one", branch: "one", head: "o")])
    let unnamed = repository([checkout("/work/app", branch: "main", head: "m")], defaultBranch: nil)
    let (main, worktree) = (RepositoryPlace.checkout(app.checkouts[0]), RepositoryPlace.checkout(app.checkouts[1]))
    for (entry, place, inOwnTab, sections) in [
      (app, main, false, [.changes, .history, .branches]), (app, worktree, false, [.changes, .history, .comparison]),
      (app, main, true, [.changes, .history, .comparison]), (app, worktree, true, [.changes, .history, .comparison]),
      (app, .branch(branch("two")), true, [.history, .comparison]), (unnamed, main, true, [.changes, .history]),
    ] as [(RepositoryEntry, RepositoryPlace, Bool, [RepositoryBrowser.Section])] {
      XCTAssertEqual(entry.sections(of: place, inOwnTab: inOwnTab, hasChecks: false), sections, "\(place.title) \(inOwnTab)")
    }
  }

  func testABranchSaysWhatIsLeftToDoWithIt() {
    let app = repository([checkout("/work/app", branch: "main", head: "m")])
    let badges = { (branch: Branch) in RepositoryBadge.badges(for: branch, in: app) }
    XCTAssertEqual(badges(branch("a", aheadOfDefault: 2)), [.ahead(2, of: "main")])
    XCTAssertEqual(badges(branch("a", aheadOfDefault: 0)), [])
    XCTAssertEqual(badges(branch("a", aheadOfDefault: 2, isMerged: true)), [.merged])
    XCTAssertEqual(
      badges(branch("a", upstream: .init(name: "origin/a", ahead: 1, behind: 3))), [.ahead(1, of: "origin/a"), .behind(3, of: "origin/a")])
    XCTAssertEqual(badges(branch("a", upstream: .init(name: "origin/main", behind: 3), aheadOfDefault: 1)), [.ahead(1, of: "main")])
  }

  func testAnotherRepositoryStartsOverAndAnotherCheckoutKeepsTheHistory() {
    let browser = RepositoryBrowser(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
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
