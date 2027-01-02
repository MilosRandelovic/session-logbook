import Foundation
import XCTest

@testable import LogbookCore

/// A workspace folder with repositories in it, scanned the way the app does.
private struct StatusFixture {
  let root: URL
  var listed: [String] = []

  init() throws { root = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryStatus"))) }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func folder(_ name: String) -> URL { root.appendingPathComponent(name) }

  /// A repository whose `main` follows a remote that is a folder next to the workspace’s repositories.
  mutating func addRepository(_ name: String) throws -> URL {
    let remote = folder(name + "-remote.git")
    let repository = folder(name)
    try initializeRepository(at: repository)
    try runGit(["clone", "--bare", repository.path, remote.path], at: root)
    try runGit(["remote", "add", "origin", remote.path], at: repository)
    try runGit(["fetch", "origin"], at: repository)
    try runGit(["remote", "set-head", "origin", "main"], at: repository)
    try runGit(["branch", "--set-upstream-to=origin/main", "main"], at: repository)
    listed.append(name)
    return repository
  }

  func addWorktree(_ name: String, branch: String, to repository: URL, from start: String = "main", follows: Bool = false) throws -> URL {
    try runGit(["worktree", "add", follows ? "--track" : "--no-track", "-b", branch, folder(name).path, start], at: repository)
    return folder(name)
  }

  func commit(_ message: String, in checkout: URL) throws { try runGit(["commit", "--allow-empty", "-m", message], at: checkout) }

  func scan(_ discovery: GitDiscovery = GitDiscovery(runtime: fixtureRuntime)) -> DiscoveryScan<DiscoveredWork> {
    let workspace = WorkspaceRoot(
      id: "workspace", path: root.path, name: "personal", addedAt: fixtureRuntime.now(), repositories: listed.map { folder($0).path })
    return discovery.waitForScan(in: [workspace])
  }

  func status(_ discovery: GitDiscovery = GitDiscovery(runtime: fixtureRuntime)) throws -> RepositoryStatus {
    try XCTUnwrap(scan(discovery).repositories.first)
  }
}

/// How many repositories were being read at the same time.
private final class RepositoryOverlap: @unchecked Sendable {
  private let lock = NSLock()
  private var reading: [String: Int] = [:]
  private var mostAtOnce = 0
  var most: Int { lock.withLock { mostAtOnce } }

  func enter(_ repository: String) {
    lock.withLock {
      reading[repository, default: 0] += 1
      mostAtOnce = max(mostAtOnce, reading.values.count { $0 > 0 })
    }
  }

  func leave(_ repository: String) { lock.withLock { reading[repository, default: 0] -= 1 } }
}

final class RepositoryStatusTests: XCTestCase {
  func testACleanRepositoryHasAStatusAlthoughItHasNoWorkToShow() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let scan = fixture.scan()
    XCTAssertEqual(scan.items, [])
    XCTAssertEqual(scan.diagnostics, [])
    let status = try XCTUnwrap(scan.repositories.first)
    XCTAssertEqual(scan.repositories.count, 1)
    XCTAssertEqual(status.workspaceID, "workspace")
    XCTAssertEqual(status.path, repository.path)
    XCTAssertEqual(status.name, "app")
    XCTAssertEqual(status.condition, .read)
    XCTAssertEqual(status.defaultBranch, "main")
    XCTAssertEqual(status.remotes, ["origin"])
    XCTAssertEqual(status.remoteAddress, fixture.folder("app-remote.git").path)
    XCTAssertEqual(status.worktrees, [])
    let checkout = try XCTUnwrap(status.mainCheckout)
    XCTAssertEqual(checkout.branch, "main")
    XCTAssertEqual(checkout.location, .inWorkspace)
    XCTAssertEqual(checkout.upstream, .init(name: "origin/main"))
    XCTAssertEqual(checkout.changes, .init(count: 0))
    XCTAssertNil(checkout.aheadOfDefault)
    XCTAssertFalse(checkout.isMerged)
    XCTAssertTrue(checkout.hasCommits)
    XCTAssertEqual(checkout.lastCommitSubject, "Initial commit")
    XCTAssertNotNil(checkout.lastCommitAt)
  }

