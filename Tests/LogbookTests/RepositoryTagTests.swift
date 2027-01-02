import Foundation
import XCTest

@testable import LogbookCore

/// `app` and `other` are two clones of the repository `server`.
final class RepositoryTagTests: XCTestCase {
  private var fixture: ReaderFixture!
  private var other: URL { fixture.root.appendingPathComponent("other") }
  private var server: URL { fixture.root.appendingPathComponent("server.git") }
  private var writer: RepositoryWriter { RepositoryWriter(runtime: fixtureRuntime) }
  private var workspaces: [WorkspaceRoot] { [fixture.workspace] }

  override func setUpWithError() throws {
    fixture = try ReaderFixture()
    try runGit(["clone", "--quiet", "--bare", fixture.repository.path, server.path], at: fixture.root)
    try runGit(["clone", "--quiet", server.path, other.path], at: fixture.root)
    for (name, value) in [("user.name", "Other"), ("user.email", "other@example.com"), ("commit.gpgsign", "false")] {
      try runGit(["config", name, value], at: other)
    }
    try git("remote", "add", "origin", server.path)
    try git("fetch", "--quiet")
    try git("branch", "--quiet", "--set-upstream-to=origin/main")
  }
  override func tearDown() { fixture.remove() }

  @discardableResult private func git(_ arguments: String..., at repository: URL? = nil) throws -> String {
    String(decoding: try fixtureGit(arguments, at: repository ?? fixture.repository), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
  /// Somebody else’s commit with a tag, on the server and on no branch of it.
  @discardableResult private func theirs(_ tag: String, _ message: String = "Theirs") throws -> String {
    try git("commit", "--quiet", "--allow-empty", "-m", "\(message) for \(tag)", at: other)
    try git("tag", "--force", tag, at: other)
    try git("push", "--quiet", "--force", "origin", "refs/tags/" + tag, at: other)
    return try git("rev-parse", tag, at: other)
  }
  private func onServer() throws -> Set<String> { Set(try git("tag", at: server).split(separator: "\n").map(String.init)) }

  private func fetch(with writer: RepositoryWriter? = nil) throws {
    try (writer ?? self.writer).fetch(at: fixture.repository.path, in: workspaces)
  }
  private func list(at path: String? = nil) throws -> TagList {
    try fixture.reader.tags(at: path ?? fixture.repository.path, in: workspaces)
  }
  private func tag(_ name: String) throws -> Tag { try XCTUnwrap(try list().tags.first { $0.name == name }, name) }
  private func differences() throws -> [String: Tag.Difference] {
    Dictionary(uniqueKeysWithValues: try list().tags.compactMap { tag in tag.difference.map { (tag.name, $0) } })
  }
  private func create(_ name: String, message: String = "", on commit: String? = nil) throws -> UndoableChange {
    try writer.createTag(name, message: message, on: commit ?? fixture.hash("HEAD"), at: fixture.repository.path, in: workspaces)
  }
  private func push(_ tag: Tag, to remote: String = "origin") throws {
    try writer.push(tag.reference, to: remote, at: fixture.repository.path, in: workspaces)
  }
  private func undo(_ change: UndoableChange) throws { try writer.undo(change, at: fixture.repository.path, in: workspaces) }

  // MARK: Fetching

  func testFetchingGetsEveryTagThatIsMissing() throws {
    let apart = try theirs("apart")
    try git("tag", "--annotate", "--message", "For everybody", "v1", at: other)
    try git("push", "--quiet", "origin", "v1", at: other)
    try fetch()
    XCTAssertEqual(try tag("apart").commit, apart, "It is on no branch")
    XCTAssertEqual(try tag("v1").subject, "For everybody")
    XCTAssertEqual(try differences(), [:])
    XCTAssertEqual(try list().remote, "origin")
    XCTAssertEqual(try list().checkedAt, fixtureRuntime.now())
  }

  func testPullingGetsThemAsWell() throws {
    try theirs("apart")
    XCTAssertEqual(try writer.pull(at: fixture.repository.path, in: workspaces), .upToDate)
    XCTAssertNil(try tag("apart").difference)
  }

  func testATagThatIsHereStaysWhateverBecomesOfItThere() throws {
    let first = try theirs("nightly")
    try theirs("old")
    try fetch()
    try git("tag", "own")
    XCTAssertEqual(try differences(), ["own": .onlyHere])

    let second = try theirs("nightly")
    try git("push", "--quiet", "origin", ":refs/tags/old", at: other)
    try fetch()
    XCTAssertEqual(try differences(), ["own": .onlyHere, "nightly": .moved(to: second), "old": .deleted])
    XCTAssertEqual(try tag("nightly").commit, first)

    let comparison = try fixture.reader.compare(tag("nightly"), with: second, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(comparison.here?.id, first)
    XCTAssertEqual(comparison.there?.subject, "Theirs for nightly", "Fetching also got what it is now")
    XCTAssertEqual(comparison.there?.id, second)
    try fetch()
    XCTAssertEqual(try differences()["old"], .deleted, "One more fetch doesn’t make it forget that")
  }

  func testNothingIsSaidBeforeTheFirstFetch() throws {
    try git("tag", "own")
    XCTAssertEqual(try differences(), [:])
    XCTAssertNil(try list().checkedAt)
    try push(tag("own"))
    try git("tag", "--force", "own", try fixture.commit("Later"))
    try git("tag", "second")
    XCTAssertEqual(try Set(differences().keys), ["own"], "Only what was pushed is known")
  }

  func testWorktreesShareWhatIsKnown() throws {
    try git("tag", "own")
    let worktree = fixture.root.appendingPathComponent("worktree").path
    try git("worktree", "add", "--quiet", "-b", "work", worktree)
    try writer.fetch(at: worktree, in: workspaces)
    XCTAssertEqual(try differences(), ["own": .onlyHere])
    XCTAssertEqual(try list(at: worktree).tags.first?.difference, .onlyHere)
  }

  func testAnotherRemoteStartsAnew() throws {
    try theirs("old")
    try fetch()
    let empty = fixture.root.appendingPathComponent("empty.git")
    try runGit(["init", "--quiet", "--bare", empty.path], at: fixture.root)
    try git("remote", "set-url", "origin", empty.path)
    XCTAssertEqual(try differences(), [:])
    try fetch()
    XCTAssertEqual(try differences(), ["old": .onlyHere], "This one never had it")
  }

  func testARepositoryWithoutARemoteHasNothingToCompare() throws {
    try git("tag", "own")
    try git("remote", "remove", "origin")
    try fetch()
    XCTAssertEqual(try list(), TagList(tags: [try tag("own")]))
    XCTAssertNil(try tag("own").difference)
  }

  func testARepositoryThatWantsNoTagsGetsNone() throws {
    try theirs("apart")
    try git("config", "remote.origin.tagOpt", "--no-tags")
    try fetch()
    XCTAssertEqual(try list().tags, [])
    XCTAssertNil(try list().checkedAt)
  }

  func testTagsThatWereNeverPushedOutliveASettingThatDeletesThem() throws {
    try git("tag", "own")
    try theirs("apart")
    let writer = try fixture.writer(configuration: "[fetch]\n\tprune = true\n\tpruneTags = true\n")
    try fetch(with: writer)
    XCTAssertEqual(try differences(), ["own": .onlyHere])
    XCTAssertEqual(try Set(list().tags.map(\.name)), ["own", "apart"])
    _ = try writer.pull(at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try Set(list().tags.map(\.name)), ["own", "apart"])
  }

  func testATagWithoutRoomDoesNotKeepTheOthersAway() throws {
    try git("tag", "release")
    try theirs("release/1")
    try theirs("v1")
    try fetch()
    XCTAssertEqual(try Set(list().tags.map(\.name)), ["release", "v1"])
  }

  func testAShallowCloneStaysShallow() throws {
    try theirs("old")
    try git("push", "--quiet", "origin", "HEAD:main", at: other)
    try git("commit", "--quiet", "--allow-empty", "-m", "Newest", at: other)
    try git("push", "--quiet", "origin", "HEAD:main", at: other)
    let shallow = fixture.root.appendingPathComponent("shallow")
    try runGit(["clone", "--quiet", "--depth=1", "file://" + server.path, shallow.path], at: fixture.root)
    try git("tag", "own", at: shallow)
    try writer.fetch(at: shallow.path, in: workspaces)
    XCTAssertEqual(try git("rev-list", "--count", "HEAD", at: shallow), "1")
    XCTAssertEqual(try list(at: shallow.path).tags.map(\.name), ["own"])
    XCTAssertEqual(try list(at: shallow.path).tags.first?.difference, .onlyHere)
  }

  func testAServerThatCanNotBeReachedIsNamed() throws {
    try fetch()
    let writer = writer.answering { $0.first == "ls-remote" ? 128 : nil }
    assertRefuses("told to fail", try fetch(with: writer))
  }

  // MARK: Pushing

  func testATagIsPushedByItself() throws {
    try fetch()
    try git("tag", "--annotate", "--message", "Mine", "own")
    try git("tag", "--annotate", "--message", "Also mine", "second")
    try fetch()
    let writer = try fixture.writer(configuration: "[push]\n\tfollowTags = true\n")
    try writer.push(tag("own").reference, to: "origin", at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try onServer(), ["own"])
    XCTAssertEqual(try differences(), ["second": .onlyHere])
    XCTAssertEqual(try git("rev-parse", "own", at: server), try tag("own").object)
  }

  func testATagThatTheRemoteHasOtherwiseIsNotReplacedThere() throws {
    let theirs = try theirs("v1")
    try git("tag", "v1")
    assertRefuses("origin has another v1 already", try push(tag("v1")))
    XCTAssertEqual(try git("rev-parse", "v1", at: server), theirs)
  }

  func testOnlyTheTagThatTheUserSawIsPushedDeletedOrReplaced() throws {
    try git("tag", "own")
    let seen = try tag("own")
    try git("tag", "--force", "own", try fixture.commit("Later"))
    let path = fixture.repository.path
    assertRefuses("own has changed in the meantime", try push(seen))
    assertRefuses("own has changed in the meantime", _ = try writer.delete(seen.reference, at: path, in: workspaces))
    assertRefuses("own has changed in the meantime", _ = try writer.replace(seen.reference, with: seen.object, at: path, in: workspaces))
    XCTAssertEqual(try onServer(), [])
  }

  func testAPushThatFailsSaysWhy() throws {
    try git("tag", "own")
    assertRefuses(
      "told to fail",
      try writer.answering { $0.first == "push" ? 1 : nil }.push(
        tag("own").reference, to: "origin", at: fixture.repository.path, in: workspaces))
  }

  func testATagOnAnotherRemoteSaysNothingAboutTheMainOne() throws {
    let second = fixture.root.appendingPathComponent("second.git")
    try runGit(["init", "--quiet", "--bare", second.path], at: fixture.root)
    try git("remote", "add", "backup", second.path)
    try git("tag", "own")
    try fetch()
    try push(tag("own"), to: "backup")
    XCTAssertEqual(try git("tag", at: second), "own")
    XCTAssertEqual(try differences(), ["own": .onlyHere])
  }

  func testPushingABranchNamesTheTagsThatItLeavesHere() throws {
    try git("tag", "before")
    try fetch()
    let commit = try fixture.commit("Second")
    try git("tag", "--annotate", "--message", "Mine", "own", commit)
    try fixture.commit("Third")
    let writer = try fixture.writer(configuration: "[push]\n\tfollowTags = true\n")
    let pushed = try writer.push("main", at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(pushed, PushOutcome(remote: "origin", commits: 2, tagsOnlyHere: [try tag("own").reference]))
    XCTAssertEqual(try onServer(), [], "It is only pushed when it is asked for")
    XCTAssertEqual(try git("rev-parse", "main", at: server), try fixture.hash("HEAD"))

    try git("switch", "--quiet", "-c", "work")
    try git("tag", "work", try fixture.commit("Fourth"))
    let published = try writer.push("work", publishing: true, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(published, PushOutcome(remote: "origin", commits: 1, tagsOnlyHere: [try tag("work").reference]))
  }

  // MARK: Changing

  func testATagIsMadeWithAndWithoutAMessage() throws {
    let commit = try fixture.hash("HEAD")
    let writer = try fixture.writer(configuration: "[user]\n\tname = Me\n\temail = me@example.com\n[tag]\n\tgpgSign = true\n")
    _ = try writer.createTag("plain", message: "", on: commit, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try tag("plain").object, commit, "It isn’t signed, for which it would need a message")
    try fixture.commit("Later")
    let change = try create("v1", message: "First line\n\n# Not a comment", on: commit)
    XCTAssertEqual(change.createdTag, try tag("v1").reference)
    XCTAssertEqual(try tag("v1").commit, commit)
    XCTAssertEqual(try git("for-each-ref", "--format=%(contents)", "refs/tags/v1"), "First line\n\n# Not a comment")

    try undo(change)
    XCTAssertEqual(try list().tags.map(\.name), ["plain"])
    assertRefuses("v1 has changed since", try undo(change))
  }

  func testATagThatCanNotBeMadeSaysWhy() throws {
    for name in ["-f", "a b", "a..b", ""] { assertRefuses("can’t be the name of a tag", _ = try create(name)) }
    try git("tag", "own")
    assertRefuses("already exists", _ = try create("own"))
    assertRefuses("isn’t a commit", _ = try create("new", on: "main"))
  }

  func testAPushedTagIsNotTakenBack() throws {
    let change = try create("own")
    try push(tag("own"))
    assertRefuses("own is on origin already", try undo(change))
    XCTAssertEqual(try list().tags.map(\.name), ["own"])
  }

  func testACommitThatIsOnTheRemoteThroughATagStays() throws {
    try fixture.write("one\n", to: "a.txt")
    try git("add", "--all")
    let change = try XCTUnwrap(try writer.commit("Second", on: "main", at: fixture.repository.path, in: workspaces))
    _ = try create("own")
    try push(tag("own"))
    assertRefuses("on a remote already", try undo(change))
    assertRefuses(
      "on a remote already",
      _ = try writer.commit("Other", amending: fixture.hash("HEAD"), on: "main", at: fixture.repository.path, in: workspaces))
    try git("branch", "base", "HEAD~1")
    try git("switch", "--quiet", "base")
    try fixture.commit("Base")
    try git("switch", "--quiet", "main")
    assertRefuses(
      "on a remote already",
      _ = try writer.merge(.init(name: "base"), into: "main", by: .rebase, at: fixture.repository.path, in: workspaces))
  }

  func testDeletingHereCanBeUndone() throws {
    let commit = try theirs("old")
    try fetch()
    try git("push", "--quiet", "origin", ":refs/tags/old", at: other)
    try fetch()
    let change = try writer.delete(tag("old").reference, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try list().tags, [])
    XCTAssertNil(change.createdTag)
    try undo(change)
    XCTAssertEqual(try tag("old").commit, commit)
    XCTAssertEqual(try tag("old").difference, .deleted)
    try push(tag("old"))
    XCTAssertEqual(try onServer(), ["old"])
    XCTAssertEqual(try differences(), [:])
  }

  func testTakingOverTheTagOfTheRemoteCanBeUndone() throws {
    let first = try theirs("nightly")
    try fetch()
    let second = try theirs("nightly")
    try fetch()
    let change = try writer.replace(tag("nightly").reference, with: second, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try tag("nightly").commit, second)
    XCTAssertEqual(try differences(), [:])
    try undo(change)
    XCTAssertEqual(try tag("nightly").commit, first)
    XCTAssertEqual(try differences(), ["nightly": .moved(to: second)])
  }

  func testWhatTheRemoteHasIsFetchedOnceMoreWhenGitClearedItAway() throws {
    try theirs("nightly")
    try fetch()
    let second = try theirs("nightly")
    try fetch()
    try git("prune", "--expire=now")
    XCTAssertNil(try fixture.reader.compare(tag("nightly"), with: second, at: fixture.repository.path, in: workspaces).there)
    _ = try writer.replace(tag("nightly").reference, with: second, at: fixture.repository.path, in: workspaces)
    XCTAssertEqual(try tag("nightly").commit, second)
  }

  func testATagThatMovedOnceMoreIsNotTakenOver() throws {
    let first = try theirs("nightly")
    try fetch()
    let second = try theirs("nightly")
    try fetch()
    try git("prune", "--expire=now")
    // Otherwise the commit before would come along.
    try git("reset", "--quiet", "--hard", "HEAD~1", at: other)
    try theirs("nightly", "Another")
    assertRefuses(
      "was moved again on the remote",
      _ = try writer.replace(tag("nightly").reference, with: second, at: fixture.repository.path, in: workspaces))
    XCTAssertEqual(try tag("nightly").commit, first)
  }

  func testWhatCanNotBeReadCountsAsNeverFetched() throws {
    try git("tag", "own")
    try fetch()
    try Data("{".utf8).write(to: fixture.repository.appendingPathComponent(".git/logbook-tags.json"))
    XCTAssertEqual(try differences(), [:])
    try fetch()
    XCTAssertEqual(try differences(), ["own": .onlyHere])
  }
}
