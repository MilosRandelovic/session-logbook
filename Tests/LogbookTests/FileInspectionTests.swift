import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

final class CodeColoringTests: XCTestCase {
  private func tokens(_ line: String, in path: String) throws -> [String] {
    try XCTUnwrap(CodeLanguage(path: path), path).tokens(in: line).map { "\($0.token) \(line[$0.range])" }
  }

  func testTellsKeywordsStringsNumbersAndCommentsApart() throws {
    XCTAssertEqual(
      try tokens(#"  let name = "a \"let\" b" + other2 // let it"#, in: "a/b.swift"),
      ["keyword let", #"string "a \"let\" b""#, "comment // let it"])
    XCTAssertEqual(
      try tokens("return 1_000.5 /* one */ * 0xFF", in: "x.ts"), ["keyword return", "number 1_000.5", "comment /* one */", "number 0xFF"])
    XCTAssertEqual(try tokens("return 1", in: "x.JS"), ["keyword return", "number 1"])
    XCTAssertEqual(try tokens("url: http://host # note", in: "config.yml"), ["comment # note"])
    XCTAssertEqual(try tokens("echo ${name#x} 'it # is'", in: "run.sh"), ["string 'it # is'"])
    XCTAssertEqual(try tokens("see http://host", in: "x.c"), [])
    XCTAssertEqual(try tokens("SELECT 'a' -- all", in: "q.sql"), ["keyword SELECT", "string 'a'", "comment -- all"])
    XCTAssertEqual(try tokens(#"<a b="c"> <!-- d --> <e>"#, in: "x.html"), [#"string "c""#, "comment <!-- d -->"])
    XCTAssertEqual(try tokens("FROM x # y", in: "Dockerfile"), ["comment # y"])
    XCTAssertEqual(try tokens("* { margin: 0 } // all", in: "x.css"), ["number 0", "comment // all"], "It selects everything")
    XCTAssertEqual(try tokens(" * all of it", in: "x.css"), ["comment * all of it"])
    XCTAssertEqual(try tokens("a { background: url(//host/b) }", in: "x.css"), [])
  }

  func testALineInsideALongCommentIsAComment() throws {
    XCTAssertEqual(try tokens(" * let it be", in: "x.js"), ["comment * let it be"])
    XCTAssertEqual(try tokens("  */ return", in: "x.js"), ["comment */", "keyword return"])
    XCTAssertEqual(try tokens("  *", in: "x.js"), ["comment *"])
    XCTAssertEqual(try tokens("*pointer = 1", in: "x.c"), ["number 1"])
    XCTAssertEqual(try tokens("/* open", in: "x.c"), ["comment /* open"])
    XCTAssertEqual(try tokens("\"open \\", in: "x.c"), ["string \"open \\"])
  }

  func testLeavesOtherFilesAlone() {
    for path in ["README.md", "notes", "swift", "a.unknown", "folder.swift/notes"] { XCTAssertNil(CodeLanguage(path: path), path) }
  }

  func testMarksEveryPlaceInUpperOrLowerCase() {
    let marked = { (searched: String?) in
      let text = AttributedString(code: "Keys and keys", in: nil).marking(searched)
      return text.runs.filter { $0.backgroundColor != nil }.map { String(text[$0.range].characters) }
    }
    XCTAssertEqual(marked("KEYS"), ["Keys", "keys"])
    XCTAssertEqual(marked("none"), [])
    XCTAssertEqual(marked(""), [])
    XCTAssertEqual(marked(nil), [])
  }

  func testALineIsCutWhereNobodyReadsOn() {
    XCTAssertEqual("let a".shownLine, "let a")
    XCTAssertEqual(String(repeating: "é", count: 2_000).shownLine.count, 2_000)
    let long = String(repeating: "ab", count: 500_000).shownLine
    XCTAssertEqual(long.count, 2_001)
    XCTAssertTrue(long.hasSuffix("ab…"))
  }

  func testSaysWhereSomethingWasFoundUnlessTheRowShowsIt() {
    let reason = { (subject: String, text: String, scope: HistoryQuery.Scope, paths: Set<String>, contents: Set<String>) in
      let commit = Commit(id: "abcdef1", parents: [], subject: subject, author: "Ann", authoredAt: Date(timeIntervalSince1970: 0))
      return HistoryMatches.Match(commit: commit, paths: paths, contents: contents).reason(for: .init(text, in: scope))
    }
    XCTAssertNil(reason("Add keys", "KEYS", .everything, ["keys"], ["a"]))
    XCTAssertNil(reason("Add", "ann", .everything, [], []))
    XCTAssertEqual(reason("Add", "keys", .everything, ["keys"], ["a", "b"]), "in the contents of 2 files")
    XCTAssertEqual(reason("Add", "keys", .paths, ["keys"], []), "in the path of 1 file")
    XCTAssertEqual(reason("Add", "keys", .messages, [], []), "in the message")
    XCTAssertEqual(reason("Add", "@host", .authors, [], []), "in the author’s address")
    XCTAssertNil(reason("Add", "ABCDEF", .everything, [], []))
  }

  func testSaysHowMuchWasFound() {
    let matches = [HistoryMatches.Match(commit: Commit(id: "a", parents: [], subject: "", author: "", authoredAt: Date()))]
    XCTAssertEqual(HistoryMatches(matches: matches).summary, "1 commit")
    XCTAssertEqual(HistoryMatches(matches: matches, hasMore: true).summary, "The newest 1 commits")
    XCTAssertEqual(
      HistoryMatches(matches: [], missesContents: true).summary, "0 commits, without contents, which couldn’t be searched here")
  }

  func testWhatIsStagedSaysHowTheLastCommitHasAFile() {
    let inspection = { (kind: ChangedFile.Kind, staged: ChangedFile) in
      let file = ChangedFile(path: "new", kind: kind)
      return ChangesBrowser.Source.workingTree("/r").inspection(of: file, among: [staged, file])
    }
    let renamed = ChangedFile(path: "new", previousPath: "old", kind: .renamed, isStaged: true)
    XCTAssertEqual(inspection(.modified, renamed), FileInspection(file: .init(path: "new"), checkout: "/r", committedPath: "old"))
    XCTAssertNil(inspection(.deleted, renamed), "It isn’t there any more")
    XCTAssertNil(inspection(.modified, ChangedFile(path: "new", kind: .added, isStaged: true)), "No commit has it")
    let modified = ChangedFile(path: "new", kind: .modified, isStaged: true)
    XCTAssertNil(
      ChangesBrowser.Source.workingTree("/r").inspection(of: modified, among: [modified, ChangedFile(path: "new", kind: .deleted)]),
      "It was deleted after it was staged")
    let other = ChangedFile(path: "other", previousPath: "old", kind: .renamed, isStaged: true)
    XCTAssertEqual(inspection(.modified, other), FileInspection(file: .init(path: "new"), checkout: "/r"))
  }

  func testOnlyLinesThatComeFromCommitsAreBlamed() {
    let inspection = { (source: ChangesBrowser.Source, kind: ChangedFile.Kind) in
      source.inspection(of: ChangedFile(path: "a", kind: kind), among: [])?.file
    }
    XCTAssertEqual(inspection(.commit("c", at: "/r"), .added), .init(path: "a", commit: "c"))
    XCTAssertNil(inspection(.commit("c", at: "/r"), .deleted))
    XCTAssertEqual(inspection(.comparison("h", with: "main", at: "/r"), .modified), .init(path: "a", commit: "h"))
    XCTAssertEqual(inspection(.workingTree("/r"), .modified), .init(path: "a"))
    for kind in [ChangedFile.Kind.untracked, .added, .deleted, .conflicted] { XCTAssertNil(inspection(.workingTree("/r"), kind)) }
    XCTAssertNil(inspection(.stash(.init(id: "s", message: "", createdAt: Date()), at: "/r"), .modified))
  }
}

/// Searching the history of `app` and looking at a file of it line by line, in the window.
@MainActor final class FileInspectionTests: RepositoryWindowTestCase {
  private var tab: RepositoryTab { get throws { try XCTUnwrap(tabs.repositories.first) } }
  private var commits: [String] = []

  override func setUp() async throws {
    try await super.setUp()
    commits = try [("first\nsecond\n", "Add a guide"), ("first\nchanged\n", "Change it"), ("first\nchanged\nunknown keys\n", "Say more")]
      .map { text, message in
        try write(text, to: "guide.txt")
        try runGit(["add", "guide.txt"], at: URL(fileURLWithPath: app))
        try runGit(["commit", "-q", "-m", message], at: URL(fileURLWithPath: app))
        return try head()
      }
  }

  private func write(_ text: String, to name: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: app + "/" + name)) }
  private func head() throws -> String {
    try XCTUnwrap(GitOutput.line(from: try fixtureGit(["rev-parse", "HEAD"], at: URL(fileURLWithPath: app))))
  }

  private func show(_ section: RepositoryBrowser.Section) async throws {
    await model.rescan()
    open()
    tabs.browser.section = section
    tabs.open(try XCTUnwrap(model.repositories.first { $0.path == app }), at: app)
    try await window.waitFor("repository-section")
  }

  func testPicksTheFirstFileInWhichSomethingWasFound() async throws {
    try write("a\n", to: "a.txt")
    try write("keys\n", to: "b.txt")
    let browser = ChangesBrowser(reader: RepositoryReader(runtime: fixtureRuntime))
    let workspaces = model.workspaces
    await browser.load(.workingTree(app), finding: ["b.txt"], in: workspaces)
    XCTAssertEqual(browser.file?.path, "b.txt")
    browser.pickedFile = .init(path: "a.txt")
    XCTAssertEqual(browser.file?.path, "a.txt")
  }

  func testSearchesTheHistoryAndShowsWhatWasFound() async throws {
    try await show(.history)
    try await window.waitFor("history-\(commits[2])")
    try tab.browser.searchedText = " UNKNOWN keys "
    try await window.waitFor("found-\(commits[2])")
    XCTAssertNil(window.element("found-\(commits[1])"))
    try await waitUntil { self.window.text(of: "search-summary") == ["1 commit"] }
    try await window.waitFor("guide.txt, modified, has what you search for")
    try tab.browser.searchScope = .messages
    try await waitUntil { self.window.element("found-\(self.commits[2])") == nil }
    try await waitUntil { self.window.outline.contains("No Results") }
    try tab.browser.searchedText = "guide"
    try await window.press("found-\(commits[0])")
    try await window.waitFor("file-guide.txt")
    try tab.browser.searchedText = ""
    try await window.waitFor("history-\(commits[2])")
    XCTAssertTrue(window.isSelected("history-\(commits[0])"), "It stays picked")
  }

  func testAnotherRepositoryIsNotSearchedForTheSameText() async throws {
    let browser = RepositoryBrowser(runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime))
    let (first, second) = (entry("app"), entry("library"))
    browser.show(app, of: first)
    browser.searchedText = "keys"
    browser.inspections = [.init(file: .init(path: "a"), checkout: app)]
    browser.show(work, of: first)
    XCTAssertEqual(browser.query, .init("keys"))
    XCTAssertEqual(browser.inspections, [])
    browser.show(second.path, of: second)
    XCTAssertNil(browser.query)
  }

  func testSaysWhereEachLineComesFromAndWhatWasBefore() async throws {
    try write("first\nchanged\nunknown keys\nnew\n", to: "guide.txt")
    try await show(.changes)
    try await window.press("blame")
    try await window.press("blame-4")
    try await window.waitFor("Not committed yet")
    XCTAssertNil(window.element("show-commit"))
    try await window.press("blame-before")
    try await window.waitFor("guide.txt")
    try await waitUntil { self.window.text(of: "inspected-version") == ["as of \(self.commits[2].prefix(7))"] }
    try await window.press("blame-2")
    try await window.press("blame-before")
    try await waitUntil { self.window.text(of: "inspected-version") == ["as of \(self.commits[0].prefix(7))"] }
    try await window.waitFor("second")
    try await window.press("blame-1")
    try await window.waitFor("blame-before")
    XCTAssertFalse(window.isEnabled("blame-before"), "The file began there")
    try await window.press("close-inspection")
    try await waitUntil { self.window.text(of: "inspected-version") == ["as of \(self.commits[2].prefix(7))"] }
    try await window.press("blame-2")
    try await window.press("show-commit")
    try await waitUntil { self.window.isSelected("history-\(self.commits[1])") }
    XCTAssertNil(window.element("close-inspection"))
  }

  func testShowsTheHistoryOfOneFile() async throws {
    try write("other\n", to: "other.txt")
    try runGit(["add", "other.txt"], at: URL(fileURLWithPath: app))
    try runGit(["commit", "-q", "-m", "Other"], at: URL(fileURLWithPath: app))
    try await show(.changes)
    let other = try head()
    try tab.browser.inspections = [.init(file: .init(path: "guide.txt"), checkout: app)]
    try await window.press("History of This File")
    try await window.waitFor("file-commit-\(commits[2])")
    XCTAssertNil(window.element("file-commit-\(other)"))
    try await window.waitFor("unknown keys")
    try await window.press("file-commit-\(commits[1])")
    try await window.waitFor("second")
    try await window.choose("Show Commit", from: "file-commit-\(commits[0])")
    try await waitUntil { self.window.isSelected("history-\(self.commits[0])") }
  }

  func testARenamedFileHasItsHistoryBeforeTheRenameIsCommitted() async throws {
    try runGit(["mv", "guide.txt", "manual.txt"], at: URL(fileURLWithPath: app))
    try await show(.changes)
    try await window.press("blame")
    try await window.press("History of This File")
    try await window.moveKeyboard(to: "file-commit-\(commits[2])")
    window.press(.downArrow)
    try await waitUntil { self.window.isSelected("file-commit-\(self.commits[1])") }
    window.press(.returnKey)
    try await waitUntil { self.window.isSelected("history-\(self.commits[1])") }
  }

  func testACommitFurtherBackIsShownByItself() async throws {
    try await show(.history)
    try await window.waitFor("history-\(commits[2])")
    // A commit that no checkout has is missing in the history as an old one is.
    try runGit(["commit", "-q", "--amend", "-m", "Say less"], at: URL(fileURLWithPath: app))
    await model.rescan()
    try await waitUntil { self.window.element("history-\(self.commits[2])") == nil }
    try tab.browser.inspections = [.init(file: .init(path: "guide.txt"), checkout: app)]
    try await window.waitFor("close-inspection")
    try tab.browser.show(commit: commits[2])
    try await window.waitFor("found-\(commits[2])")
  }

  func testTheHistoryOfABranchIsReadAlsoWhenItIsAtTheSameCommit() async throws {
    try runGit(["branch", "same"], at: URL(fileURLWithPath: app))
    try await show(.history)
    try await window.waitFor("history-\(commits[2])")
    await model.rescan()
    let (tab, repository) = (try tab, try XCTUnwrap(model.repositories.first { $0.path == app }))
    await tab.browser.loadBranches(of: repository, in: model.workspaces)
    let branch = try XCTUnwrap(
      tab.browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository))?.first { $0.name == "same" })
    tab.show(.branch(branch.id), in: repository)
    try await waitUntil { tab.browser.history.subject?.place == branch.id }
    try await window.waitFor("history-\(commits[2])")
  }

  func testTheToolbarLeadsAwayFromAFile() async throws {
    try await show(.history)
    try tab.browser.inspections = [.init(file: .init(path: "guide.txt"), checkout: app)]
    try await window.waitFor("close-inspection")
    try await window.press("tool-commit")
    try await window.waitFor("Nothing to Commit")
  }
}