  func testCountsCommitsOnEachSideOfTheUpstream() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    for name in ["one", "two", "three"] { try fixture.commit(name, in: repository) }
    try runGit(["push", "origin", "main"], at: repository)
    try runGit(["reset", "--hard", "HEAD~3"], at: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.upstream, .init(name: "origin/main", ahead: 0, behind: 3))
    try fixture.commit("local", in: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.upstream, .init(name: "origin/main", ahead: 1, behind: 3))
    try runGit(["reset", "--hard", "origin/main"], at: repository)
    try fixture.commit("later", in: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.upstream, .init(name: "origin/main", ahead: 1, behind: 0))
    try runGit(["update-ref", "-d", "refs/remotes/origin/main"], at: repository)
    try runGit(["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"], at: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.upstream, .init(name: "origin/main", isGone: true))
  }

  func testCountsChangesAsGitListsThemAndConflictsAmongThem() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let readme = repository.appendingPathComponent("README.md")
    try Data("other\n".utf8).write(to: repository.appendingPathComponent("moves.txt"))
    try runGit(["add", "moves.txt"], at: repository)
    try fixture.commit("Add a file", in: repository)
    try runGit(["checkout", "-b", "side"], at: repository)
    try Data("side\n".utf8).write(to: readme)
    try runGit(["commit", "-am", "side"], at: repository)
    try runGit(["checkout", "main"], at: repository)
    try Data("main\n".utf8).write(to: readme)
    try runGit(["commit", "-am", "main"], at: repository)
    // A rename is two paths in one entry, and an untracked folder is one entry however many files it holds.
    try runGit(["mv", "moves.txt", "moved.txt"], at: repository)
    let folder = repository.appendingPathComponent("new")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for name in ["a", "b"] { try Data().write(to: folder.appendingPathComponent(name)) }
    XCTAssertEqual(try fixture.status().mainCheckout?.changes, .init(count: 2))
    try runGit(["commit", "-m", "Move a file"], at: repository)
    XCTAssertThrowsError(try runGit(["merge", "side"], at: repository), "The two changes to the same line must conflict")
    XCTAssertEqual(try fixture.status().mainCheckout?.changes, .init(count: 2, conflictCount: 1))
  }

  func testNamesTheUncommittedFileThatWasWrittenLast() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    XCTAssertNil(try fixture.status().checkouts[0].latestChange)
    let written = fixtureRuntime.now().addingTimeInterval(-3_600)
    for (name, age) in [("a", 60.0), ("b", 0), ("c", 120)] {
      let file = repository.appendingPathComponent(name)
      try Data(name.utf8).write(to: file)
      try FileManager.default.setAttributes([.modificationDate: written.addingTimeInterval(-age)], ofItemAtPath: file.path)
    }
    XCTAssertEqual(try fixture.status().checkouts[0].latestChange, .init(path: "b", modifiedAt: written))
  }

  func testWorktreesFollowTheListedCheckoutAndCountWhatTheDefaultBranchLacks() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let later = try fixture.addWorktree("b-later", branch: "feature/later", to: repository)
    let earlier = try fixture.addWorktree("a-earlier", branch: "feature/earlier", to: repository)
    let following = try fixture.addWorktree("c-following", branch: "feature/following", to: repository, from: "origin/main", follows: true)
    for name in ["one", "two"] { try fixture.commit(name, in: later) }
    try fixture.commit("one", in: following)
    try Data("changed\n".utf8).write(to: earlier.appendingPathComponent("README.md"))
    let status = try fixture.status()
    XCTAssertEqual(status.checkouts.map(\.path), [repository.path, earlier.path, later.path, following.path])
    XCTAssertEqual(status.mainCheckout?.path, repository.path)
    XCTAssertEqual(status.worktrees.map(\.branch), ["feature/earlier", "feature/later", "feature/following"])
    XCTAssertEqual(status.worktrees.map(\.changes?.count), [1, 0, 0])
    XCTAssertEqual(status.worktrees.map(\.aheadOfDefault), [0, 2, 1])
    XCTAssertEqual(status.worktrees.map(\.upstream), [nil, nil, nil], "A branch that follows the default branch isn’t published")
    XCTAssertEqual(status.worktrees.map(\.isMerged), [false, false, false])
    XCTAssertEqual(status.worktrees.map(\.lastCommitSubject), ["Initial commit", "two", "one"])
  }

  func testReadsARepositoryWithoutTheDefaultBranchOfItsRemote() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    try runGit(["checkout", "-b", "feature"], at: repository)
    try fixture.commit("work", in: repository)
    try runGit(["push", "--set-upstream", "origin", "feature"], at: repository)
    try runGit(["branch", "-D", "main"], at: repository)
    let scan = fixture.scan()
    XCTAssertEqual(scan.diagnostics, [])
    XCTAssertEqual(scan.repositories.first?.defaultBranch, "main")
    XCTAssertEqual(scan.repositories.first?.mainCheckout?.isMerged, false)
    try runGit(["push", "origin", "feature:main"], at: repository)
    try runGit(["fetch", "origin"], at: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.isMerged, true)
  }

  func testOnlyABranchThatHadItsOwnCommitsIsMerged() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let committed = try fixture.addWorktree("committed", branch: "committed", to: repository)
    _ = try fixture.addWorktree("fresh", branch: "fresh", to: repository)
    _ = try fixture.addWorktree("fresh-following", branch: "fresh-following", to: repository, from: "origin/main", follows: true)
    let unfinished = try fixture.addWorktree("unfinished", branch: "unfinished", to: repository)
    try fixture.commit("work", in: committed)
    try fixture.commit("unfinished work", in: unfinished)
    try runGit(["merge", "--no-ff", "-m", "Merge", "committed"], at: repository)
    // Work fetched from the remote leaves no commit in this branch’s own history here.
    try runGit(["push", "origin", "committed:published"], at: repository)
    try runGit(["fetch", "origin"], at: repository)
    try runGit(["worktree", "add", "--track", "-b", "published", fixture.folder("published").path, "origin/published"], at: repository)
    let status = try fixture.status()
    let merged = Dictionary(uniqueKeysWithValues: status.worktrees.map { ($0.branch ?? "", $0.isMerged) })
    XCTAssertEqual(merged, ["committed": true, "fresh": false, "fresh-following": false, "published": true, "unfinished": false])
    XCTAssertEqual(status.mainCheckout?.isMerged, false, "The default branch isn’t merged into itself")
  }

  func testAMergeOnTheRemoteCountsBeforeTheDefaultBranchIsPulled() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let worktree = try fixture.addWorktree("done", branch: "done", to: repository)
    try fixture.commit("work", in: worktree)
    XCTAssertEqual(try fixture.status().worktrees.first?.isMerged, false)
    try runGit(["push", "origin", "done:main"], at: repository)
    let status = try fixture.status()
    XCTAssertEqual(status.mainCheckout?.upstream?.behind, 1)
    XCTAssertEqual(status.worktrees.first?.isMerged, true)
    XCTAssertEqual(status.worktrees.first?.aheadOfDefault, 0)
  }

  func testABranchWithoutACheckoutIsNoWorkOnceItIsMergedOnTheRemote() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    for name in ["done", "open"] {
      try runGit(["checkout", "-q", "-b", name, "main"], at: repository)
      try fixture.commit(name, in: repository)
    }
    try runGit(["checkout", "-q", "main"], at: repository)
    XCTAssertEqual(fixture.scan().items.map(\.branch), ["done", "open"])
    try runGit(["push", "origin", "done:main"], at: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.upstream?.behind, 1)
    XCTAssertEqual(fixture.scan().items.map(\.branch), ["open"])
  }

  func testFindsTheDefaultBranchWhenTheRemoteNamesNoneOrOneThatIsGone() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let worktree = try fixture.addWorktree("done", branch: "done", to: repository)
    try fixture.commit("work", in: worktree)
    try runGit(["push", "origin", "done:main"], at: repository)
    let head = "refs/remotes/origin/HEAD"
    for name in ["done", "gone", nil] {
      try runGit(["symbolic-ref"] + (name.map { [head, "refs/remotes/origin/" + $0] } ?? ["--delete", head]), at: repository)
      let scan = fixture.scan()
      XCTAssertEqual(scan.diagnostics, [], name ?? "none")
      XCTAssertEqual(scan.repositories.first?.defaultBranch, "main", name ?? "none")
      XCTAssertEqual(scan.repositories.first?.worktrees.first?.isMerged, true, "The remote’s copy of main has the work")
    }

    // Here the branch has the name that the remote gave up, and there is no branch for the new one.
    try runGit(["branch", "-m", "main", "master"], at: repository)
    try runGit(["symbolic-ref", head, "refs/remotes/origin/master"], at: repository)
    XCTAssertEqual(try fixture.status().defaultBranch, "main")
    // Nothing on the remote has a usual name, so the name it gave is the best there is.
    try runGit(["update-ref", "-d", "refs/remotes/origin/main"], at: repository)
    try runGit(["symbolic-ref", head, "refs/remotes/origin/done"], at: repository)
    XCTAssertEqual(try fixture.status().defaultBranch, "done")
  }

  func testAFileThatIsForgottenOrRenamedIsOneChangeLikeInItsList() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let reader = RepositoryReader(runtime: fixtureRuntime)
    let listed = {
      let workspace = WorkspaceRoot(id: "workspace", path: fixture.root.path, name: "personal", addedAt: fixtureRuntime.now())
      return Set(try reader.changes(at: repository.path, in: [workspace]).map(\.path)).count
    }
    try runGit(["config", "diff.renames", "false"], at: repository)
    try runGit(["rm", "--cached", "README.md"], at: repository)
    XCTAssertEqual(try fixture.status().checkouts.first?.changes?.count, 1)
    XCTAssertEqual(try listed(), 1)
    try runGit(["reset", "-q"], at: repository)
    try runGit(["mv", "README.md", "READ.md"], at: repository)
    XCTAssertEqual(try fixture.status().checkouts.first?.changes?.count, 1)
    XCTAssertEqual(try listed(), 1)
  }

  func testFilesThatTheUserIgnoresEverywhereAreNoChange() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let home = fixture.root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data("[include]\n  path = more\n".utf8).write(to: home.appendingPathComponent(".gitconfig"))
    try Data("[core]\n  excludesFile = ~/ignored everywhere\n".utf8).write(to: home.appendingPathComponent("more"))
    try Data("*.log\n".utf8).write(to: home.appendingPathComponent("ignored everywhere"))
    try Data("*.tmp\n".utf8).write(to: home.appendingPathComponent("ignored here"))
    for name in ["a.log", "a.tmp", "folder/b.log", "folder/b.tmp"] {
      let file = repository.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("text\n".utf8).write(to: file)
    }
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
      environment: fixtureRuntime.environment.merging([
        "HOME": home.path, "GIT_CONFIG_GLOBAL": home.appendingPathComponent(".gitconfig").path,
      ]) { $1 })
    let reader = RepositoryReader(runtime: runtime)
    let workspace = WorkspaceRoot(id: "workspace", path: fixture.root.path, name: "personal", addedAt: fixtureRuntime.now())
    let folder = ChangedFile(path: "folder/", kind: .untracked)
    let count = { try fixture.status(GitDiscovery(runtime: runtime)).checkouts.first?.changes?.count }

    XCTAssertEqual(try reader.changes(at: repository.path, in: [workspace]).map(\.path), ["a.tmp", "folder/"])
    XCTAssertEqual(try reader.difference(of: folder, at: repository.path, in: [workspace]), .folder(["folder/b.tmp"]))
    XCTAssertEqual(try count(), 2)

    // What the user ignores can’t be told from what is new while nobody can read which list it is.
    try Data("[core\n".utf8).write(to: home.appendingPathComponent("more"))
    assertRefuses("Your Git configuration couldn’t be read: ", try reader.changes(at: repository.path, in: [workspace]))
    XCTAssertNil(try count())
    try Data("[core]\n  excludesFile = ~/ignored everywhere\n".utf8).write(to: home.appendingPathComponent("more"))

    // A repository can have a list of its own in place of the user’s.
    try runGit(["config", "core.excludesFile", home.appendingPathComponent("ignored here").path], at: repository)
    XCTAssertEqual(try reader.changes(at: repository.path, in: [workspace]).map(\.path), ["a.log", "folder/"])
    XCTAssertEqual(try reader.difference(of: folder, at: repository.path, in: [workspace]), .folder(["folder/b.log"]))
    XCTAssertEqual(try count(), 2)
  }

  func testABrokenRepositoryIsNotReadAsTheOneAroundIt() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    try initializeRepository(at: fixture.root)
    let repository = try fixture.addRepository("app")
    try FileManager.default.removeItem(at: repository.appendingPathComponent(".git/HEAD"))
    XCTAssertEqual(try fixture.status().condition, .unreadable)
  }

  func testTheScanStartsNoProgramOfTheRepository() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let started = fixture.folder("started")
    try runGit(["config", "core.fsmonitor", "touch '\(started.path)'; false"], at: repository)
    XCTAssertEqual(try fixture.status().mainCheckout?.changes?.count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: started.path))
    try runGit(["status"], at: repository)
    XCTAssertTrue(FileManager.default.fileExists(atPath: started.path), "Git itself does start it")
  }

  func testACommitInAnotherEncodingHidesNoBranch() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let message = fixture.root.appendingPathComponent("message")
    try (Data("Caf".utf8) + Data([0xE9, 0x0A])).write(to: message)
    try runGit(["checkout", "-q", "-b", "old"], at: repository)
    try runGit(["-c", "i18n.commitEncoding=ISO-8859-1", "commit", "-q", "--allow-empty", "-F", message.path], at: repository)
    try runGit(["checkout", "-q", "main"], at: repository)
    let scan = fixture.scan()
    XCTAssertEqual(scan.diagnostics, [])
    XCTAssertEqual(scan.items.map(\.branch), ["old"])
    XCTAssertEqual(scan.repositories.first?.checkouts.first?.upstream?.name, "origin/main")

    // A name that can’t be read exactly would be another branch.
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      guard query.arguments.first == "for-each-ref", query.arguments.last == "refs/heads" else { return output }
      let unreadable = Data("refs/heads/caf".utf8) + Data([0xE9]) + Data("\t\t\t0\tWork\n".utf8)
      return SubprocessOutput(status: 0, standardOutput: output.standardOutput + unreadable, standardError: Data())
    }
    let unread = fixture.scan(discovery)
    XCTAssertEqual(unread.items.map(\.branch), [])
    XCTAssertEqual(
      unread.diagnostics.map { $0.contains("Git for-each-ref returned unreadable output in ") }, [true], "\(unread.diagnostics)")
  }

  func testWithoutARemoteTheLocalDefaultBranchIsWhatCounts() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = fixture.folder("local")
    try initializeRepository(at: repository)
    fixture.listed = ["local"]
    let worktree = try fixture.addWorktree("work", branch: "work", to: repository)
    try fixture.commit("work", in: worktree)
    var status = try fixture.status()
    XCTAssertEqual(status.remotes, [])
    XCTAssertNil(status.remoteAddress)
    XCTAssertEqual(status.worktrees.first?.aheadOfDefault, 1)
    try runGit(["merge", "--ff-only", "work"], at: repository)
    status = try fixture.status()
    XCTAssertEqual(status.worktrees.first?.isMerged, true)
  }

  func testShowsCheckoutsWithoutABranchOrACommit() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let empty = fixture.folder("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try runGit(["init", "-b", "main"], at: empty)
    let detached = try fixture.addRepository("detached")
    try runGit(["checkout", "--detach"], at: detached)
    try Data("changed\n".utf8).write(to: detached.appendingPathComponent("README.md"))
    fixture.listed = ["empty", "detached"]
    let scan = fixture.scan()
    XCTAssertEqual(scan.repositories.map(\.name), ["empty", "detached"])
    let unborn = try XCTUnwrap(scan.repositories[0].mainCheckout)
    XCTAssertEqual(unborn.branch, "main")
    XCTAssertFalse(unborn.hasCommits)
    XCTAssertNil(unborn.lastCommitSubject)
    let other = try XCTUnwrap(scan.repositories[1].mainCheckout)
    XCTAssertNil(other.branch)
    XCTAssertTrue(other.hasCommits)
    XCTAssertEqual(other.changes, .init(count: 1))
    XCTAssertNil(other.upstream)
  }

  func testAWorktreeThatCannotBeLookedAtSaysWhy() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let outside = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryStatusOutside")))
    defer { try? FileManager.default.removeItem(at: outside) }
    let elsewhere = outside.appendingPathComponent("elsewhere")
    try runGit(["worktree", "add", "-b", "elsewhere", elsewhere.path], at: repository)
    try Data("changed\n".utf8).write(to: elsewhere.appendingPathComponent("README.md"))
    let deleted = try fixture.addWorktree("deleted", branch: "deleted", to: repository)
    try FileManager.default.removeItem(at: deleted)
    let worktrees = try fixture.status().worktrees
    let byBranch = Dictionary(uniqueKeysWithValues: worktrees.map { ($0.branch ?? "", $0) })
    XCTAssertEqual(byBranch["elsewhere"]?.location, .outsideWorkspaces)
    XCTAssertEqual(byBranch["elsewhere"]?.path, elsewhere.path)
    XCTAssertNil(byBranch["elsewhere"]?.changes, "A folder outside the workspaces must not be read")
    XCTAssertEqual(byBranch["deleted"]?.location, .unreachable)
    XCTAssertNil(byBranch["deleted"]?.changes)
  }

  func testEveryListedRepositoryHasAStatusWhateverIsWrongWithIt() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    _ = try fixture.addRepository("good")
    let target = try fixture.addRepository("target")
    try FileManager.default.createDirectory(at: fixture.folder("folder"), withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: fixture.folder("linked"), withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
      at: fixture.folder("linked").appendingPathComponent(".git"), withDestinationURL: target.appendingPathComponent(".git"))
    try Data().write(to: fixture.folder("file"))
    try FileManager.default.createDirectory(at: fixture.folder("broken").appendingPathComponent(".git"), withIntermediateDirectories: true)
    fixture.listed = ["missing", "good", "folder", "linked", "file", "broken"]
    let repositories = fixture.scan().repositories
    XCTAssertEqual(repositories.map(\.name), fixture.listed, "The order is the configuration’s")
    XCTAssertEqual(repositories.map(\.condition), [.absent, .read, .unreadable, .unreadable, .unreadable, .unreadable])
    XCTAssertEqual(repositories.filter { $0.condition != .read }.flatMap(\.checkouts), [])
  }

  func testACheckoutThatCanNoLongerBeProvenKeepsItsBranchButNotItsChanges() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let worktree = try fixture.addWorktree("work", branch: "work", to: repository)
    for checkout in [repository, worktree] { try Data("changed\n".utf8).write(to: checkout.appendingPathComponent("README.md")) }
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    // The list of remotes is the last thing read from a repository before its checkouts are proven again.
    discovery.capture = { query in
      if query.arguments == RemoteAddress.listingArguments { try runGit(["checkout", "-b", "moved-on"], at: worktree) }
      return try capture(query)
    }
    let status = try fixture.status(discovery)
    XCTAssertEqual(status.condition, .read)
    XCTAssertEqual(status.mainCheckout?.changes, .init(count: 1), "The other checkout is still proven")
    XCTAssertEqual(status.worktrees.map(\.branch), ["work"])
    XCTAssertEqual(status.worktrees.map(\.changes), [nil])
  }

  func testACheckoutReplacedAfterTheLastQueryKeepsItsBranchButNotItsChanges() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let worktree = try fixture.addWorktree("work", branch: "work", to: repository)
    let last = try fixture.addRepository("last")
    try Data("changed\n".utf8).write(to: worktree.appendingPathComponent("README.md"))
    // Each checkout’s branch is asked for when it is opened and in the two rounds that prove it again.
    let rounds = LockedValues<Bool>()
    let moved = fixture.folder("moved")
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    let capture = discovery.capture
    discovery.capture = { query in
      let output = try capture(query)
      if macOSRootAlias(query.directory.url.path) == last.path && query.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
        rounds.append(true)
        if rounds.values.count == 3 { try FileManager.default.moveItem(at: worktree, to: moved) }
      }
      return output
    }
    let status = try fixture.status(discovery)
    XCTAssertEqual(rounds.values.count, 3)
    XCTAssertEqual(status.condition, .read)
    XCTAssertEqual(status.mainCheckout?.changes, .init(count: 0))
    XCTAssertEqual(status.worktrees.map(\.branch), ["work"])
    XCTAssertEqual(status.worktrees.map(\.changes), [nil])
  }

  func testARepositoryReplacedDuringTheScanSaysNothingAboutItself() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let next = try fixture.addRepository("next")
    let moved = fixture.folder("moved")
    // While it is being read, while the next one is, and in the two rounds that prove every checkout again.
    let branch = ["symbolic-ref", "--quiet", "HEAD"]
    for (reading, arguments, time) in [
      (repository, RemoteAddress.listingArguments, 1), (next, RemoteAddress.listingArguments, 1), (next, branch, 2), (next, branch, 3),
    ] {
      let moment = "\(reading.lastPathComponent) \(arguments) \(time)"
      let times = LockedValues<Bool>()
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if macOSRootAlias(query.directory.url.path) == reading.path && query.arguments == arguments {
          times.append(true)
          if times.values.count == time {
            try FileManager.default.moveItem(at: repository, to: moved)
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
          }
        }
        return output
      }
      let repositories = fixture.scan(discovery).repositories
      XCTAssertEqual(repositories.map(\.condition), [.unreadable, .read], moment)
      XCTAssertEqual(repositories.first?.checkouts, [], moment)
      XCTAssertNil(repositories.first?.defaultBranch, moment)
      try FileManager.default.removeItem(at: repository)
      try FileManager.default.moveItem(at: moved, to: repository)
    }
  }

  func testReadsAFewRepositoriesAtATimeInTheConfiguredOrder() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    for name in ["one", "two", "three", "four"] {
      let repository = try fixture.addRepository(name)
      try runGit(["checkout", "-b", "work-" + name], at: repository)
      try fixture.commit(name, in: repository)
      // Something to report for each of them.
      try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/heads/main"], at: repository)
    }
    let alone = fixture.scan()
    XCTAssertEqual(alone.repositories.map(\.path), fixture.listed.map { fixture.folder($0).path })
    XCTAssertEqual(alone.issues.count, 4, "The remote’s default branch can’t be told in any of the four")

    let overlap = RepositoryOverlap()
    let others = DispatchSemaphore(value: 0)
    var discovery = GitDiscovery(runtime: fixtureRuntime, concurrentRepositories: 2)
    let capture = discovery.capture
    discovery.capture = { query in
      let repository = query.directory.url.lastPathComponent
      overlap.enter(repository)
      defer { overlap.leave(repository) }
      // The first repository is held back until the last one is being read, so it is the last to finish.
      if query.arguments == RemoteAddress.listingArguments {
        if repository == "one" { XCTAssertEqual(others.wait(timeout: .now() + 30), .success, "Only one repository was read at a time") }
        if repository == "four" { others.signal() }
      }
      return try capture(query)
    }
    let together = fixture.scan(discovery)
    XCTAssertEqual(overlap.most, 2)
    XCTAssertEqual(together.repositories, alone.repositories)
    XCTAssertEqual(together.items, alone.items)
    XCTAssertEqual(together.issues, alone.issues)
  }

  func testACancelledScanReadsNoFurtherRepository() async throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    for name in ["one", "two", "three"] { _ = try fixture.addRepository(name) }
    let (root, listed) = (fixture.root, fixture.listed.map { fixture.folder($0).path })
    let opened = LockedValues<String>()
    let (isOpen, isCancelled) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.directoryOpened = {
      opened.append($0.lastPathComponent)
      isOpen.signal()
      isCancelled.wait()
    }
    let scan = Task { [discovery] in
      await discovery.scan(in: [
        WorkspaceRoot(id: "workspace", path: root.path, name: "personal", addedAt: fixtureRuntime.now(), repositories: listed)
      ])
    }
    try await waitUntil { isOpen.wait(timeout: .now()) == .success }
    scan.cancel()
    // One for each, so that a scan that does open more of them still ends.
    for _ in listed { isCancelled.signal() }
    _ = await scan.value
    XCTAssertEqual(opened.values, ["one"])
  }

  func testLeavesHalfOfTheProcessorsToEverythingElse() {
    let counts = [1, 2, 3, 8, 16, 64].map(GitDiscovery.concurrentRepositories)
    XCTAssertEqual(counts, [1, 1, 1, 4, 8, 8])
  }

  func testShowsTheDefaultBranchCheckedOutWhereItCannotBeRead() throws {
    var fixture = try StatusFixture()
    defer { fixture.remove() }
    let repository = try fixture.addRepository("app")
    let outside = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryStatusOutside")))
    defer { try? FileManager.default.removeItem(at: outside) }
    try runGit(["checkout", "-b", "feature"], at: repository)
    try runGit(["worktree", "add", outside.appendingPathComponent("main").path, "main"], at: repository)
    let worktrees = try fixture.status().worktrees
    XCTAssertEqual(worktrees.map(\.branch), ["main"])
    XCTAssertEqual(worktrees.map(\.location), [.outsideWorkspaces])
  }

  func testResolvesOnlyGrantedPathsAndKeepsTheListedSpelling() {
    let reader = CheckoutStatusReader(
      listedPath: "/work/App", defaultBranch: nil, integratedBranches: [], canonicalPath: { $0.lowercased() }, git: { _ in nil })
    let path: (_ path: String, _ authorization: WorkspacePathAuthorization) -> String = { path, authorization in
      let worktree = WorktreeRecord(path: path, head: String(repeating: "a", count: 40), branch: nil, isBare: false)
      return reader.status(of: worktree, authorization: authorization, branch: nil, changes: nil).path
    }
    XCTAssertEqual(path("/work/app", .inside), "/work/App", "The disk’s own spelling can differ from the configuration’s")
    XCTAssertEqual(path("/work/Other", .inside), "/work/other")
    XCTAssertEqual(path("/else/Where", .noMatchingGrant), "/else/Where")
    XCTAssertEqual(path("/work/Gone", .unresolved), "/work/Gone")
  }

  func testAsksGitNoMoreThanACheckoutNeeds() throws {
    let queries = LockedValues<[String]>()
    let reader = CheckoutStatusReader(
      listedPath: "/work/app", defaultBranch: DefaultBranch(name: "main", isOnRemote: true), integratedBranches: [Data("main".utf8)],
      canonicalPath: { $0 },
      git: {
        queries.append($0)
        return nil
      })
    let record: (_ name: String, _ upstream: String?) -> BranchRecord = {
      BranchRecord(name: $0, following: $1 ?? "", tracking: "", timestamp: nil, subject: "")
    }
    let worktree = WorktreeRecord(path: "/work/app", head: String(repeating: "a", count: 40), branch: "main", isBare: false)
    _ = reader.status(of: worktree, authorization: .inside, branch: record("main", nil), changes: nil)
    _ = reader.status(of: worktree, authorization: .inside, branch: record("feature", "refs/remotes/origin/feature"), changes: nil)
    _ = reader.status(of: worktree, authorization: .inside, branch: nil, changes: nil)
    XCTAssertEqual(queries.values, [])
    for upstream in ["refs/heads/main", "refs/remotes/origin/main", "refs/heads/team/feature"] {
      let following = reader.status(of: worktree, authorization: .inside, branch: record("feature", upstream), changes: nil)
      XCTAssertNil(following.upstream, upstream)
    }
    XCTAssertEqual(queries.values.count, 3)
    XCTAssertEqual(
      reader.status(of: worktree, authorization: .inside, branch: record("main", "refs/remotes/origin/main"), changes: nil).upstream?.name,
      "origin/main")
    queries.removeAll()
    let status = reader.status(of: worktree, authorization: .inside, branch: record("feature", nil), changes: nil)
    XCTAssertEqual(queries.values, [["rev-list", "--count", "refs/remotes/origin/main..refs/heads/feature"]])
    XCTAssertNil(status.aheadOfDefault, "A count Git couldn’t give is unknown, not zero")
  }
}
