import Foundation
import XCTest

@testable import LogbookCore

extension RepositoryWriter {
  /// Git doesn’t run for the arguments that `status` has an answer for.
  func answering(_ status: @escaping @Sendable (_ arguments: [String]) -> Int32?) -> RepositoryWriter {
    var writer = self
    writer.capture = { [capture] command in
      guard let status = status(command.arguments) else { return try capture(command) }
      return SubprocessOutput(status: status, standardOutput: Data(), standardError: Data("told to fail".utf8))
    }
    return writer
  }
}

struct ReaderFixture {
  /// As for a user who has this in their own configuration.
  func writer(configuration: String) throws -> RepositoryWriter {
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data(configuration.utf8).write(to: home.appendingPathComponent(".gitconfig"))
    var environment = fixtureRuntime.environment
    environment["GIT_CONFIG_GLOBAL"] = nil
    environment["HOME"] = home.path
    return RepositoryWriter(
      runtime: LogbookRuntime(
        now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
        environment: environment))
  }

  let root: URL
  let repository: URL
  let workspace: WorkspaceRoot
  let reader = RepositoryReader(runtime: fixtureRuntime)

  init() throws {
    root = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryReader")))
    repository = root.appendingPathComponent("app")
    try initializeRepository(at: repository)
    workspace = WorkspaceRoot(id: "workspace", path: root.path, name: "personal", addedAt: fixtureRuntime.now())
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func write(_ text: String, to name: String) throws { try write(Data(text.utf8), to: name) }

  func write(_ data: Data, to name: String) throws {
    let file = repository.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
  }

  @discardableResult func commit(_ message: String, at date: String = "2026-12-21T10:51:00Z") throws -> String {
    try runGit(["add", "--all"], at: repository)
    try fixtureGit(["commit", "--allow-empty", "-m", message], at: repository, options: FixtureGitOptions(commitDate: date))
    return try hash("HEAD")
  }

  func hash(_ reference: String) throws -> String { GitOutput.line(from: try fixtureGit(["rev-parse", reference], at: repository)) ?? "" }

  func history(_ tips: [String] = ["HEAD"], limit: Int = 50) throws -> History {
    try reader.history(of: repository.path, in: [workspace], tips: tips, limit: limit)
  }

  func details(_ commit: String) throws -> CommitDetails { try reader.details(of: commit, at: repository.path, in: [workspace]) }

  func difference(_ path: String, from previousPath: String? = nil, in commit: String) throws -> FileDifference {
    let file = ChangedFile(path: path, previousPath: previousPath, kind: .modified)
    return try reader.difference(of: file, fromCommit: commit, at: repository.path, in: [workspace])
  }

  func changes() throws -> [ChangedFile] { try reader.changes(at: repository.path, in: [workspace]) }

  func difference(of file: ChangedFile) throws -> FileDifference { try reader.difference(of: file, at: repository.path, in: [workspace]) }
}

func numbered(_ difference: FileDifference) -> [String] {
  guard case .text(let hunks) = difference else { return ["\(difference)"] }
  return hunks.flatMap(\.lines).map { line in
    let mark = [.context: " ", .added: "+", .removed: "-"][line.kind] ?? "?"
    return "\(line.oldNumber.map(String.init) ?? ".") \(line.newNumber.map(String.init) ?? ".") \(mark)\(line.text)"
  }
}

final class RepositoryReaderTests: XCTestCase {
  func testHistoryHasEachCommitWithItsParentsAndReferences() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let first = try fixture.hash("HEAD")
    try runGit(["checkout", "-b", "side"], at: fixture.repository)
    let side = try fixture.commit("Side\n\nA body", at: "2026-12-21T09:00:00Z")
    try runGit(["checkout", "main"], at: fixture.repository)
    let main = try fixture.commit("Main, with a comma", at: "2026-12-21T10:00:00Z")
    try runGit(["tag", "v1"], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/main", main], at: fixture.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"], at: fixture.repository)
    try runGit(["merge", "--no-ff", "-m", "Merge side", "side"], at: fixture.repository)
    let merge = try fixture.hash("HEAD")

