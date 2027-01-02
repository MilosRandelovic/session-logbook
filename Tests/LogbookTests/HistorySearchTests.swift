import Foundation
import XCTest

@testable import LogbookCore

final class HistorySearchTests: XCTestCase {
  private var fixture: ReaderFixture!

  override func setUpWithError() throws { fixture = try ReaderFixture() }
  override func tearDown() { fixture.remove() }

  private func search(_ text: String, in scope: HistoryQuery.Scope = .everything, tips: [String] = ["HEAD"], limit: Int = 50) throws
    -> HistoryMatches
  { try fixture.reader.search(.init(text, in: scope), tips: tips, at: fixture.repository.path, in: [fixture.workspace], limit: limit) }

  private func subjects(_ text: String, in scope: HistoryQuery.Scope) throws -> [String] {
    try search(text, in: scope).matches.map(\.commit.subject)
  }

  /// The repository of the fixture has a first commit of its own.
  private func makeHistory() throws {
    try fixture.write("reads [keys]\n", to: "Sources/Config.swift")
    try fixture.commit("Add the configuration", at: "2026-12-21T10:01:00Z")
    try fixture.write("reads [keys]\nthrows Unknown Keys\n", to: "Sources/Config.swift")
    try fixture.write("about unknown keys\n", to: "docs/a*b.md")
    try fixture.commit("Read strictly", at: "2026-12-21T10:02:00Z")
    try runGit(
      ["-c", "user.name=Config Person", "commit", "-q", "--allow-empty", "-m", "Nothing\n\nAbout unknown keys."], at: fixture.repository)
  }

  func testFindsTextInMessagesAuthorsPathsAndContents() throws {
    try makeHistory()
    XCTAssertEqual(try subjects("UNKNOWN keys", in: .messages), ["Nothing"])
    XCTAssertEqual(try subjects("config p", in: .authors), ["Nothing"])
    XCTAssertEqual(try subjects("sources/conf", in: .paths), ["Read strictly", "Add the configuration"])
    XCTAssertEqual(try subjects("unknown keys", in: .contents), ["Read strictly"])
    XCTAssertEqual(try subjects("absent", in: .everything), [])
  }

  func testTakesEveryCharacterLiterally() throws {
    try makeHistory()
    XCTAssertEqual(try subjects("[keys]", in: .contents), ["Add the configuration"])
    XCTAssertEqual(try subjects("a*b", in: .paths), ["Read strictly"])
    XCTAssertEqual(try subjects("S*s", in: .paths), [])
    XCTAssertEqual(try subjects("C?nfig", in: .paths), [])
    XCTAssertEqual(try subjects("[C]onfig", in: .paths), [])
    XCTAssertEqual(try subjects(".othing", in: .messages), [])
    XCTAssertEqual(try subjects(".onfig Person", in: .authors), [])
    XCTAssertEqual(try subjects("--all", in: .contents), [])
  }

  func testEverythingSaysWhereTheTextWasFound() throws {
    try makeHistory()
    let found = try search("config")
    XCTAssertEqual(found.matches.map(\.commit.subject), ["Nothing", "Read strictly", "Add the configuration"], "The newest first")
    XCTAssertEqual(found.matches.map(\.paths), [[], ["Sources/Config.swift"], ["Sources/Config.swift"]])
    XCTAssertEqual(found.matches.map(\.contents), [[], [], []])
    XCTAssertEqual(try search("unknown keys").matches.map(\.contents), [[], ["Sources/Config.swift", "docs/a*b.md"]])
    XCTAssertFalse(found.hasMore)
    let newest = try search("config", limit: 2)
    XCTAssertEqual(newest.matches.count, 2)
    XCTAssertTrue(newest.hasMore)
  }

