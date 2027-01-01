import Foundation
import XCTest

@testable import LogbookCore

private struct ReaderFixture {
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
    return try reader.difference(of: file, in: commit, at: repository.path, workspaces: [workspace])
  }

  func changes() throws -> [ChangedFile] { try reader.changes(at: repository.path, in: [workspace]) }

  func difference(of file: ChangedFile) throws -> FileDifference { try reader.difference(of: file, at: repository.path, in: [workspace]) }
}

private func numbered(_ difference: FileDifference) -> [String] {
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

  func testChangesCombineWhatIsStagedAndWhatIsNot() throws {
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
        ChangedFile(path: ":!both", kind: .modified), ChangedFile(path: "added", kind: .added),
        ChangedFile(path: "added then deleted", kind: .deleted), ChangedFile(path: "both", kind: .modified),
        ChangedFile(path: "deleted", kind: .deleted), ChangedFile(path: "moved", previousPath: "renamed", kind: .renamed),
        ChangedFile(path: "staged", kind: .modified), ChangedFile(path: "-", kind: .untracked),
        ChangedFile(path: "folder/", kind: .untracked),
      ])
    let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.path, $0) })
    let difference: (_ path: String) throws -> FileDifference = { try fixture.difference(of: XCTUnwrap(byPath[$0])) }
    XCTAssertEqual(numbered(try difference("both")), [". 1 +0", "1 2  1", "2 3  2", "3 4  3", "4 5  4", "5 6  both", ". 7 +later"])
    XCTAssertEqual(numbered(try difference("deleted")).count, 5)
    XCTAssertEqual(try difference("moved"), .text([]), "Only its name changed")
    XCTAssertEqual(numbered(try difference("-")), [". 1 +x"], "Git reads standard input for a file called only “-”")
    XCTAssertEqual(numbered(try difference(":!both")), ["2 2  2", "3 3  3", "4 4  4", "5 . -:!both", ". 5 +changed"])
    XCTAssertEqual(try difference("folder/"), .folder(["folder/one", "folder/two"]))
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

  func testARepositorysOwnSettingsNeitherChangeTheOutputNorStartAProgram() throws {
    let fixture = try ReaderFixture()
    defer { fixture.remove() }
    let started = fixture.root.appendingPathComponent("started")
    let program = fixture.root.appendingPathComponent("program")
    try Data("#!/bin/sh\ntouch '\(started.path)'\ncat \"$1\"\n".utf8).write(to: program)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
    try fixture.write("*.txt diff=custom\n", to: ".gitattributes")
    try fixture.write("one\n", to: "a.txt")
    try fixture.commit("Before")
    for (name, value) in [
      ("diff.external", program.path), ("diff.custom.command", program.path), ("diff.custom.textconv", program.path),
      ("gpg.program", program.path), ("log.showSignature", "true"), ("color.ui", "always"), ("diff.noprefix", "true"),
      ("diff.context", "0"), ("diff.renames", "false"), ("core.quotePath", "true"), ("log.decorate", "short"),
    ] { try runGit(["config", name, value], at: fixture.repository) }
    try runGit(["mv", "a.txt", "ü.txt"], at: fixture.repository)
    let commit = try fixture.commit("Rename")
    try fixture.write("one\ntwo\n", to: "ü.txt")
    XCTAssertEqual(try fixture.history().commits.first?.references, [.init(kind: .branch, name: "main")])
    XCTAssertEqual(
      try fixture.details(commit).files,
      [ChangedFile(path: "ü.txt", previousPath: "a.txt", kind: .renamed, lines: .init(added: 0, removed: 0))])
    XCTAssertEqual(try fixture.difference("ü.txt", from: "a.txt", in: commit), .text([]))
    XCTAssertEqual(numbered(try fixture.difference(of: fixture.changes()[0])), ["1 1  one", ". 2 +two"])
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
    XCTAssertEqual(try fixture.history([signed]).commits.first?.subject, "Signed")
    XCTAssertEqual(try fixture.details(signed).message, "Signed")
    XCTAssertEqual(try fixture.difference("ü.txt", in: signed), .text([]))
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
          of: ChangedFile(path: "README.md", kind: .modified), in: commit, at: fixture.repository.path, workspaces: [fixture.workspace]),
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
    for text in ["M\0", "XY a\0", "R  a\0", "MMa\0"] { XCTAssertThrowsError(try RepositoryContentsParser.changes(data(text)), text) }
    for text in ["@@ x @@\n", "@@ -1 +1\n", "@@ -1,2 +1 @@\n-a\n", "@@ -1,2 +0,0 @@\n-a", "@@ -1 +1 @@\nnothing\n", "@@ -a +1 @@\n"] {
      XCTAssertThrowsError(try RepositoryContentsParser.difference(data(text)), text)
    }
    for text in ["refs/heads/a\0\0\(hash)", "refs/tags/a\0\0\(hash)\0\0\01\0s", "refs/heads/a\0\0x\0\0\01\0s"] {
      XCTAssertThrowsError(try RepositoryContentsParser.branches(data(text)), text)
    }
  }
}
