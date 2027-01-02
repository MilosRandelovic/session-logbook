import Foundation
import XCTest

@testable import LogbookCore

private extension ReaderFixture {
  var writer: RepositoryWriter { RepositoryWriter(runtime: fixtureRuntime) }
  var place: (path: String, workspaces: [WorkspaceRoot]) { (repository.path, [workspace]) }

  func url(_ name: String) -> URL { repository.appendingPathComponent(name) }
  func text(_ name: String) -> String? { (try? Data(contentsOf: url(name))).map { String(decoding: $0, as: UTF8.self) } }
  /// What the next commit will have.
  func staged(_ name: String) -> String? {
    (try? fixtureGit(["show", ":" + name], at: repository)).map { String(decoding: $0, as: UTF8.self) }
  }
  func status() throws -> [String] {
    try fixtureGit(["status", "--porcelain", "-z", "--untracked-files=all", "--no-renames"], at: repository).split(separator: 0).map {
      String(decoding: $0, as: UTF8.self)
    }
  }
  func remove(_ name: String) throws { try FileManager.default.removeItem(at: url(name)) }

  func change(_ path: String, isStaged: Bool = false) throws -> ChangedFile {
    try XCTUnwrap(changes().first { $0.id == .init(path: path, isStaged: isStaged) }, path)
  }
  func hunks(_ file: ChangedFile) throws -> [FileDifference.Hunk] {
    guard case .text(let hunks) = try difference(of: file) else { return [] }
    return hunks
  }

  func stage(_ paths: String...) throws -> UndoableChange {
    try writer.stage(paths.map { try change($0) }, at: place.path, in: place.workspaces)
  }
  func unstage(_ paths: String...) throws -> UndoableChange {
    try writer.unstage(paths.map { try change($0, isStaged: true) }, at: place.path, in: place.workspaces)
  }
  func discard(_ paths: String...) throws -> UndoableChange {
    try writer.discard(paths.map { try change($0) }, at: place.path, in: place.workspaces)
  }
  func undo(_ change: UndoableChange) throws { try writer.undo(change, at: place.path, in: place.workspaces) }
  /// The branch that is checked out, by its short name.
  func branch() throws -> String? {
    GitOutput.line(from: try fixtureGit(["branch", "--show-current"], at: repository)).flatMap { $0.isEmpty ? nil : $0 }
  }
  func write(commit message: String, amending last: String? = nil) throws -> UndoableChange? {
    try writer.commit(message, amending: last, on: branch(), at: place.path, in: place.workspaces)
  }

  /// Moves or discards the lines with one of these texts.
  func moveLines(_ texts: Set<String>, in path: String, isStaged: Bool = false, hunk: Int = 0, discarding: Bool = false) throws
    -> UndoableChange
  {
    let file = try change(path, isStaged: isStaged)
    let hunk = try hunks(file)[hunk]
    let lines = Set(hunk.lines.indices.filter { hunk.lines[$0].kind != .context && texts.contains(hunk.lines[$0].text) })
    return discarding
      ? try writer.discardLines(lines, of: hunk, in: file, at: place.path, in: place.workspaces)
      : try writer.moveLines(lines, of: hunk, in: file, at: place.path, in: place.workspaces)
  }
}

func assertRefuses(_ part: String, _ body: @autoclosure () throws -> Any?, line: UInt = #line) {
  XCTAssertThrowsError(try body(), part, line: line) {
    XCTAssertTrue($0.localizedDescription.contains(part), $0.localizedDescription, line: line)
  }
}

final class RepositoryWriterTests: XCTestCase {
  private var fixture: ReaderFixture!

  override func setUpWithError() throws { fixture = try ReaderFixture() }
  override func tearDown() { fixture.remove() }

  private func lines(_ range: ClosedRange<Int>, changing changed: [Int: String] = [:]) -> String {
    range.map { (changed[$0] ?? "\($0)") + "\n" }.joined()
  }

  // MARK: Staging

  func testFilesAreStagedAndUnstagedAndBothCanBeUndone() throws {
    // To Git, `:!odd` as a pattern means every file but `odd`, and it writes the other names in quotes.
    let odd = [":!odd", "-", "ü \"quoted\" \\ name", "tab\tand\nline break"]
    for name in ["changed", "deleted", "old"] + odd { try fixture.write(lines(1...9), to: name) }
    try fixture.commit("Before")
    for name in ["changed"] + odd { try fixture.write(lines(1...9, changing: [1: "one"]), to: name) }
    try fixture.remove("deleted")
    try fixture.write("a\n", to: "folder/a")
    try fixture.write("b\n", to: "folder/deeper/b")
    let before = try fixture.status()

    let stagedAll = try fixture.writer.stage(fixture.changes(), at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(
      Set(try fixture.status()), Set((["changed"] + odd).map { "M  " + $0 } + ["D  deleted", "A  folder/a", "A  folder/deeper/b"]))
    let after = try fixture.status()
    let unstaged = try fixture.writer.unstage(fixture.changes(), at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), before)
    try fixture.undo(unstaged)
    XCTAssertEqual(try fixture.status(), after)
    try fixture.undo(stagedAll)
    XCTAssertEqual(try fixture.status(), before)

    _ = try fixture.stage(":!odd", "deleted")
    XCTAssertEqual(try fixture.changes().filter(\.isStaged).map(\.path), [":!odd", "deleted"], "Only the named files")
  }