    let history = try fixture.history()
    XCTAssertEqual(history.commits.map(\.id), [merge, main, side, first])
    XCTAssertEqual(history.commits.map(\.parents), [[main, side], [first], [first], []])
    XCTAssertEqual(history.commits.map(\.subject), ["Merge side", "Main, with a comma", "Side", "Initial commit"])
    XCTAssertEqual(
      history.commits.map(\.references),
      [
        [.init(kind: .branch, name: "main")], [.init(kind: .tag, name: "v1"), .init(kind: .remoteBranch, name: "origin/main")],
        [.init(kind: .branch, name: "side")], [],
      ])
    XCTAssertEqual(history.commits[1].author, "Logbook Tests")
    XCTAssertEqual(history.commits[1].authoredAt, ISO8601DateFormatter().date(from: "2026-12-21T10:00:00Z"))
    XCTAssertFalse(history.hasMore)
  }

  func testHistorySaysWhenThereIsMoreAndLeavesOutTipsThatAreGone() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.commit("two")
    try fixture.commit("three")
    let gone = String(repeating: "1", count: 40)
    XCTAssertEqual(try fixture.history(limit: 2).commits.map(\.subject), ["three", "two"])
    XCTAssertTrue(try fixture.history(limit: 2).hasMore)
    XCTAssertFalse(try fixture.history(limit: 3).hasMore)
    XCTAssertEqual(try fixture.history(["HEAD", gone, "refs/heads/none"]).commits.count, 3)
    XCTAssertEqual(try fixture.history([]), History(commits: []))
    XCTAssertEqual(try fixture.history(["HEAD~1"]).commits.map(\.subject), ["two", "Initial commit"])
  }

  func testACommitInAnotherEncodingDoesNotHideTheOthers() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let tree = try fixture.hash("HEAD^{tree}")
    let parent = try fixture.hash("HEAD")
    let object = fixture.root.appendingPathComponent("object")
    let header = "tree \(tree)\nparent \(parent)\nauthor A <a@example.com> 1000 +0000\ncommitter A <a@example.com> 1000 +0000\n\nCaf"
    try (Data(header.utf8) + Data([0xe9, 0x0a])).write(to: object)
    let written = try fixtureGit(["hash-object", "-t", "commit", "-w", object.path], at: fixture.repository)
    let commit = try XCTUnwrap(GitOutput.line(from: written))
    XCTAssertEqual(try fixture.history([commit]).commits.map(\.subject), ["Caf\u{FFFD}", "Initial commit"])
    XCTAssertEqual(try fixture.details(commit).message, "Caf\u{FFFD}")
    try runGit(["branch", "old", commit], at: fixture.repository)
    let branches = try fixture.reader.branches(at: fixture.repository.path, in: [fixture.workspace])
    XCTAssertEqual(branches.map(\.name), ["main", "old"])
    XCTAssertEqual(branches.map(\.lastCommitSubject), ["Initial commit", "Caf\u{FFFD}"])
  }

  func testDetailsListEveryKindOfChangeInACommit() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let numbers = (1...30).map { "\($0)\n" }.joined()
    try fixture.write(numbers, to: "old name.txt")
    try fixture.write("gone\n", to: "gone.txt")
    try fixture.write(Data([0, 1, 2]), to: "image")
    try fixture.commit("Before")
    try runGit(["mv", "old name.txt", "new name.txt"], at: fixture.repository)
    try fixture.write(numbers + "31\n", to: "new name.txt")
    try runGit(["rm", "gone.txt"], at: fixture.repository)
    try fixture.write(Data([0, 1, 3]), to: "image")
    try fixture.write("changed\n", to: "README.md")
    try fixture.write("a\nb\n", to: "folder/Ünï code.txt")
    let commit = try fixture.commit("Change things\n\nFirst paragraph.\n\nSecond paragraph.")

    let details = try fixture.details(commit)
    XCTAssertEqual(details.id, commit)
    XCTAssertEqual(details.message, "Change things\n\nFirst paragraph.\n\nSecond paragraph.")
    XCTAssertEqual(details.author, "Logbook Tests")
    XCTAssertEqual(details.authorEmail, "tests@logbook.local")
    XCTAssertEqual(details.authoredAt, ISO8601DateFormatter().date(from: "2026-12-21T10:51:00Z"))
    XCTAssertEqual(
      details.files,
      [
        ChangedFile(path: "README.md", kind: .modified, lines: .init(added: 1, removed: 1)),
        ChangedFile(path: "folder/Ünï code.txt", kind: .added, lines: .init(added: 2, removed: 0)),
        ChangedFile(path: "gone.txt", kind: .deleted, lines: .init(added: 0, removed: 1)), ChangedFile(path: "image", kind: .modified),
        ChangedFile(path: "new name.txt", previousPath: "old name.txt", kind: .renamed, lines: .init(added: 1, removed: 0)),
      ])
  }

  func testDetailsOfTheFirstAnEmptyAndAMergeCommit() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let first = try fixture.hash("HEAD")
    XCTAssertEqual(try fixture.details(first).files, [ChangedFile(path: "README.md", kind: .added, lines: .init(added: 1, removed: 0))])
    XCTAssertEqual(numbered(try fixture.difference("README.md", in: first)), [". 1 +initial"])
    XCTAssertEqual(try fixture.details(fixture.commit("Empty")).files, [])
    try runGit(["checkout", "-b", "side"], at: fixture.repository)
    try fixture.write("side\n", to: "side.txt")
    try fixture.commit("Side")
    try runGit(["checkout", "main"], at: fixture.repository)
    try fixture.write("main\n", to: "main.txt")
    try fixture.commit("Main")
    try runGit(["merge", "--no-ff", "-m", "Merge side", "side"], at: fixture.repository)
    let merge = try fixture.hash("HEAD")
    XCTAssertEqual(try fixture.details(merge).files.map(\.path), ["side.txt"], "A merge shows what it brought into the branch")
    XCTAssertEqual(numbered(try fixture.difference("side.txt", in: merge)), [". 1 +side"])
  }

  func testDifferencesNumberTheLinesOnBothSides() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let source = (1...20).map { $0 == 1 ? "func first() {\n" : "  line \($0)\r\n" }.joined()
    try fixture.write(source, to: "a.swift")
    try fixture.commit("Before")
    try fixture.write(
      source.replacingOccurrences(of: "  line 9\r\n", with: "-- nine\r\n++ and a half\r\n").replacingOccurrences(
        of: "  line 20\r\n", with: ""), to: "a.swift")
    let commit = try fixture.commit("After")
    let difference = try fixture.difference("a.swift", in: commit)
    guard case .text(let hunks) = difference else { return XCTFail("\(difference)") }
    XCTAssertEqual(hunks.map(\.heading), ["func first() {", "func first() {"])
    XCTAssertEqual(
      numbered(difference),
      [
        "6 6    line 6\r", "7 7    line 7\r", "8 8    line 8\r", "9 . -  line 9\r", ". 9 +-- nine\r", ". 10 +++ and a half\r",
        "10 11    line 10\r", "11 12    line 11\r", "12 13    line 12\r", "17 18    line 17\r", "18 19    line 18\r", "19 20    line 19\r",
        "20 . -  line 20\r",
      ])
  }

  func testDifferencesOfARenamedABinaryAndAHugeFile() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write((1...9).map { "\($0)\n" }.joined(), to: "before.txt")
    try fixture.write(Data([0, 1]), to: "image")
    try fixture.commit("Before")
    try runGit(["mv", "before.txt", "after.txt"], at: fixture.repository)
    try fixture.write((1...10).map { "\($0)\n" }.joined(), to: "after.txt")
    try fixture.write(Data([0, 2]), to: "image")
    try fixture.write(String(repeating: "a long line of text\n", count: 250_000), to: "huge.txt")
    let commit = try fixture.commit("After")
    XCTAssertEqual(
      numbered(try fixture.difference("after.txt", from: "before.txt", in: commit)), ["7 7  7", "8 8  8", "9 9  9", ". 10 +10"])
    XCTAssertEqual(try fixture.difference("image", in: commit), .binary)
    XCTAssertEqual(try fixture.difference("huge.txt", in: commit), .tooLarge)
  }

  func testAFileWithoutALastLineBreakAndOneThatOnlyChangesItsMode() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write("one\ntwo", to: "a.txt")
    try fixture.write("script\n", to: "run.sh")
    try fixture.commit("Before")
    try fixture.write("one\nthree", to: "a.txt")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: fixture.repository.appendingPathComponent("run.sh").path)
    let commit = try fixture.commit("After")
    XCTAssertEqual(numbered(try fixture.difference("a.txt", in: commit)), ["1 1  one", "2 . -two", ". 2 +three"])
    XCTAssertEqual(try fixture.difference("run.sh", in: commit), .text([]))
  }

  func testChangesKeepWhatIsStagedApart() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    // To Git, `:!both` as a pattern means every file but `both`.
    for name in [":!both", "both", "deleted", "renamed", "staged"] { try fixture.write("1\n2\n3\n4\n\(name)\n", to: name) }
    try fixture.commit("Before")
    try fixture.write("1\n2\n3\n4\nstaged\nmore\n", to: "staged")
    try fixture.write("0\n1\n2\n3\n4\nboth\n", to: "both")
    try fixture.write("new\n", to: "added")
    try fixture.write("new\n", to: "added then deleted")
    try runGit(["mv", "renamed", "moved"], at: fixture.repository)
    try runGit(["add", "--all"], at: fixture.repository)
    try fixture.write("0\n1\n2\n3\n4\nboth\nlater\n", to: "both")
    for name in ["deleted", "added then deleted"] {
      try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent(name))
    }
    try fixture.write("1\n2\n3\n4\nchanged\n", to: ":!both")
    try fixture.write("x\n", to: "-")
    try fixture.write("x\n", to: "folder/one")
    try fixture.write("x\n", to: "folder/two")

    let changes = try fixture.changes()
    XCTAssertEqual(
      changes,
      [
        ChangedFile(path: "added", kind: .added, isStaged: true), ChangedFile(path: "added then deleted", kind: .added, isStaged: true),
        ChangedFile(path: "both", kind: .modified, isStaged: true),
        ChangedFile(path: "moved", previousPath: "renamed", kind: .renamed, isStaged: true),
        ChangedFile(path: "staged", kind: .modified, isStaged: true), ChangedFile(path: ":!both", kind: .modified),
        ChangedFile(path: "added then deleted", kind: .deleted), ChangedFile(path: "both", kind: .modified),
        ChangedFile(path: "deleted", kind: .deleted), ChangedFile(path: "-", kind: .untracked),
        ChangedFile(path: "folder/", kind: .untracked),
      ])
    let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
    let difference: (_ path: String, _ isStaged: Bool) throws -> FileDifference = {
      try fixture.difference(of: XCTUnwrap(byID[.init(path: $0, isStaged: $1)]))
    }
    XCTAssertEqual(numbered(try difference("both", true)), [". 1 +0", "1 2  1", "2 3  2", "3 4  3"])
    XCTAssertEqual(numbered(try difference("both", false)), ["4 4  3", "5 5  4", "6 6  both", ". 7 +later"])
    XCTAssertEqual(numbered(try difference("deleted", false)).count, 5)
    XCTAssertEqual(numbered(try difference("added then deleted", true)), [". 1 +new"])
    XCTAssertEqual(numbered(try difference("added then deleted", false)), ["1 . -new"])
    XCTAssertEqual(try difference("moved", true), .text([]), "Only its name changed")
    XCTAssertEqual(numbered(try difference("-", false)), [". 1 +x"], "Git reads standard input for a file called only “-”")
    XCTAssertEqual(numbered(try difference(":!both", false)), ["2 2  2", "3 3  3", "4 4  4", "5 . -:!both", ". 5 +changed"])
    XCTAssertEqual(try difference("folder/", false), .folder(["folder/one", "folder/two"]))
  }

  func testAnUntrackedLinkShowsWhereItLeadsAndNothingOfWhatIsThere() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let outside = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryReaderOutside")))
    defer { try? FileManager.default.removeItem(at: outside) }
    // Git looks for a file of this name in a folder that it compares with nothing.
    let secret = outside.appendingPathComponent("null")
    try Data("secret\n".utf8).write(to: secret)
    try fixture.write("kept\n", to: "folder/kept")
    try fixture.commit("Before")
    for (name, target) in [("folder/to a file", secret), ("to a folder", outside)] {
      try FileManager.default.createSymbolicLink(at: fixture.repository.appendingPathComponent(name), withDestinationURL: target)
    }
    let changes = try fixture.changes()
    XCTAssertEqual(changes.map(\.path), ["folder/to a file", "to a folder"])
    XCTAssertEqual(try changes.map { numbered(try fixture.difference(of: $0)) }, [[". 1 +\(secret.path)"], [". 1 +\(outside.path)"]])
    XCTAssertThrowsError(try fixture.difference(of: ChangedFile(path: "to a folder/null", kind: .untracked)), "A link on the way") {
      XCTAssertEqual(($0 as? POSIXError)?.code, .ENOTDIR, "\($0)")
    }
  }

  func testAnUntrackedFileThatCannotBeReadSaysWhy() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write("closed\n", to: "closed")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.repository.appendingPathComponent("closed").path)
    for (name, reason) in [("closed", "Permission denied"), ("gone", "Could not access './gone'")] {
      XCTAssertThrowsError(try fixture.difference(of: ChangedFile(path: name, kind: .untracked)), name) {
        XCTAssertTrue($0.localizedDescription.contains(reason), "\($0)")
      }
    }
  }

  func testAFileThatGitWasToldToForgetIsGoneAndNew() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try runGit(["rm", "-q", "--cached", "README.md"], at: fixture.repository)
    XCTAssertEqual(
      try fixture.changes(),
      [ChangedFile(path: "README.md", kind: .deleted, isStaged: true), ChangedFile(path: "README.md", kind: .untracked)])
  }

  func testReadingAFileThatWasOnlyTouchedLeavesTheIndexAsItWas() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: fixture.repository.appendingPathComponent("README.md").path)
    let index = fixture.repository.appendingPathComponent(".git/index")
    let before = try Data(contentsOf: index)
    XCTAssertEqual(try fixture.changes(), [])
    XCTAssertEqual(try fixture.difference(of: ChangedFile(path: "README.md", kind: .modified)), .gone)
    XCTAssertEqual(try Data(contentsOf: index), before)
  }

  func testAConflictedFileShowsItsMarkers() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try runGit(["checkout", "-b", "side"], at: fixture.repository)
    try fixture.write("side\n", to: "README.md")
    try fixture.commit("Side")
    try runGit(["checkout", "main"], at: fixture.repository)
    try fixture.write("main\n", to: "README.md")
    try fixture.commit("Main")
    XCTAssertThrowsError(try runGit(["merge", "side"], at: fixture.repository))
    let changes = try fixture.changes()
    XCTAssertEqual(changes, [ChangedFile(path: "README.md", kind: .conflicted)])
    XCTAssertEqual(
      numbered(try fixture.difference(of: changes[0])),
      [". 1 +<<<<<<< HEAD", "1 2  main", ". 3 +=======", ". 4 +side", ". 5 +>>>>>>> side"])
  }

  func testChangesInARepositoryWithoutCommits() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try runGit(["checkout", "--orphan", "new"], at: fixture.repository)
    try fixture.write("other\n", to: "other.txt")
    let changes = try fixture.changes()
    XCTAssertEqual(changes.map(\.path), ["README.md", "other.txt"])
    XCTAssertEqual(numbered(try fixture.difference(of: changes[0])), [". 1 +initial"])
  }

  func testBranchesComeFromHereAndFromRemotes() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let first = try fixture.hash("HEAD")
    let second = try fixture.commit("Second")
    try runGit(["remote", "add", "origin", fixture.root.appendingPathComponent("none").path], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/main", first], at: fixture.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"], at: fixture.repository)
    try runGit(["branch", "--set-upstream-to=origin/main", "main"], at: fixture.repository)
    try runGit(["branch", "feature/one", first], at: fixture.repository)
    let branches = try fixture.reader.branches(at: fixture.repository.path, in: [fixture.workspace])
    XCTAssertEqual(branches.map(\.id), ["local:feature/one", "local:main", "remote:origin/main"])
    XCTAssertEqual(branches.map(\.head), [first, second, first])
    XCTAssertEqual(branches.map(\.upstream), [nil, .init(name: "origin/main", ahead: 1), nil])
    XCTAssertEqual(branches.map(\.lastCommitSubject), ["Initial commit", "Second", "Initial commit"])
    XCTAssertEqual(branches[1].lastCommitAt, ISO8601DateFormatter().date(from: "2026-12-21T10:51:00Z"))
  }

  func testLocalBranchesSayHowTheyCompareWithTheDefaultBranch() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let at = fixture.repository
    let commit: (_ branch: String, _ start: String) throws -> Void = { branch, start in
      try runGit(["checkout", "-q", "-b", branch, start], at: at)
      try fixture.commit("Work on \(branch)")
    }
    let first = try fixture.hash("main")
    try commit("merged", "main")
    try commit("merged-remotely", "main")
    try commit("ahead", "main")
    try fixture.commit("More")
    try commit("published", "main")
    // Here the default branch has one of them, and on the remote the other one.
    try runGit(["checkout", "-q", "main"], at: at)
    try runGit(["merge", "-q", "--no-ff", "-m", "Merge", "merged-remotely"], at: at)
    try runGit(["remote", "add", "origin", fixture.root.appendingPathComponent("none").path], at: at)
    try runGit(["update-ref", "refs/remotes/origin/main", "main"], at: at)
    try runGit(["update-ref", "refs/remotes/origin/published", first], at: at)
    try runGit(["branch", "-q", "--set-upstream-to=origin/published", "published"], at: at)
    try runGit(["reset", "-q", "--hard", first], at: at)
    try runGit(["merge", "-q", "--no-ff", "-m", "Merge", "merged"], at: at)
    try runGit(["branch", "fresh", "main"], at: at)
    let read: (_ reader: RepositoryReader, _ name: String?) throws -> [String] = { reader, name in
      try reader.branches(at: at.path, in: [fixture.workspace], defaultBranch: name).filter { !$0.isRemote }.map {
        "\($0.name) \($0.aheadOfDefault.map(String.init) ?? "-")\($0.isMerged ? " merged" : "")"
      }
    }
    XCTAssertEqual(
      try read(fixture.reader, "main"), ["ahead 2", "fresh 2", "main -", "merged 1 merged", "merged-remotely 0 merged", "published -"])
    let uncompared = ["ahead -", "fresh -", "main -", "merged -", "merged-remotely -", "published -"]
    XCTAssertEqual(try read(fixture.reader, nil), uncompared)
    XCTAssertEqual(try read(fixture.reader, "gone"), uncompared)
    var older = fixture.reader
    let capture = older.capture
    older.capture = { query in
      guard query.arguments.contains(where: { $0.contains("ahead-behind") }) else { return try capture(query) }
      return try capture(GitDiscoveryQuery(directory: query.directory, arguments: ["for-each-ref", "--format=%(unknown)"]))
    }
    XCTAssertEqual(try read(older, "main"), uncompared)
    var forgetful = fixture.reader
    forgetful.capture = { query in
      guard query.arguments.first == "reflog" else { return try capture(query) }
      return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("fatal: bad reflog".utf8))
    }
    XCTAssertEqual(
      try read(forgetful, "main"), ["ahead 2", "fresh 2", "main -", "merged 1", "merged-remotely 0", "published -"],
      "The branches are worth showing without their own history")
  }

  func testStashesSayWhatTheyAreForAndKeepUntrackedFilesApart() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let stash: (_ arguments: [String]) throws -> Void = { arguments in
      try fixture.write("changed\n", to: "README.md")
      try fixture.write("new\n", to: "new.txt")
      try runGit(["stash", "push", "-q"] + arguments, at: fixture.repository)
      try? FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("new.txt"))
    }
    let read = { try fixture.reader.stashes(at: fixture.repository.path, in: [fixture.workspace]) }
    XCTAssertEqual(try read(), [])
    try stash([])
    try stash(["--include-untracked", "-m", "Try: a lock"])
    try runGit(["checkout", "-q", "--detach"], at: fixture.repository)
    try stash(["-m", "Nowhere"])
    let stashes = try read()
    XCTAssertEqual(stashes.map(\.message), ["Nowhere", "Try: a lock", "WIP: Initial commit"])
    XCTAssertEqual(stashes.map(\.branch), [nil, "main", "main"])
    XCTAssertEqual(stashes.map { $0.untrackedCommit != nil }, [false, true, false])
    let files: (_ stash: Stash) throws -> [ChangedFile] = {
      try fixture.reader.files(of: $0, at: fixture.repository.path, in: [fixture.workspace])
    }
    let difference: (_ file: ChangedFile, _ stash: Stash) throws -> [String] = {
      numbered(try fixture.reader.difference(of: $0, fromStash: $1, at: fixture.repository.path, in: [fixture.workspace]))
    }
    XCTAssertEqual(
      try files(stashes[1]),
      [
        ChangedFile(path: "README.md", kind: .modified, lines: .init(added: 1, removed: 1)),
        ChangedFile(path: "new.txt", kind: .untracked, lines: .init(added: 1, removed: 0)),
      ])
    XCTAssertEqual(try files(stashes[0]).map(\.path), ["README.md"])
    XCTAssertEqual(try files(stashes[1]).map { try difference($0, stashes[1]) }, [["1 . -initial", ". 1 +changed"], [". 1 +new"]])
    try runGit(["stash", "store", "-m", "By hand", "stash@{1}"], at: fixture.repository)
    let again = try read()
    XCTAssertEqual(again.map(\.message), ["By hand", "Nowhere", "WIP: Initial commit"], "The same commit twice is one stash")
    XCTAssertEqual(again.map(\.branch), [nil, nil, "main"])

    try runGit(["rm", "-q", "--cached", "README.md"], at: fixture.repository)
    try fixture.write("changed\n", to: "README.md")
    try runGit(["stash", "push", "-q", "--include-untracked"], at: fixture.repository)
    let forgotten = try read()[0]
    XCTAssertEqual(try files(forgotten).map(\.kind), [.untracked], "The same file is listed once")
    XCTAssertEqual(try difference(files(forgotten)[0], forgotten), [". 1 +changed"])
  }

  func testTagsLeadToTheirCommitWithTheNewestFirst() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let at = fixture.repository
    let first = try fixture.commit("First", at: "2026-12-20T10:00:00Z")
    let second = try fixture.commit("Second", at: "2026-12-22T10:00:00Z")
    try runGit(["tag", "plain", second], at: at)
    try fixtureGit(
      ["tag", "-a", "-m", "With a message", "v1", first], at: at, options: FixtureGitOptions(commitDate: "2026-12-24T10:00:00Z"))
    try runGit(["tag", "file", "HEAD:README.md"], at: at)
    try runGit(["tag", "-a", "-m", "A file", "file-message", "HEAD:README.md"], at: at)
    let tags = try fixture.reader.tags(at: at.path, in: [fixture.workspace]).tags
    XCTAssertEqual(tags.map(\.name), ["v1", "plain"])
    XCTAssertEqual(tags.map(\.commit), [first, second])
    XCTAssertEqual(tags.map(\.subject), ["With a message", "Second"])
    XCTAssertEqual(tags.first?.createdAt, ISO8601DateFormatter().date(from: "2026-12-24T10:00:00Z"))
  }

  func testNamesThatSwiftTakesForTheSameKeepTheirOwnNumbers() throws {
    let names = ["caf\u{E9}", "cafe\u{301}"]
    let blobs = ["a", "b", "c", "d"].map { String(repeating: $0, count: 40) }
    let raw = names.enumerated().map { ":100644 100644 \(blobs[$0 * 2]) \(blobs[$0 * 2 + 1]) M\0\($1)\0" }.joined()
    let output = Data((raw + names.enumerated().map { "\($0 + 1)\t0\t\($1)\0" }.joined()).utf8)
    XCTAssertEqual(try RepositoryContentsParser.files(output).map(\.lines?.added), [1, 2])
    let comparison = Comparison(
      base: "", files: [], commits: [], ahead: 0, behind: 0, contents: try RepositoryContentsParser.contents(output))
    XCTAssertEqual(names.map(comparison.contents(of:)), [blobs[0] + ".." + blobs[1], blobs[2] + ".." + blobs[3]])
  }

  func testAChangeThatSomebodyTookAwayIsGone() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write("one\n", to: "file")
    let file = try XCTUnwrap(fixture.changes().first)
    try fixture.commit("Add")
    try fixture.write("two\n", to: "file")
    let changed = try XCTUnwrap(fixture.changes().first)
    try fixture.commit("Change")
    for file in [changed, ChangedFile(path: file.path, kind: .added, isStaged: true)] {
      XCTAssertEqual(try fixture.reader.difference(of: file, at: fixture.repository.path, in: [fixture.workspace]), .gone)
    }
  }

  func testAFileAndAFolderThatShareANameAreShownApart() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write("old\n", to: "place")
    let before = try fixture.commit("Before")
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("place"))
    try fixture.write("new\n", to: "place/inside")
    try runGit(["add", "--all"], at: fixture.repository)
    let read = { (file: ChangedFile) in try fixture.reader.difference(of: file, at: fixture.repository.path, in: [fixture.workspace]) }
    let removed = { (difference: FileDifference) -> [String]? in
      guard case .text(let hunks) = difference else { return nil }
      return hunks.flatMap(\.lines).map(\.text)
    }
    let deleted = ChangedFile(path: "place", kind: .deleted, isStaged: true)
    XCTAssertEqual(removed(try read(deleted)), ["old"])
    let after = try fixture.commit("After")
    XCTAssertEqual(
      removed(try fixture.reader.difference(of: deleted, fromCommit: after, at: fixture.repository.path, in: [fixture.workspace])), ["old"])
    XCTAssertEqual(
      removed(try fixture.reader.difference(of: deleted, from: before, to: after, at: fixture.repository.path, in: [fixture.workspace])),
      ["old"])
    XCTAssertEqual(
      removed(
        try fixture.reader.difference(
          of: ChangedFile(path: "place", kind: .added), from: after, to: before, at: fixture.repository.path, in: [fixture.workspace])),
      ["old"])
  }

  func testNamesWhatEachFileHasInAComparison() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    try fixture.write("one\n", to: "a.txt")
    try fixture.write("same\n", to: "b.txt")
    try fixture.commit("Add")
    try runGit(["switch", "-q", "-c", "work"], at: fixture.repository)
    let compare = {
      try fixture.reader.comparison(of: fixture.hash("HEAD"), with: "main", at: fixture.repository.path, in: [fixture.workspace], limit: 9)
    }
    try fixture.write("two\n", to: "a.txt")
    try runGit(["mv", "b.txt", "c.txt"], at: fixture.repository)
    try fixture.commit("Change")
    let first = try compare()
    XCTAssertEqual(first.files.map(\.path).filter { first.contents(of: $0) != nil }, ["a.txt", "c.txt"])
    let blob = try fixture.hash("HEAD:a.txt")
    XCTAssertEqual(first.contents(of: "a.txt"), try fixture.hash("main:a.txt") + ".." + blob)
    try fixture.write("three\n", to: "a.txt")
    try fixture.commit("Again")
    let second = try compare()
    XCTAssertNotEqual(second.contents(of: "a.txt"), first.contents(of: "a.txt"))
    XCTAssertEqual(second.contents(of: "c.txt"), first.contents(of: "c.txt"))
  }

  func testComparesWithTheLastCommitInCommonWithTheDefaultBranchHereOrOnTheRemote() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let at = fixture.repository
    let compare: (_ head: String) throws -> Comparison = {
      try fixture.reader.comparison(of: $0, with: "main", at: at.path, in: [fixture.workspace], limit: 2)
    }
    try fixture.write("by someone else\n", to: "theirs.txt")
    let remote = try fixture.commit("Theirs")
    try runGit(["update-ref", "refs/remotes/origin/main", remote], at: at)
    try runGit(["checkout", "-q", "-b", "work"], at: at)
    try runGit(["branch", "-f", "main", "HEAD~1"], at: at)
    try runGit(["mv", "README.md", "READ.md"], at: at)
    try fixture.write("mine\n", to: "mine.txt")
    let head = try fixture.commit("Mine")
    try fixture.write("not committed\n", to: "mine.txt")
    let comparison = try compare(head)
    XCTAssertEqual(comparison.base, remote, "The default branch here is older than what the work started from")
    XCTAssertEqual(
      comparison.files,
      [
        ChangedFile(path: "READ.md", previousPath: "README.md", kind: .renamed, lines: .init(added: 0, removed: 0)),
        ChangedFile(path: "mine.txt", kind: .added, lines: .init(added: 1, removed: 0)),
      ])
    let difference = try fixture.reader.difference(
      of: comparison.files[1], from: comparison.base, to: head, at: at.path, in: [fixture.workspace])
    XCTAssertEqual(numbered(difference), [". 1 +mine"])
    XCTAssertEqual(comparison.commits.map(\.subject), ["Mine"])
    XCTAssertEqual([comparison.ahead, comparison.behind], [1, 0])
    let same = try compare(remote)
    XCTAssertEqual(same.files, [])
    XCTAssertEqual(same.commits, [])
    XCTAssertEqual([same.ahead, same.behind], [0, 0])

    for subject in ["Second", "Third"] { try fixture.commit(subject) }
    let latest = try compare(fixture.hash("HEAD"))
    XCTAssertEqual(latest.commits.map(\.subject), ["Third", "Second"], "No more than asked for")
    XCTAssertEqual([latest.ahead, latest.behind], [3, 0], "All of them")
    try runGit(["checkout", "-q", "main"], at: at)
    try fixture.commit("Only here")
    try runGit(["checkout", "-q", "work"], at: at)
    let behind = try compare(head)
    XCTAssertEqual([behind.ahead, behind.behind], [1, 1], "What is only on the default branch here counts as well")
    XCTAssertEqual(behind.commits.map(\.subject), ["Mine"])
    try runGit(["merge", "-q", "-m", "Take in main", "main"], at: at)
    let merged = try compare(fixture.hash("HEAD"))
    XCTAssertEqual(merged.commits.map(\.subject), ["Take in main", "Third"])
    XCTAssertEqual([merged.ahead, merged.behind], [4, 0], "What came in from either default branch isn’t the branch’s own")

    try runGit(["checkout", "-q", "--orphan", "apart"], at: at)
    let apart = try fixture.commit("Apart")
    XCTAssertThrowsError(try compare(apart)) { XCTAssertTrue($0.localizedDescription.contains("no commit in common with main"), "\($0)") }
    XCTAssertThrowsError(try fixture.reader.comparison(of: apart, with: "gone", at: at.path, in: [fixture.workspace], limit: 2)) {
      XCTAssertTrue($0.localizedDescription.contains("no branch gone"), "\($0)")
    }
    for hash in ["HEAD", "--output=x"] {
      XCTAssertThrowsError(try compare(hash), hash) { XCTAssertTrue($0.localizedDescription.contains("isn’t a commit"), "\($0)") }
      for (base, head) in [(hash, apart), (apart, hash)] {
        XCTAssertThrowsError(
          try fixture.reader.difference(of: comparison.files[1], from: base, to: head, at: at.path, in: [fixture.workspace]), hash)
      }
    }
  }

  func testARepositorysOwnSettingsNeitherChangeTheOutputNorStartAProgram() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let started = fixture.root.appendingPathComponent("started")
    let program = fixture.root.appendingPathComponent("program")
    try Data("#!/bin/sh\ntouch '\(started.path)'\ncat \"$1\"\n".utf8).write(to: program)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
    try fixture.write("*.txt diff=custom\n", to: ".gitattributes")
    try fixture.write("one\n", to: "a.txt")
    let first = try fixture.hash("HEAD")
    try fixture.write("1\n2\n\n4\n5\n6\n7\n8\n9\n", to: "b.txt")
    try FileManager.default.createDirectory(at: fixture.repository.appendingPathComponent("module"), withIntermediateDirectories: false)
    try runGit(["update-index", "--add", "--cacheinfo", "160000,\(first),module"], at: fixture.repository)
    let before = try fixture.commit("Before")
    for (name, value) in [
      ("diff.external", program.path), ("diff.custom.command", program.path), ("diff.custom.textconv", program.path),
      ("gpg.program", program.path), ("log.showSignature", "true"), ("color.ui", "always"), ("diff.noprefix", "true"),
      ("diff.context", "0"), ("diff.renames", "false"), ("core.quotePath", "true"), ("log.decorate", "short"), ("log.showRoot", "false"),
      ("diff.suppressBlankEmpty", "true"), ("diff.interHunkContext", "9"), ("diff.submodule", "log"),
      ("i18n.logOutputEncoding", "ISO-8859-1"),
    ] { try runGit(["config", name, value], at: fixture.repository) }
    try runGit(["mv", "a.txt", "ü.txt"], at: fixture.repository)
    let commit = try fixture.commit("Rename the café")
    // Git would check this signature with the program set above.
    let lines = [
      "tree \(try fixture.hash("HEAD^{tree}"))", "parent \(commit)", "author A <a@example.com> 1000 +0000",
      "committer A <a@example.com> 1000 +0000", "gpgsig -----BEGIN PGP SIGNATURE-----", " ", " abc", " -----END PGP SIGNATURE-----", "",
      "Signed",
    ]
    let object = fixture.root.appendingPathComponent("object")
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: object)
    let written = try fixtureGit(["hash-object", "-t", "commit", "-w", object.path], at: fixture.repository)
    let signed = try XCTUnwrap(GitOutput.line(from: written))
    for name in ["signed", "signed-too"] { try runGit(["branch", name, signed], at: fixture.repository) }
    try fixture.write("one\ntwo\n", to: "ü.txt")
    try fixture.write("one\n2\n\n4\n5\n6\n7\n8\nnine\n", to: "b.txt")
    try runGit(["mv", "README.md", "READ.md"], at: fixture.repository)
    // Last, because the commands above would start it as well.
    try runGit(["config", "core.fsmonitor", program.path], at: fixture.repository)

    XCTAssertEqual(try fixture.history().commits.first?.references, [.init(kind: .branch, name: "main")])
    XCTAssertEqual(try fixture.history().commits.first?.subject, "Rename the café")
    XCTAssertEqual(try fixture.details(commit).message, "Rename the café")
    XCTAssertEqual(try fixture.details(first).files.map(\.path), ["README.md"])
    XCTAssertEqual(
      try fixture.details(commit).files,
      [ChangedFile(path: "ü.txt", previousPath: "a.txt", kind: .renamed, lines: .init(added: 0, removed: 0))])
    XCTAssertEqual(try fixture.difference("ü.txt", from: "a.txt", in: commit), .text([]))
    XCTAssertEqual(numbered(try fixture.difference("module", in: before)), [". 1 +Subproject commit \(first)"])
    let changes = try fixture.changes()
    XCTAssertEqual(
      changes,
      [
        ChangedFile(path: "READ.md", previousPath: "README.md", kind: .renamed, isStaged: true),
        ChangedFile(path: "b.txt", kind: .modified), ChangedFile(path: "ü.txt", kind: .modified),
      ])
    XCTAssertEqual(
      numbered(try fixture.difference(of: changes[1])),
      ["1 . -1", ". 1 +one", "2 2  2", "3 3  ", "4 4  4", "6 6  6", "7 7  7", "8 8  8", "9 . -9", ". 9 +nine"])
    XCTAssertEqual(numbered(try fixture.difference(of: changes[2])), ["1 1  one", ". 2 +two"])
    let branches = try fixture.reader.branches(at: fixture.repository.path, in: [fixture.workspace], defaultBranch: "signed")
    XCTAssertEqual(branches.map(\.name), ["main", "signed", "signed-too"])
    XCTAssertEqual(branches.map(\.isMerged), [true, false, false])
    XCTAssertEqual(try fixture.history([signed]).commits.first?.subject, "Signed")
    XCTAssertEqual(try fixture.details(signed).message, "Signed")
    XCTAssertEqual(try fixture.difference("ü.txt", in: signed), .gone)
    XCTAssertFalse(FileManager.default.fileExists(atPath: started.path))
  }

  func testAPartialCloneFetchesNothing() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let started = fixture.root.appendingPathComponent("started")
    let program = fixture.root.appendingPathComponent("program")
    try Data("#!/bin/sh\ntouch '\(started.path)'\nexit 1\n".utf8).write(to: program)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
    try fixture.write("one\n", to: "a.txt")
    let commit = try fixture.commit("Add")
    let blob = try fixture.hash("HEAD:a.txt")
    for (name, value) in [
      ("core.repositoryFormatVersion", "1"), ("extensions.partialClone", "origin"), ("remote.origin.promisor", "true"),
      ("remote.origin.url", "ssh://host.invalid/app"), ("core.sshCommand", program.path),
    ] { try runGit(["config", name, value], at: fixture.repository) }
    try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent(".git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))"))
    XCTAssertThrowsError(try fixture.difference("a.txt", in: commit)) { XCTAssertTrue($0.localizedDescription.contains(blob), "\($0)") }
    XCTAssertThrowsError(try fixture.details(commit), "Its lines can’t be counted") {
      XCTAssertTrue($0.localizedDescription.contains(blob), "\($0)")
    }
    XCTAssertEqual(try fixture.history().commits.first?.subject, "Add")
    XCTAssertFalse(FileManager.default.fileExists(atPath: started.path))
  }

  func testReadsOnlyARepositoryInsideAWorkspace() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let outside = try ReaderFixture()
    defer { outside.remove() }
    let queries = LockedValues<[String]>()
    var reader = RepositoryReader(runtime: fixtureRuntime)
    let capture = reader.capture
    reader.capture = {
      queries.append($0.arguments)
      return try capture($0)
    }
    let link = fixture.root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.repository)
    let linkedMarker = fixture.root.appendingPathComponent("linked")
    try FileManager.default.createDirectory(at: linkedMarker, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
      at: linkedMarker.appendingPathComponent(".git"), withDestinationURL: outside.repository.appendingPathComponent(".git"))
    for path in [outside.repository.path, link.path, linkedMarker.path, fixture.root.path, fixture.root.path + "/none"] {
      XCTAssertThrowsError(try reader.changes(at: path, in: [fixture.workspace]), path)
    }
    var ungranted = fixture.workspace
    ungranted.isUngranted = true
    XCTAssertThrowsError(try reader.changes(at: fixture.repository.path, in: [ungranted]))
    for commit in ["HEAD", "--output=x", ""] {
      XCTAssertThrowsError(try reader.details(of: commit, at: fixture.repository.path, in: [fixture.workspace]), commit)
      XCTAssertThrowsError(
        try reader.difference(
          of: ChangedFile(path: "README.md", kind: .modified), fromCommit: commit, at: fixture.repository.path, in: [fixture.workspace]),
        commit)
    }
    XCTAssertEqual(queries.values, [])
    XCTAssertEqual(try reader.changes(at: fixture.repository.path, in: [fixture.workspace]), [])
  }

  func testABrokenRepositoryInsideAnotherDoesNotAnswerForIt() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let broken = fixture.repository.appendingPathComponent("broken")
    try FileManager.default.createDirectory(at: broken.appendingPathComponent(".git"), withIntermediateDirectories: true)
    XCTAssertThrowsError(try fixture.reader.history(of: broken.path, in: [fixture.workspace], tips: ["HEAD"], limit: 1)) {
      XCTAssertTrue($0.localizedDescription.contains("not a git repository"), $0.localizedDescription)
    }
  }

  func testAFolderReplacedWhileItIsReadGivesNothing() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    var reader = RepositoryReader(runtime: fixtureRuntime)
    let capture = reader.capture
    let moved = fixture.root.appendingPathComponent("moved")
    reader.capture = { query in
      let output = try capture(query)
      try FileManager.default.moveItem(at: fixture.repository, to: moved)
      try FileManager.default.createDirectory(at: fixture.repository, withIntermediateDirectories: false)
      return output
    }
    XCTAssertThrowsError(try reader.changes(at: fixture.repository.path, in: [fixture.workspace])) {
      XCTAssertTrue($0.localizedDescription.contains("changed while it was being read"), $0.localizedDescription)
    }
  }
}