  func testFindsACommitByItsHashAndOnlyWhatTheTipsLeadTo() throws {
    try makeHistory()
    let hash = try fixture.hash("HEAD~1")
    XCTAssertEqual(try search(String(hash.prefix(8)).uppercased()).matches.map(\.id), [hash])
    XCTAssertEqual(try search(String(hash.prefix(8)), in: .messages).matches, [])
    XCTAssertEqual(try search("config", tips: ["HEAD~2", "gone"]).matches.map(\.commit.subject), ["Add the configuration"])
    XCTAssertEqual(try search("config", tips: []).matches, [])
    XCTAssertEqual(try search("").matches, [])
    // The name of a branch isn’t the beginning of a hash.
    try runGit(["branch", "cafe"], at: fixture.repository)
    XCTAssertEqual(try search("cafe").matches, [])
  }

  func testTheRestIsFoundWhenTheContentsTakeTooLong() throws {
    try makeHistory()
    var reader = fixture.reader
    let capture = reader.capture
    reader.capture = { query in
      if query.arguments.contains(where: { $0.hasPrefix("-S") }) { throw SubprocessError.timedOut("git") }
      return try capture(query)
    }
    let search = { [fixture] (scope: HistoryQuery.Scope) in
      try reader.search(.init("unknown keys", in: scope), tips: ["HEAD"], at: fixture!.repository.path, in: [fixture!.workspace], limit: 9)
    }
    let found = try search(.everything)
    XCTAssertEqual(found.matches.map(\.commit.subject), ["Nothing"])
    XCTAssertTrue(found.missesContents)
    var partial = fixture.reader
    partial.capture = { query in
      guard query.arguments.contains(where: { $0.hasPrefix("-S") }) else { return try capture(query) }
      return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("fatal: a blob is missing".utf8))
    }
    XCTAssertTrue(
      try partial.search(.init("unknown keys"), tips: ["HEAD"], at: fixture.repository.path, in: [fixture.workspace], limit: 9)
        .missesContents)
    assertRefuses("Timed out waiting for git", try search(.contents))
    reader.capture = { query in
      if query.arguments.contains(where: { $0.hasPrefix("--grep") }) { throw SubprocessError.timedOut("git") }
      return try capture(query)
    }
    assertRefuses("Timed out waiting for git", try search(.everything))
  }

  func testFindsAPathOnABranchWhoseChangeWasMergedAsItWas() throws {
    try fixture.write("one\n", to: "a.txt")
    try fixture.commit("Add", at: "2026-12-21T10:01:00Z")
    try runGit(["switch", "-q", "-c", "side"], at: fixture.repository)
    try fixture.write("two\n", to: "a.txt")
    try fixture.commit("On the side", at: "2026-12-21T10:02:00Z")
    try runGit(["switch", "-q", "main"], at: fixture.repository)
    try fixture.write("two\n", to: "a.txt")
    try fixture.commit("Here", at: "2026-12-21T10:03:00Z")
    try runGit(["merge", "-q", "--no-edit", "side"], at: fixture.repository)
    XCTAssertEqual(try subjects("a.txt", in: .paths), ["Here", "On the side", "Add"])
  }

  func testFollowsAFileThroughItsNames() throws {
    try fixture.write("one\ntwo\nthree\n", to: "old.txt")
    try fixture.commit("Add", at: "2026-12-21T10:01:00Z")
    try fixture.write("other\n", to: "other.txt")
    try fixture.commit("Other", at: "2026-12-21T10:02:00Z")
    try runGit(["mv", "old.txt", "new.txt"], at: fixture.repository)
    try fixture.commit("Rename", at: "2026-12-21T10:03:00Z")
    try fixture.write("one\ntwo\nfour\n", to: "new.txt")
    let head = try fixture.commit("Change", at: "2026-12-21T10:04:00Z")
    let history = { (commit: String, limit: Int) in
      try self.fixture.reader.history(
        ofFile: "new.txt", from: commit, at: self.fixture.repository.path, in: [self.fixture.workspace], limit: limit)
    }
    let commits = try history(head, 9)
    XCTAssertEqual(commits.map(\.commit.subject), ["Change", "Rename", "Add"])
    XCTAssertEqual(
      commits.map(\.files),
      [
        [.init(path: "new.txt", kind: .modified)], [.init(path: "new.txt", previousPath: "old.txt", kind: .renamed)],
        [.init(path: "old.txt", kind: .added)],
      ])
    XCTAssertEqual(try history(head, 1).map(\.commit.subject), ["Change"])
    assertRefuses("“HEAD” isn’t a commit.", try history("HEAD", 1))
  }

  // MARK: Blame

  private func blame(_ path: String, in commit: String? = nil) throws -> BlameResult {
    try fixture.reader.blame(.init(path: path, commit: commit), at: fixture.repository.path, in: [fixture.workspace])
  }

  private func described(_ result: BlameResult) -> [String] {
    guard case .text(let blame) = result else { return ["\(result)"] }
    return blame.sections.map {
      "\($0.firstLine) \($0.origin.commit == nil ? "now" : $0.origin.subject): " + $0.lines.joined(separator: "|")
    }
  }

  func testSaysWhichCommitEachLineComesFrom() throws {
    try fixture.write("one\ntwo\n\tthree\n", to: "old \"name\".txt")
    let first = try fixture.commit("First")
    try runGit(["mv", "old \"name\".txt", "new\tname.txt"], at: fixture.repository)
    try fixture.write("one\nTWO\n\tthree\n\n", to: "new\tname.txt")
    let second = try fixture.commit("Second")
    try fixture.write("one\nTWO\n\tthree\nnew\r\n", to: "new\tname.txt")

    XCTAssertEqual(described(try blame("new\tname.txt")), ["1 First: one", "2 Second: TWO", "3 First: \tthree", "4 now: new"])
    XCTAssertEqual(described(try blame("new\tname.txt", in: second)), ["1 First: one", "2 Second: TWO", "3 First: \tthree", "4 Second: "])
    guard case .text(let now) = try blame("new\tname.txt") else { return XCTFail("It is text") }
    XCTAssertEqual(
      now.sections.map(\.origin.previous),
      [nil, .init(path: "old \"name\".txt", commit: first), nil, .init(path: "new\tname.txt", commit: second)])
    XCTAssertEqual(described(try blame("old \"name\".txt", in: first)), ["1 First: one|two|\tthree"])
    XCTAssertEqual(now.sections[0].origin.author, "Logbook Tests")
  }

  func testDoesNotBlameWhatIsNotText() throws {
    try fixture.write(Data([0, 10, 1]), to: "picture")
    try fixture.write("", to: "empty")
    try fixture.commit("Add")
    XCTAssertEqual(try blame("picture"), .binary)
    XCTAssertEqual(described(try blame("empty")), [])
    assertRefuses("no such path", try blame("absent"))
    assertRefuses("“HEAD” isn’t a commit.", try blame("empty", in: "HEAD"))
    try fixture.write(String(repeating: "0123456789\n", count: 400_000), to: "long")
    try fixture.commit("Long")
    XCTAssertEqual(try blame("long"), .tooLarge)
  }

  func testReadsPathsInQuotationMarks() {
    for (quoted, path) in [
      ("plain", "plain"), (#""a\tb\"c\\d""#, "a\tb\"c\\d"), (#""\303\251\n""#, "é\n"), ("\"", "\""), (#""\001\r""#, "\u{1}\r"),
    ] { XCTAssertEqual(BlameParser.unquoted(quoted), path) }
  }

  func testRefusesWhatGitDoesNotWrite() {
    let hash = String(repeating: "a", count: 40)
    for text in [
      "\tline", "x 1 1 1\n", hash + " 1\n", hash + " 1 1 1\nsummary s\n\tline",
      hash + " 1 1 1\nauthor a\nauthor-time 1\nprevious x y\n\tline",
    ] { XCTAssertThrowsError(try BlameParser.blame(Data(text.utf8)), text) }
  }
}