  func testWhatSomebodyElseStagesMeanwhileIsNotAPartOfTheStep() throws {
    for name in ["file", "folder/mine", "theirs"] { try fixture.write("new\n", to: name) }
    var writer = fixture.writer
    writer.capture = { [capture = writer.capture, fixture] command in
      if command.arguments.contains("add") { try runGit(["add", "theirs"], at: fixture!.repository) }
      return try capture(command)
    }
    let change = try writer.stage(
      [fixture.change("file"), fixture.change("folder/")], at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), ["A  file", "A  folder/mine", "A  theirs"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), ["A  theirs", "?? file", "?? folder/mine"])
  }

  func testAFileInThePlaceOfAFolderIsStagedAndUnstagedWithIt() throws {
    try fixture.write("old\n", to: "place/inside")
    try fixture.commit("Before")
    try fixture.remove("place")
    try fixture.write("new\n", to: "place")
    let before = try fixture.status()
    let change = try fixture.stage("place")
    XCTAssertEqual(try fixture.status(), ["A  place", "D  place/inside"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), before)
  }

  func testANewFileThatIsAFolderByNowIsNotDiscarded() throws {
    try fixture.write("new\n", to: "place")
    let file = try fixture.change("place")
    try fixture.remove("place")
    try fixture.write("theirs\n", to: "place/inside")
    assertRefuses("place is a folder by now", try fixture.writer.discard([file], at: fixture.place.path, in: fixture.place.workspaces))
    XCTAssertEqual(fixture.text("place/inside"), "theirs\n")
  }

  func testARenamedFileIsUnstagedUnderBothNames() throws {
    try fixture.write(lines(1...9), to: "old")
    try fixture.commit("Before")
    try runGit(["mv", "old", "new"], at: fixture.repository)
    let change = try fixture.unstage("new")
    XCTAssertEqual(try fixture.status(), [" D old", "?? new"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.changes(), [ChangedFile(path: "new", previousPath: "old", kind: .renamed, isStaged: true)])
  }

  func testAFileThatGitWasOnlyToldAboutIsThatAgainAfterUndoing() throws {
    try fixture.write("text\n", to: "named")
    try runGit(["add", "--intent-to-add", "named"], at: fixture.repository)
    XCTAssertEqual(try fixture.status(), [" A named"])
    let staged = try fixture.stage("named")
    XCTAssertEqual(try fixture.status(), ["A  named"])
    try fixture.undo(staged)
    XCTAssertEqual(try fixture.status(), [" A named"])
    let again = try fixture.stage("named")
    try fixture.remove("named")
    try fixture.undo(again)
    XCTAssertEqual(try fixture.status(), [], "It can’t be told about a file that is gone")
  }

  func testStagingWorksBeforeTheFirstCommit() throws {
    try runGit(["checkout", "-q", "--orphan", "new"], at: fixture.repository)
    let change = try fixture.unstage("README.md")
    XCTAssertEqual(try fixture.status(), ["?? README.md"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), ["A  README.md"])
  }

  func testStagingIsUndoneInARepositoryWithLongerHashes() throws {
    let path = fixture.root.path + "/longer"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    try runGit(["init", "-q", "--object-format=sha256"], at: URL(fileURLWithPath: path))
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: path + "/new"))
    let files = { [self] in try fixture.reader.changes(at: path, in: fixture.place.workspaces) }
    let before = try files()
    let change = try fixture.writer.stage(before, at: path, in: fixture.place.workspaces)
    XCTAssertEqual(try files().map(\.isStaged), [true])
    try fixture.writer.undo(change, at: path, in: fixture.place.workspaces)
    XCTAssertEqual(try files(), before)
  }

  func testAFileInPlaceOfAFolderCanBeStagedAndUndone() throws {
    try fixture.write("in a folder\n", to: "place/file")
    try fixture.commit("Before")
    try fixture.remove("place")
    try fixture.write("a file\n", to: "place")
    let change = try fixture.writer.stage(fixture.changes(), at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), ["A  place", "D  place/file"])
    try fixture.undo(change)
    XCTAssertEqual(fixture.staged("place/file"), "in a folder\n")
    XCTAssertNil(fixture.staged("place"))
    XCTAssertEqual(fixture.text("place"), "a file\n")
  }

  func testPartsOfAFileAreStagedAndUnstaged() throws {
    try fixture.write(lines(1...30), to: "file")
    try fixture.commit("Before")
    try fixture.write(lines(1...30, changing: [3: "three", 4: "four", 25: "twenty-five\ntwenty-six"]), to: "file")
    let now = fixture.text("file")

    let hunk = try fixture.moveLines(["25", "twenty-five", "twenty-six"], in: "file", hunk: 1)
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [25: "twenty-five\ntwenty-six"]))
    _ = try fixture.moveLines(["3", "three"], in: "file")
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [3: "three", 25: "twenty-five\ntwenty-six"]))
    assertRefuses("has changed since", try fixture.undo(hunk))

    let line = try fixture.moveLines(["twenty-five"], in: "file", isStaged: true, hunk: 1)
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [3: "three", 25: "twenty-six"]))
    try fixture.undo(line)
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [3: "three", 25: "twenty-five\ntwenty-six"]))
    _ = try fixture.moveLines(["3", "three"], in: "file", isStaged: true)
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [25: "twenty-five\ntwenty-six"]))
    _ = try fixture.moveLines(["3"], in: "file")
    XCTAssertEqual(fixture.staged("file"), lines(1...2) + lines(4...30, changing: [25: "twenty-five\ntwenty-six"]))
    _ = try fixture.moveLines(["three", "4", "four"], in: "file")
    _ = try fixture.moveLines(["4", "four"], in: "file", isStaged: true)
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [3: "three", 25: "twenty-five\ntwenty-six"]))
    XCTAssertEqual(fixture.text("file"), now, "None of this touches the file")
  }

  func testLinesKeepTheirOrderAroundTheOnesThatWereNotPicked() throws {
    let now = { [self] (_ part: String) in lines(1...2) + part + lines(6...9) }
    try fixture.write(lines(1...9), to: "file")
    try fixture.commit("Before")
    try fixture.write(now("three\nfour\nfive\n"), to: "file")
    for (picked, result) in [
      (["3", "three"], "three\n4\n5\n"), (["4", "three"], "3\nthree\n5\n"), (["5", "four", "five"], "3\n4\nfour\nfive\n"),
      (["three"], "three\n3\n4\n5\n"), (["five"], "3\n4\nfive\n5\n"), (["4"], "3\n5\n"),
    ] {
      let change = try fixture.moveLines(Set(picked), in: "file")
      XCTAssertEqual(fixture.staged("file"), now(result), "\(picked)")
      try fixture.undo(change)
    }
    _ = try fixture.stage("file")
    for (picked, result) in [
      (["3", "three"], "3\nfour\nfive\n"), (["3", "three", "five"], "3\nfour\n"), (["5", "four"], "three\n5\nfive\n"),
      (["3"], "3\nthree\nfour\nfive\n"), (["four"], "three\nfive\n"),
    ] {
      let change = try fixture.moveLines(Set(picked), in: "file", isStaged: true)
      XCTAssertEqual(fixture.staged("file"), now(result), "\(picked)")
      try fixture.undo(change)
    }
  }

  func testPartsOfAFileWithAnOddNameAreStaged() throws {
    let odd = [":!odd", "-", "ü \"quoted\" \\ name", "tab\tand\nline break\u{1}", "a b/c d "]
    for name in odd { try fixture.write(lines(1...3), to: name) }
    try fixture.commit("Before")
    for name in odd {
      try fixture.write(lines(1...5), to: name)
      _ = try fixture.moveLines(["4"], in: name)
      XCTAssertEqual(fixture.staged(name), lines(1...4), name)
      _ = try fixture.moveLines(["5"], in: name, discarding: true)
      XCTAssertEqual(fixture.text(name), lines(1...4), name)
    }
  }

  func testUndoingLeavesWhatWasStagedOtherwiseMeanwhile() throws {
    try fixture.write("other\n", to: "other")
    try fixture.commit("Before")
    for name in ["README.md", "other"] { try fixture.write("changed\n", to: name) }
    let change = try fixture.stage("README.md")
    try runGit(["add", "other"], at: fixture.repository)
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), [" M README.md", "M  other"])
  }

  func testPartOfANewFileIsStagedWithItsMode() throws {
    for name in ["plain", "program ü"] { try fixture.write(lines(1...3), to: name) }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url("program ü").path)
    let change = try fixture.moveLines(["1", "3"], in: "plain")
    _ = try fixture.moveLines(["2"], in: "program ü")
    XCTAssertEqual(fixture.staged("plain"), "1\n3\n")
    XCTAssertEqual(fixture.staged("program ü"), "2\n")
    let modes = try fixtureGit(["ls-files", "--stage", "-z", "plain", "program ü"], at: fixture.repository).split(separator: 0)
    XCTAssertEqual(modes.map { String(decoding: $0.prefix(6), as: UTF8.self) }, ["100644", "100755"])
    XCTAssertEqual(numbered(try fixture.difference(of: fixture.change("plain"))), ["1 1  1", ". 2 +2", "2 3  3"])

    _ = try fixture.moveLines(["3"], in: "plain", isStaged: true)
    XCTAssertEqual(fixture.staged("plain"), "1\n")
    assertRefuses("has changed since", try fixture.undo(change))
    _ = try fixture.moveLines(["1"], in: "plain", isStaged: true)
    XCTAssertNil(fixture.staged("plain"), "All that was left of it")
  }

  func testAllLinesOfAFileTakeItsModeNameAndEndAlong() throws {
    try fixture.write(lines(1...9), to: "program")
    try fixture.write(lines(11...19), to: "gone")
    try fixture.write(lines(1...9), to: "old")
    try fixture.commit("Before")
    try fixture.write(lines(1...10), to: "program")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url("program").path)
    try fixture.remove("gone")
    _ = try fixture.moveLines(["10"], in: "program")
    _ = try fixture.moveLines(Set((11...19).map(String.init)), in: "gone")
    XCTAssertEqual(try fixture.status(), ["D  gone", "M  program"])
    try runGit(["mv", "old", "new"], at: fixture.repository)
    try fixture.write(lines(1...9, changing: [9: "nine"]), to: "new")
    try runGit(["add", "new"], at: fixture.repository)
    _ = try fixture.moveLines(["9", "nine"], in: "new", isStaged: true)
    XCTAssertEqual(try fixture.status(), ["D  gone", " D old", "M  program", "?? new"])
  }

  func testAPartOfADeletedFileLeavesTheRest() throws {
    try fixture.write(lines(1...4), to: "file")
    try fixture.commit("Before")
    try fixture.remove("file")
    _ = try fixture.moveLines(["2", "3"], in: "file")
    XCTAssertEqual(fixture.staged("file"), "1\n4\n")
    _ = try fixture.moveLines(["3"], in: "file", isStaged: true)
    XCTAssertEqual(fixture.staged("file"), "1\n3\n4\n")
  }

  func testLinesKeepTheirBytesAndTheEndOfTheFile() throws {
    try fixture.write(Data("a\r\nCaf".utf8) + Data([0xE9]) + Data("\nlast".utf8), to: "file")
    try fixture.commit("Before")
    try fixture.write(Data("a\r\nb\r\nCaf".utf8) + Data([0xE9, 0xE9]) + Data("\nlast\nmore".utf8), to: "file")
    _ = try fixture.moveLines(["b\r"], in: "file")
    XCTAssertEqual(
      try fixtureGit(["show", ":file"], at: fixture.repository), Data("a\r\nb\r\nCaf".utf8) + Data([0xE9]) + Data("\nlast".utf8))
    // The old last line has no line break to put another line after.
    assertRefuses("didn’t end in a line break", try fixture.moveLines(["more"], in: "file"))
    XCTAssertEqual(try fixture.status(), ["MM file"])
    _ = try fixture.moveLines(["last", "more"], in: "file")
    XCTAssertEqual(
      try fixtureGit(["show", ":file"], at: fixture.repository), Data("a\r\nb\r\nCaf".utf8) + Data([0xE9]) + Data("\nlast\nmore".utf8))

    try fixture.write("1\nold", to: "other")
    try fixture.commit("Before")
    try fixture.write("new", to: "other")
    _ = try fixture.stage("other")
    assertRefuses("didn’t end in a line break", try fixture.moveLines(["old"], in: "other", isStaged: true))
  }

  func testLinesThatAreNoLongerThereAreRefused() throws {
    try fixture.write(lines(1...9, changing: [5: "five"]), to: "README.md")
    let file = try fixture.change("README.md")
    let hunk = try fixture.hunks(file)[0]
    let move = { (lines: Set<Int>) in
      try self.fixture.writer.moveLines(lines, of: hunk, in: file, at: self.fixture.place.path, in: self.fixture.place.workspaces)
    }
    assertRefuses("None of these lines", try move([]))
    try fixture.write(lines(1...9, changing: [6: "six"]), to: "README.md")
    assertRefuses("has changed in the meantime", try move([1]))
    XCTAssertEqual(try fixture.status(), [" M README.md"])
  }

  func testAFileThatBecameALinkIsStagedOnlyAsAWhole() throws {
    try fixture.write(lines(1...3), to: "file")
    try fixture.commit("Before")
    try fixture.remove("file")
    try FileManager.default.createSymbolicLink(atPath: fixture.url("file").path, withDestinationPath: "README.md")
    try FileManager.default.createSymbolicLink(atPath: fixture.url("new link").path, withDestinationPath: "README.md")
    assertRefuses("only be changed as a whole", try fixture.moveLines(["1"], in: "file"))
    _ = try fixture.stage("file")
    _ = try fixture.moveLines(["README.md"], in: "new link")
    XCTAssertEqual(try fixture.status(), ["T  file", "A  new link"])
    XCTAssertEqual(fixture.staged("new link"), "README.md", "The link, and not what it leads to")
  }

  func testAFolderWithNothingNewAnyMoreStagesNothingElse() throws {
    try fixture.write("new\n", to: "folder/new")
    let folder = try fixture.change("folder/")
    try fixture.commit("Somebody was faster")
    try fixture.write("changed\n", to: "README.md")
    let place = fixture.place
    assertRefuses("folder/ has nothing new in it any more", try fixture.writer.stage([folder], at: place.path, in: place.workspaces))
    assertRefuses("folder/ has nothing new in it any more", try fixture.writer.discard([folder], at: place.path, in: place.workspaces))
    assertRefuses("nothing to change", try fixture.writer.stage([], at: place.path, in: place.workspaces))
    XCTAssertEqual(try fixture.status(), [" M README.md"])
    _ = try fixture.stage("README.md")
    assertRefuses("nothing to change", try fixture.writer.unstage([], at: place.path, in: place.workspaces))
    XCTAssertEqual(try fixture.status(), ["M  README.md"])
  }

  func testARepositoryInsideAFolderIsNeitherStagedNorDiscarded() throws {
    try initializeRepository(at: fixture.url("trees/inner"))
    try fixture.write("x\n", to: "trees/file")
    for change in [fixture.writer.stage, fixture.writer.discard] {
      assertRefuses("trees/inner is a repository of its own", try change(fixture.changes(), fixture.place.path, fixture.place.workspaces))
    }
    XCTAssertEqual(fixture.text("trees/inner/README.md"), "initial\n")
    XCTAssertEqual(try fixture.changes(), [ChangedFile(path: "trees/", kind: .untracked)])
  }

  func testAnotherProgramAtWorkIsNamedAsTheReason() throws {
    try fixture.write("changed\n", to: "README.md")
    try fixture.write("new\n", to: "folder/new")
    try fixture.write("", to: ".git/index.lock")
    for change in [fixture.writer.stage, fixture.writer.discard] {
      assertRefuses(
        "Another program is changing what is staged", try change(fixture.changes(), fixture.place.path, fixture.place.workspaces))
      assertRefuses("/.git/index.lock behind", try change(fixture.changes(), fixture.place.path, fixture.place.workspaces))
    }
    XCTAssertEqual(fixture.text("README.md"), "changed\n", "What was moved away is back")
    XCTAssertEqual(fixture.text("folder/new"), "new\n")
  }

  func testOnlyAGrantedCheckoutIsChanged() throws {
    let other = URL(fileURLWithPath: canonicalPath(try makeTemporaryDirectory(prefix: "RepositoryWriterOutside")))
    defer { try? FileManager.default.removeItem(at: other) }
    try initializeRepository(at: other)
    try Data("changed\n".utf8).write(to: other.appendingPathComponent("README.md"))
    let file = ChangedFile(path: "README.md", kind: .modified)
    assertRefuses("isn’t in a configured workspace", try fixture.writer.stage([file], at: other.path, in: [fixture.workspace]))
    assertRefuses("isn’t a Git repository", try fixture.writer.stage([file], at: fixture.root.path, in: [fixture.workspace]))

    // Git would answer for the repository further up.
    let broken = fixture.url("broken")
    try FileManager.default.createDirectory(at: broken.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try fixture.write("changed\n", to: "broken/README.md")
    assertRefuses("not a git repository", try fixture.writer.stage([file], at: broken.path, in: [fixture.workspace]))
    try fixture.remove("broken")

    // A variable that names another repository doesn’t lead there.
    try fixture.write("changed\n", to: "README.md")
    let environment = ["GIT_DIR": other.appendingPathComponent(".git").path, "GIT_WORK_TREE": other.path]
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
      environment: fixtureRuntime.environment.merging(environment) { $1 })
    _ = try RepositoryWriter(runtime: runtime).stage([file], at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), ["M  README.md"])
    XCTAssertEqual(try fixtureGit(["status", "--porcelain"], at: other), Data(" M README.md\n".utf8))
  }

  // MARK: Discarding

  func testDiscardedFilesComeBackAsTheyWere() throws {
    try fixture.write(lines(1...3), to: "changed")
    try fixture.write(lines(1...3), to: "deleted/file")
    try fixture.write(lines(1...3), to: "partly staged")
    try fixture.commit("Before")
    try fixture.write(Data([0, 0xFF, 0x0A]), to: "changed")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url("changed").path)
    try fixture.remove("deleted")
    try fixture.write("staged\n", to: "partly staged")
    try runGit(["add", "partly staged"], at: fixture.repository)
    try fixture.write("later\n", to: "partly staged")
    try fixture.write("new\n", to: "new")
    try fixture.write("x\n", to: "folder/deeper/x")
    try FileManager.default.createSymbolicLink(atPath: fixture.url("link").path, withDestinationPath: "nowhere")
    let before = try fixture.status()

    let change = try fixture.discard("changed", "deleted/file", "partly staged", "new", "folder/", "link")
    XCTAssertEqual(try fixture.status(), ["M  partly staged"])
    XCTAssertEqual(fixture.text("changed"), lines(1...3))
    XCTAssertFalse(FileManager.default.isExecutableFile(atPath: fixture.url("changed").path))
    XCTAssertEqual(fixture.text("deleted/file"), lines(1...3))
    XCTAssertEqual(fixture.text("partly staged"), "staged\n")
    XCTAssertEqual(try fixture.contentsOfStore().count, 1)

    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), before)
    XCTAssertEqual(try Data(contentsOf: fixture.url("changed")), Data([0, 0xFF, 0x0A]))
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: fixture.url("changed").path))
    XCTAssertEqual(fixture.text("partly staged"), "later\n")
    XCTAssertEqual(fixture.text("folder/deeper/x"), "x\n")
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.url("link").path), "nowhere")
    XCTAssertEqual(try fixture.contentsOfStore(), [])
  }

  func testUndoingADiscardKeepsWhatWasWrittenSince() throws {
    try fixture.write("mine\n", to: "README.md")
    try fixture.write("mine\n", to: "new")
    let tracked = try fixture.discard("README.md")
    let new = try fixture.discard("new")
    try fixture.write("theirs\n", to: "README.md")
    try fixture.write("theirs\n", to: "new")
    assertRefuses("README.md has changed since", try fixture.undo(tracked))
    assertRefuses("new has changed since", try fixture.undo(new))
    XCTAssertEqual(fixture.text("README.md"), "theirs\n")
    XCTAssertEqual(fixture.text("new"), "theirs\n")
    try fixture.remove("new")
    try fixture.undo(new)
    XCTAssertEqual(fixture.text("new"), "mine\n")
  }

  func testUndoingADiscardKeepsWhatIsNoLongerAmongTheChanges() throws {
    for name in ["committed", "taken out/file", "ignored", "deleted"] { try fixture.write("old\n", to: name) }
    try fixture.commit("Before")
    for name in ["committed", "taken out/file", "ignored"] { try fixture.write("mine\n", to: name) }
    try fixture.remove("deleted")
    let changes = try ["committed", "taken out/file", "ignored", "deleted"].map { ($0, try fixture.discard($0)) }
    for (name, _) in changes { try fixture.write("theirs\n", to: name) }
    try runGit(["rm", "--quiet", "--cached", "taken out/file", "ignored"], at: fixture.repository)
    try fixture.write("/ignored\n", to: ".git/info/exclude")
    try runGit(["commit", "--quiet", "-m", "Theirs", "committed", "deleted"], at: fixture.repository)
    XCTAssertEqual(try fixture.changes().filter { !$0.isStaged }.map(\.path), ["taken out/"])
    for (name, change) in changes {
      assertRefuses("\(name) has changed since", try fixture.undo(change))
      XCTAssertEqual(fixture.text(name), "theirs\n")
    }
  }

  func testUndoingADiscardKeepsAFileThatIsNowInPlaceOfItsFolder() throws {
    try fixture.write("mine\n", to: "folder/new")
    let change = try fixture.discard("folder/")
    try fixture.write("theirs\n", to: "folder")
    assertRefuses("folder/new has changed since", try fixture.undo(change))
    XCTAssertEqual(fixture.text("folder"), "theirs\n")
  }

  func testWhatGitIgnoresInANewFolderStays() throws {
    try fixture.write(".env\n/folder/trees/\n", to: ".git/info/exclude")
    try fixture.write("new\n", to: "folder/deeper/new")
    try fixture.write("new\n", to: "folder/only new/new")
    try fixture.write("secret\n", to: "folder/deeper/.env")
    try runGit(["worktree", "add", "--quiet", "-b", "tree", "folder/trees/tree"], at: fixture.repository)
    try fixture.write("work\n", to: "folder/trees/tree/work")
    XCTAssertEqual(try fixture.changes().map(\.path), ["folder/"])
    let change = try fixture.discard("folder/")
    XCTAssertEqual(try fixture.changes(), [])
    XCTAssertNil(fixture.text("folder/deeper/new"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url("folder/only new").path), "Nothing is left in it")
    XCTAssertEqual(fixture.text("folder/deeper/.env"), "secret\n")
    XCTAssertEqual(fixture.text("folder/trees/tree/work"), "work\n")
    try fixture.undo(change)
    XCTAssertEqual(fixture.text("folder/deeper/new"), "new\n")
    XCTAssertEqual(fixture.text("folder/only new/new"), "new\n")
    XCTAssertEqual(try fixture.changes().map(\.path), ["folder/"])
  }

  func testDiscardingNeverClearsAwayWhatIsInThePlaceOfAFile() throws {
    for name in ["folder/file", "file"] { try fixture.write("old\n", to: name) }
    try fixture.commit("Before")
    try fixture.remove("folder")
    try fixture.write("not in Git\n", to: "folder")
    try fixture.remove("file")
    try fixture.write("not in Git\n", to: "file/inside")
    assertRefuses("Something else is where folder/file was", try fixture.discard("folder/file"))
    assertRefuses("Something else is where file was", try fixture.discard("file"))
    XCTAssertEqual(fixture.text("folder"), "not in Git\n")
    XCTAssertEqual(fixture.text("file/inside"), "not in Git\n")
  }

  func testAConflictAndARepositoryInPlaceOfAFileAreNotDiscarded() throws {
    try initializeRepository(at: fixture.url("module"))
    try runGit(["-c", "advice.addEmbeddedRepo=false", "add", "module"], at: fixture.repository)
    try fixture.commit("Before")
    try runGit(["commit", "-q", "--allow-empty", "-m", "More"], at: fixture.url("module"))
    assertRefuses("module is a repository of its own", try fixture.discard("module"))
    XCTAssertEqual(fixture.text("module/README.md"), "initial\n")

    try fixture.makeConflict()
    let marked = fixture.text("README.md")
    assertRefuses("README.md is in a conflict", try fixture.discard("README.md"))
    assertRefuses("only be changed as a whole", try fixture.moveLines(["side"], in: "README.md"))
    XCTAssertEqual(fixture.text("README.md"), marked)
  }

  func testAFileThatGitWasOnlyToldAboutIsDiscardedLikeANewOne() throws {
    try fixture.write(lines(1...9), to: "old")
    try fixture.commit("Before")
    try fixture.write("new\n", to: "new")
    try FileManager.default.moveItem(at: fixture.url("old"), to: fixture.url("moved"))
    try runGit(["add", "--intent-to-add", "new", "moved"], at: fixture.repository)
    XCTAssertEqual(try fixture.changes().map(\.kind), [.renamed, .added])
    let change = try fixture.writer.discard(fixture.changes(), at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), [])
    XCTAssertEqual(fixture.text("old"), lines(1...9))
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), [" A moved", " A new", " D old"])
    XCTAssertEqual(fixture.text("moved"), lines(1...9))

    // One of two is gone by then, so that Git can only be told about the other.
    try fixture.write("kept\n", to: "kept")
    try runGit(["add", "--intent-to-add", "kept"], at: fixture.repository)
    let listed = try ["new", "kept"].map { try fixture.change($0) }
    try FileManager.default.removeItem(at: fixture.url("new"))
    try fixture.undo(fixture.writer.discard(listed, at: fixture.place.path, in: fixture.place.workspaces))
    XCTAssertEqual(try fixture.status(), [" A kept", " A moved", " D old"])
  }

  func testADiscardIsUndoneAlsoWhenGitCanNotBeToldAboutAFileAgain() throws {
    try fixture.write("new\n", to: "new")
    try runGit(["add", "--intent-to-add", "new"], at: fixture.repository)
    let change = try fixture.writer.discard(fixture.changes(), at: fixture.place.path, in: fixture.place.workspaces)
    let busy = fixture.writer.answering { $0.contains("--intent-to-add") ? 128 : nil }
    try busy.undo(change, at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.status(), ["?? new"])
    XCTAssertEqual(fixture.text("new"), "new\n")
  }

  func testLinesWithOtherEndsInTheFolderThanInGitComeBackAsTheyWere() throws {
    let windows = { (text: String) in text.replacing("\n", with: "\r\n") }
    try fixture.write("* text eol=crlf\n", to: ".gitattributes")
    try fixture.write(windows(lines(1...30)), to: "file")
    try fixture.commit("Before")
    XCTAssertEqual(fixture.staged("file"), lines(1...30))
    let changed = windows(lines(1...30, changing: [3: "three", 25: "twenty-five"]))
    try fixture.write(changed, to: "file")
    let stagedLines = try fixture.moveLines(["3", "three"], in: "file")
    XCTAssertEqual(fixture.staged("file"), lines(1...30, changing: [3: "three"]))
    XCTAssertEqual(fixture.text("file"), changed)
    try fixture.undo(stagedLines)
    let discarded = try fixture.moveLines(["3", "three"], in: "file", discarding: true)
    XCTAssertEqual(fixture.text("file"), windows(lines(1...30, changing: [25: "twenty-five"])))
    try fixture.undo(discarded)
    XCTAssertEqual(fixture.text("file"), changed)
  }

  func testNothingIsTouchedThroughALinkInPlaceOfAFolder() throws {
    try fixture.write("one\n", to: "folder/file")
    try fixture.commit("Before")
    try fixture.write("two\n", to: "folder/file")
    let file = try fixture.change("folder/file")
    let discarded = try fixture.discard("folder/file")
    let outside = fixture.root.appendingPathComponent("outside")
    try FileManager.default.moveItem(at: fixture.url("folder"), to: outside)
    try FileManager.default.createSymbolicLink(at: fixture.url("folder"), withDestinationURL: outside)
    assertRefuses("folder/file has changed since", try fixture.undo(discarded))
    XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("file"), encoding: .utf8), "one\n")
    try Data("two\n".utf8).write(to: outside.appendingPathComponent("file"))
    assertRefuses(
      "Something else is where folder/file was", try fixture.writer.discard([file], at: fixture.place.path, in: fixture.place.workspaces))
    XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("file"), encoding: .utf8), "two\n")
  }

  func testADiscardedFileDoesNotComeBackThroughALink() throws {
    try fixture.write("new\n", to: "folder/inner/new")
    let change = try fixture.discard("folder/")
    let outside = fixture.root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("inner"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: fixture.url("folder"), withDestinationURL: outside)
    assertRefuses("folder/inner/new has changed since", try fixture.undo(change))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.appendingPathComponent("inner").path), [])
    try OwnedDirectory.open(path: fixture.repository.path).removeEmptyDirectories(above: "folder/inner/new")
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("inner").path), "Only folders of the checkout go")
  }

  func testLinesAreDiscardedAndComeBack() throws {
    try fixture.write(lines(1...30), to: "file")
    try fixture.commit("Before")
    let changed = lines(1...30, changing: [3: "three", 25: "twenty-five\ntwenty-six"])
    try fixture.write(changed, to: "file")
    let line = try fixture.moveLines(["twenty-five"], in: "file", hunk: 1, discarding: true)
    XCTAssertEqual(fixture.text("file"), lines(1...30, changing: [3: "three", 25: "twenty-six"]))
    let hunk = try fixture.moveLines(["3", "three"], in: "file", discarding: true)
    XCTAssertEqual(fixture.text("file"), lines(1...30, changing: [25: "twenty-six"]))
    try fixture.undo(hunk)
    try fixture.undo(line)
    XCTAssertEqual(fixture.text("file"), changed)

    let again = try fixture.moveLines(["3", "three"], in: "file", discarding: true)
    try fixture.write("theirs\n", to: "file")
    assertRefuses("file has changed since", try fixture.undo(again))
    XCTAssertEqual(fixture.text("file"), "theirs\n")

    let all = try fixture.moveLines(Set(lines(1...30).split(separator: "\n").map(String.init) + ["theirs"]), in: "file", discarding: true)
    XCTAssertEqual(fixture.text("file"), lines(1...30))
    try fixture.undo(all)
    XCTAssertEqual(fixture.text("file"), "theirs\n")
  }

  func testLinesDoNotComeBackInAnotherPlaceThatLooksTheSame() throws {
    let block = lines(1...9)
    try fixture.write(block, to: "file")
    try fixture.commit("Before")
    try fixture.write(lines(1...9, changing: [1: "one", 5: "five"]), to: "file")
    let change = try fixture.moveLines(["5", "five"], in: "file", discarding: true)
    try fixture.write(lines(1...9, changing: [1: "one", 5: "their five"]) + lines(20...40) + block, to: "file")
    let theirs = fixture.text("file")
    assertRefuses("file has changed since", try fixture.undo(change))
    XCTAssertEqual(fixture.text("file"), theirs)
  }

  func testDiscardedFilesOfAWorktreeWaitWithItAndOnlyForAWhile() throws {
    let worktree = fixture.root.appendingPathComponent("tree")
    try runGit(["worktree", "add", "-q", "-b", "tree", worktree.path], at: fixture.repository)
    let store = fixture.url(".git/worktrees/tree/" + DiscardedFiles.folderName)
    for (name, age) in [("old", DiscardedFiles.lifetime + 60), ("recent", DiscardedFiles.lifetime - 60)] {
      let folder = store.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
      try FileManager.default.setAttributes([.modificationDate: fixtureRuntime.now().addingTimeInterval(-age)], ofItemAtPath: folder.path)
    }
    let file = worktree.appendingPathComponent("README.md")
    try Data("changed\n".utf8).write(to: file)
    let change = try fixture.writer.discard([ChangedFile(path: "README.md", kind: .modified)], at: worktree.path, in: [fixture.workspace])
    let names = try FileManager.default.contentsOfDirectory(atPath: store.path)
    XCTAssertEqual(names.count, 2)
    XCTAssertTrue(names.contains("recent"))
    let kept = try XCTUnwrap(names.first { $0 != "recent" })
    XCTAssertEqual(try Data(contentsOf: store.appendingPathComponent(kept + "/README.md")), Data("changed\n".utf8))
    try fixture.writer.undo(change, at: worktree.path, in: [fixture.workspace])
    XCTAssertEqual(try Data(contentsOf: file), Data("changed\n".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.path), ["recent"])
  }

  // MARK: Commits

  func testACommitHasWhatIsStagedAndCanBeUndone() throws {
    let first = try fixture.hash("HEAD")
    try fixture.write("changed\n", to: "README.md")
    try fixture.write("new\n", to: "new")
    _ = try fixture.stage("README.md")
    let change = try XCTUnwrap(fixture.write(commit: "#1 Subject\n\nA body"))
    XCTAssertEqual(try fixture.details(fixture.hash("HEAD")).message, "#1 Subject\n\nA body")
    XCTAssertEqual(try fixture.details(fixture.hash("HEAD")).files.map(\.path), ["README.md"])
    XCTAssertEqual(try fixture.status(), ["?? new"])

    try fixture.undo(change)
    XCTAssertEqual(try fixture.hash("main"), first)
    XCTAssertEqual(try fixture.status(), ["M  README.md", "?? new"])
    assertRefuses("Another commit is checked out", try fixture.undo(change))
  }

  func testTheLastCommitCanBeChangedUntilItIsOnARemote() throws {
    try fixture.write("one\n", to: "one")
    let last = try fixture.commit("Last")
    try fixture.write("two\n", to: "two")
    _ = try fixture.stage("two")
    let change = try XCTUnwrap(fixture.write(commit: "Better", amending: last))
    XCTAssertEqual(try fixture.history().commits.map(\.subject), ["Better", "Initial commit"])
    XCTAssertEqual(try fixture.details(fixture.hash("HEAD")).files.map(\.path), ["one", "two"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.hash("HEAD"), last)
    XCTAssertEqual(try fixture.status(), ["A  two"])

    try runGit(["update-ref", "refs/remotes/origin/main", last], at: fixture.repository)
    assertRefuses("on a remote already", try fixture.write(commit: "Better", amending: last))
    let pushed = try XCTUnwrap(fixture.write(commit: "Next"))
    try runGit(["update-ref", "refs/remotes/origin/main", "HEAD"], at: fixture.repository)
    assertRefuses("on a remote already", try fixture.undo(pushed))
    XCTAssertEqual(try fixture.history().commits.first?.subject, "Next")
  }

  func testOnlyCommitsWhereTheUserSawIt() throws {
    let last = try fixture.hash("HEAD")
    try fixture.write("new\n", to: "README.md")
    _ = try fixture.stage("README.md")
    let commit = { (last: String?, branch: String?) in
      try self.fixture.writer.commit("Mine", amending: last, on: branch, at: self.fixture.place.path, in: self.fixture.place.workspaces)
    }
    assertRefuses("main is checked out here by now, and not side", try commit(nil, "side"))
    assertRefuses("main is checked out here by now, and not a commit", try commit(nil, nil))
    try runGit(["switch", "-q", "--detach"], at: fixture.repository)
    assertRefuses("No branch is checked out here by now, and not main", try commit(nil, "main"))
    XCTAssertNotNil(try commit(nil, nil))
    assertRefuses("There is another commit by now", try commit(last, nil))
    XCTAssertEqual(try fixture.history().commits.map(\.subject), ["Mine", "Initial commit"])
  }

  func testTheFirstCommitCanBeUndone() throws {
    try runGit(["checkout", "-q", "--orphan", "new"], at: fixture.repository)
    let change = try XCTUnwrap(fixture.write(commit: "First"))
    XCTAssertEqual(try fixture.history().commits.map(\.subject), ["First"])
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), ["A  README.md"])
    XCTAssertThrowsError(try fixture.hash("new"))
  }

  func testACommitIsUndoneOnlyOnItsOwnBranch() throws {
    try fixture.write("changed\n", to: "README.md")
    _ = try fixture.stage("README.md")
    let change = try XCTUnwrap(fixture.write(commit: "On main"))
    let commit = try fixture.hash("HEAD")
    try runGit(["checkout", "-q", "-b", "other"], at: fixture.repository)
    assertRefuses("Another commit is checked out", try fixture.undo(change))
    XCTAssertEqual(try fixture.hash("other"), commit)
  }

  func testACommitThatEndsAMergeHasNoWayBack() throws {
    try fixture.makeConflict()
    assertRefuses("unmerged files", try fixture.write(commit: "Too early"))
    try fixture.write("solved\n", to: "README.md")
    _ = try fixture.stage("README.md")
    XCTAssertNil(try fixture.write(commit: "Merge side"))
    XCTAssertEqual(try fixture.history().commits.first?.parents.count, 2)
  }

  func testNothingToCommitAndAHookThatObjectsSayWhy() throws {
    assertRefuses("nothing to commit", try fixture.write(commit: "Empty"))
    try fixture.write("changed\n", to: "README.md")
    _ = try fixture.stage("README.md")
    try fixture.addHook("pre-commit", "echo 'Line 3 is too long'; exit 1")
    assertRefuses("Line 3 is too long", try fixture.write(commit: "Blocked"))
    XCTAssertEqual(try fixture.status(), ["M  README.md"])
  }

  func testAProgramThatAHookLeavesRunningDoesNotHideTheCommit() throws {
    try fixture.write("changed\n", to: "README.md")
    _ = try fixture.stage("README.md")
    try fixture.addHook("post-commit", "sleep 4 &")
    let change = try XCTUnwrap(fixture.write(commit: "Done"))
    XCTAssertEqual(try fixture.history().commits.first?.subject, "Done")
    try fixture.undo(change)
    XCTAssertEqual(try fixture.status(), ["M  README.md"])
  }

  func testACommitThatSomebodyElseMakesMeanwhileIsNotTakenForOurs() throws {
    try fixture.write("changed\n", to: "README.md")
    _ = try fixture.stage("README.md")
    let theirs = "git update-ref HEAD $(git -c user.name=Other -c user.email=other@example.com commit-tree -p HEAD -m Theirs HEAD^{tree})"
    try fixture.addHook("pre-commit", theirs)
    assertRefuses("HEAD", try fixture.write(commit: "Ours"))
    XCTAssertEqual(try fixture.history().commits.first?.subject, "Theirs")
    XCTAssertEqual(try fixture.status(), ["M  README.md"])
    try fixture.addHook("pre-commit", "true")
    try fixture.addHook("post-commit", theirs)
    XCTAssertNil(try fixture.write(commit: "Ours"), "Undoing would take theirs off the branch")
    XCTAssertEqual(try fixture.history().commits.prefix(3).map(\.subject), ["Theirs", "Ours", "Theirs"])
  }

  func testADiscardedFileWithAFilterOfTheUsersComesBack() throws {
    let writer = try fixture.writer(configuration: "[filter \"upper\"]\n  clean = tr a-z A-Z\n  smudge = tr A-Z a-z\n")
    let place = fixture.place
    try fixture.write("file filter=upper\n", to: ".gitattributes")
    try fixture.write("old\n", to: "file")
    _ = try writer.stage(fixture.changes(), at: place.path, in: place.workspaces)
    _ = try writer.commit("Before", on: "main", at: place.path, in: place.workspaces)
    try fixture.write("new\n", to: "file")
    let change = try writer.discard([fixture.change("file")], at: place.path, in: place.workspaces)
    XCTAssertEqual(fixture.text("file"), "old\n")
    try writer.undo(change, at: place.path, in: place.workspaces)
    XCTAssertEqual(fixture.text("file"), "new\n")
  }

  func testUndoingADiscardDoesNotMindAFileThatWasOnlyTouched() throws {
    try fixture.write("new\n", to: "README.md")
    let change = try fixture.discard("README.md")
    try fixture.write("initial\n", to: "README.md")
    try fixture.undo(change)
    XCTAssertEqual(fixture.text("README.md"), "new\n")
  }

  func testTheUsersOwnConfigurationCounts() throws {
    let writer = try fixture.writer(configuration: "[user]\n  name = From Home\n  email = home@example.com\n")
    for key in ["user.name", "user.email"] { try runGit(["config", "--unset", key], at: fixture.repository) }
    try fixture.write("changed\n", to: "README.md")
    _ = try fixture.stage("README.md")
    _ = try writer.commit("By me", on: "main", at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(try fixture.details(fixture.hash("HEAD")).author, "From Home")
  }

  func testLinesWhoseEndsGitChangesForTheUserAreNotTakenApart() throws {
    try fixture.write(lines(1...9), to: "file")
    try fixture.commit("Before")
    let changed = lines(1...9, changing: [1: "one", 9: "nine"])
    let stage = { [self] (setting: String) in
      let file = try fixture.change("file")
      return try fixture.writer(configuration: "[core]\n  autocrlf = \(setting)\n").moveLines(
        [0, 1], of: fixture.hunks(file)[0], in: file, at: fixture.place.path, in: fixture.place.workspaces)
    }
    try fixture.write(changed.replacing("\n", with: "\r\n"), to: "file")
    assertRefuses("Git changes the ends of the lines in file", try stage("true"))
    try fixture.undo(stage("false"))
    try fixture.write(changed, to: "file")
    _ = try stage("input")
    XCTAssertEqual(fixture.staged("file"), lines(1...9, changing: [1: "one"]), "There is nothing to change in these")
  }

  func testLinesOfAFileWithAFilterOfTheUsersAreNotTakenApart() throws {
    try fixture.write(lines(1...9), to: "file")
    try fixture.commit("Before")
    try fixture.write("file filter=upper\n", to: ".gitattributes")
    try fixture.write(lines(1...9, changing: [1: "one", 9: "nine"]), to: "file")
    let file = try fixture.change("file")
    let hunk = try fixture.hunks(file)[0]
    let move = { (writer: RepositoryWriter) in
      try writer.moveLines([0, 1], of: hunk, in: file, at: self.fixture.place.path, in: self.fixture.place.workspaces)
    }
    let writer = try fixture.writer(configuration: "[filter \"upper\"]\n  clean = tr a-z A-Z\n")
    assertRefuses("file goes through the filter “upper”", try move(writer))
    _ = try writer.stage([file], at: fixture.place.path, in: fixture.place.workspaces)
    XCTAssertEqual(fixture.staged("file"), lines(1...9, changing: [1: "ONE", 9: "NINE"]))
    try runGit(["reset", "--quiet"], at: fixture.repository)
    _ = try move(fixture.writer)
    XCTAssertEqual(fixture.staged("file"), lines(1...9, changing: [1: "one"]), "Nobody has a filter of that name")
  }
}

private extension ReaderFixture {
  func contentsOfStore() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url(".git/" + DiscardedFiles.folderName).path)
  }

  /// Leaves the checkout in the middle of a merge, with both sides of `README.md` in it.
  func makeConflict() throws {
    try runGit(["checkout", "-q", "-b", "side"], at: repository)
    try write("side\n", to: "README.md")
    try commit("Side")
    try runGit(["checkout", "-q", "main"], at: repository)
    try write("main\n", to: "README.md")
    try commit("Main")
    XCTAssertThrowsError(try runGit(["merge", "side"], at: repository))
  }

  func addHook(_ name: String, _ script: String) throws {
    let hook = url(".git/hooks/" + name)
    try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
  }
}