final class RepositoryContentsParserTests: XCTestCase {
  func testAnythingUnexpectedIsAnErrorRatherThanAShorterList() {
    let hash = String(repeating: "a", count: 40)
    let data: (_ text: String) -> Data = { Data($0.utf8) }
    for text in ["x", "\(hash)\n\nA\n1\n", "HEAD\n\nA\n1\n\ns", "\(hash)\nparent\nA\n1\n\ns", "\(hash)\n\nA\nnow\n\ns"] {
      XCTAssertThrowsError(try RepositoryContentsParser.history(data(text)), text)
    }
    let header = "\(hash)\nA\na@example.com\n1\nMessage\n\0"
    for text in [
      "", "\(hash)\nA", "\(header)\n:1 2 3 4 X\0a\0", "\(header)\n:1 2 3 4 M\0", "\(header)\n:1 2 3 4 R100\0a\0", "\(header)\n1\t2\0",
      "\(header)\n1\t2\t\0a\0",
    ] { XCTAssertThrowsError(try RepositoryContentsParser.details(data(text)), text) }
    for text in ["M\0", "XY a\0", "R  a\0", "MMa\0", "   a\0"] {
      XCTAssertThrowsError(try RepositoryContentsParser.changes(data(text)), text)
    }
    for text in ["@@ x @@\n", "@@ -1 +1\n", "@@ -1,2 +1 @@\n-a\n", "@@ -1,2 +0,0 @@\n-a", "@@ -1 +1 @@\nnothing\n", "@@ -a +1 @@\n"] {
      XCTAssertThrowsError(try GitPatch(data(text)), text)
    }
    for text in ["refs/heads/a\0\0\(hash)", "refs/tags/a\0\0\(hash)\0\0\01\0s", "refs/heads/a\0\0x\0\0\01\0s"] {
      XCTAssertThrowsError(try RepositoryContentsParser.branches(data(text)), text)
    }
    for text in ["refs/heads/a\0001 0", "refs/heads/a\0001 0\0x", "refs/tags/a\0001 0\0002 0"] {
      XCTAssertThrowsError(try RepositoryContentsParser.commitsAhead(data(text), baseCount: 2), text)
    }
    for text in ["\(hash)\n\(hash)\n1", "HEAD\n\n1\nm", "\(hash)\nparent\n1\nm", "\(hash)\n\nnow\nm"] {
      XCTAssertThrowsError(try RepositoryContentsParser.stashes(data(text)), text)
    }
    for text in ["refs/tags/a\0commit\0\(hash)", "refs/heads/a\0commit\0\(hash)\0\0\01\0s", "refs/tags/a\0tag\0\(hash)\0commit\0x\01\0s"] {
      XCTAssertThrowsError(try RepositoryContentsParser.tags(data(text)), text)
    }
  }
}
