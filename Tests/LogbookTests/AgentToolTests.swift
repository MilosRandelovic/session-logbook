import Foundation
import XCTest

@testable import LogbookCore
@testable import LogbookMCP

/// The tools with which agents look at repositories, make worktrees and take part in reviews.
final class AgentToolTests: XCTestCase {
  private var fixture: ReaderFixture!
  private var store: LogbookStore!
  private let responses = MailboxResponses()
  private let date = TestDateProvider(fixtureRuntime.now())
  private var server: MCPServer!

  override func setUpWithError() throws {
    fixture = try ReaderFixture()
    try fixture.commit("Add")
    try runGit(["branch", "-M", "main"], at: fixture.repository)
    store = LogbookStore(
      runtime: fixtureRuntime.replacingNow { [date] in date() }, databaseURL: fixture.root.appendingPathComponent("database.sqlite3"))
    try configure()
    let responses = responses
    server = MCPServer(
      store: store, configuration: store.fixtureConfiguration, environment: [:], now: { [date] in date() },
      discovery: GitDiscovery(runtime: fixtureRuntime), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      writer: RepositoryWriter(runtime: fixtureRuntime), writeResponse: { responses.append($0) }, serverVersion: "test",
      channelEnabled: false, grokMonitorExecutable: nil, queueCodexMessage: nil)
  }
  override func tearDown() { fixture.remove() }

  private func configure() throws {
    let text = """
      version: 1
      workspaces:
        - name: personal
          root: \(fixture.root.path)
          defaults:
            worktrees: .trees
            protected: [main, release]
            remote: https://example.com/{name}.git
          repositories:
            - name: app
              checks: [make lint, make test]
            - gone

      """
    try Data(text.utf8).write(to: store.fixtureConfiguration.fileURL)
  }

  private func call(_ name: String, _ arguments: [String: Any] = [:]) throws -> (text: String, payload: [String: Any], isError: Bool) {
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
    server.process(line: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self))
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(responses.data.last)) as? [String: Any])
    let result = try XCTUnwrap(response["result"] as? [String: Any], "\(response)")
    let text = try XCTUnwrap((result["content"] as? [[String: String]])?.first?["text"])
    // The payload follows for clients that only read text.
    return (
      text.components(separatedBy: "\n")[0], result["structuredContent"] as? [String: Any] ?? [:], result["isError"] as? Bool ?? false
    )
  }

  private func repositories(_ arguments: [String: Any] = [:]) throws -> [[String: Any]] {
    try XCTUnwrap(call("list_repositories", arguments).payload["repositories"] as? [[String: Any]])
  }

  func testListsRepositoriesWithTheirRulesAndWhoUsesThem() throws {
    try fixture.write("a\n", to: "a.txt")
    let done = try registerWork(in: store, sessionID: "done", repositoryPath: fixture.repository.path, branch: "main", summary: "Done")
    _ = try store.update(id: done.id, status: .completed)
    let work = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main", summary: "Working")
    let listed = try repositories()
    XCTAssertEqual(listed.map { $0["name"] as? String }, ["app", "gone"])
    XCTAssertEqual(listed.map { $0["state"] as? String }, ["read", "absent"])
    XCTAssertEqual(listed[0]["workspace"] as? String, "personal")
    XCTAssertEqual(listed[0]["defaultBranch"] as? String, "main")
    XCTAssertEqual(listed[0]["worktreeFolder"] as? String, ".trees")
    XCTAssertEqual(listed[0]["protectedBranches"] as? [String], ["main", "release"])
    XCTAssertEqual(listed[0]["checks"] as? [String], ["make lint", "make test"])
    let checkouts = try XCTUnwrap(listed[0]["checkouts"] as? [[String: Any]])
    XCTAssertEqual(checkouts.map { $0["branch"] as? String }, ["main"])
    XCTAssertEqual(checkouts[0]["isMain"] as? Bool, true)
    XCTAssertEqual(checkouts[0]["changedFiles"] as? Int, 1)
    let claims = try XCTUnwrap(checkouts[0]["claims"] as? [[String: Any]])
    XCTAssertEqual(claims.map { $0["workId"] as? String }, [work.id])
    XCTAssertEqual(claims[0]["summary"] as? String, "Working")
  }

  /// A whole answer as agents get it, with names for what is different each time.
  private func wire(_ name: String, _ arguments: [String: Any] = [:], naming names: [(String, String)] = []) throws -> String {
    let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let text = String(decoding: try JSONSerialization.data(withJSONObject: call(name, arguments).payload, options: options), as: UTF8.self)
    return ([(fixture.root.path, "ROOT"), (fixture.root.path.replacing("/private/var", with: "/var"), "ROOT")] + names).reduce(text) {
      $0.replacing($1.0, with: $1.1)
    }
  }

  func testEveryFieldOfARepository() throws {
    let work = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main", summary: "Working")
    try fixture.write("a\n", to: "a.txt")
    let text = try String(contentsOf: store.fixtureConfiguration.fileURL, encoding: .utf8)
    try Data(text.replacing("    - gone\n", with: "").replacing("make test]", with: "make test]\n        remote: h:app").utf8).write(
      to: store.fixtureConfiguration.fileURL)
    try runGit(["config", "remote.origin.url", "/nowhere"], at: fixture.repository)
    try runGit(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/main", "main~1"], at: fixture.repository)
    try runGit(["branch", "--set-upstream-to", "origin/main"], at: fixture.repository)
    let names = [(work.id, "WORK"), (try fixture.hash("HEAD"), "HEAD")]
    XCTAssertEqual(
      try wire("list_repositories", naming: names),
      """
      {
        "count" : 1,
        "repositories" : [
          {
            "checkouts" : [
              {
                "ahead" : 1,
                "behind" : 0,
                "branch" : "main",
                "changedFiles" : 1,
                "claims" : [
                  {
                    "harness" : "codex",
                    "sessionId" : "session-1",
                    "stale" : false,
                    "status" : "active",
                    "summary" : "Working",
                    "workId" : "WORK"
                  }
                ],
                "conflictedFiles" : 0,
                "head" : "HEAD",
                "isMain" : true,
                "merged" : false,
                "path" : "ROOT/app",
                "state" : "read",
                "upstream" : "origin/main",
                "upstreamGone" : false
              }
            ],
            "checks" : [
              "make lint",
              "make test"
            ],
            "defaultBranch" : "main",
            "name" : "app",
            "path" : "ROOT/app",
            "protectedBranches" : [
              "main",
              "release"
            ],
            "remote" : "h:app",
            "state" : "read",
            "workspace" : "personal",
            "worktreeFolder" : ".trees"
          }
        ],
        "scanComplete" : true,
        "scanDiagnostics" : [

        ]
      }
      """)
    XCTAssertEqual(
      try wire("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "feature/new"]),
      """
      {
        "branch" : "feature/new",
        "createdBranch" : true,
        "repositoryPath" : "ROOT/app",
        "startedFrom" : "main",
        "worktreePath" : "ROOT/app/.trees/new"
      }
      """)
  }

  func testEveryFieldOfAReview() throws {
    let work = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main")
    _ = try call("request_review", ["workId": work.id, "note": "The parser"])
    let subject = ReviewSubject(repositoryPath: work.repositoryPath, branch: "main")
    let comment = try store.addComment("Why?", at: .init(path: "a.txt", isRemoved: true, line: 3, code: "let a"), of: subject)
    _ = try store.sendReview(of: subject, toWork: work.id)
    let answer: [String: Any] = ["workId": work.id, "commentId": comment.id, "solved": true, "commit": "4c1d2e3", "text": "Done"]
    let names = [(work.id, "WORK"), (comment.id, "COMMENT")]
    XCTAssertEqual(
      try wire("answer_review_comment", answer, naming: names),
      """
      {
        "answer" : "Done",
        "code" : "let a",
        "commentId" : "COMMENT",
        "commit" : "4c1d2e3",
        "isRemovedLine" : true,
        "line" : 3,
        "path" : "a.txt",
        "sentAt" : "2033-05-18T03:33:20Z",
        "solved" : true,
        "text" : "Why?"
      }
      """)
    XCTAssertEqual(
      try wire("read_review", ["workId": work.id], naming: names),
      """
      {
        "branch" : "main",
        "comments" : [
          {
            "answer" : "Done",
            "code" : "let a",
            "commentId" : "COMMENT",
            "commit" : "4c1d2e3",
            "isRemovedLine" : true,
            "line" : 3,
            "path" : "a.txt",
            "sentAt" : "2033-05-18T03:33:20Z",
            "solved" : true,
            "text" : "Why?"
          }
        ],
        "count" : 1,
        "note" : "The parser",
        "requestedAt" : "2033-05-18T03:33:20Z",
        "reviewedAt" : "2033-05-18T03:33:20Z",
        "workId" : "WORK"
      }
      """)
  }

  func testEveryFieldOfTheChecks() throws {
    var run = CheckRun(checkout: fixture.repository.path, head: "abc", changeCount: 2, startedAt: date(), commands: ["a", "b"])
    (run.results[0].startedAt, run.results[0].seconds, run.results[0].outcome) = (date(), 1.5, .ended(2))
    run.results[0].output = "error: a\n"
    try store.save(run)
    XCTAssertEqual(
      try wire("read_checks", ["checkoutPath": fixture.repository.path]),
      """
      {
        "changedFiles" : 2,
        "checkoutPath" : "ROOT/app",
        "checks" : [
          {
            "command" : "a",
            "exitCode" : 2,
            "isOutputCut" : false,
            "output" : "error: a\\n",
            "seconds" : 1.5,
            "state" : "failed"
          },
          {
            "command" : "b",
            "isOutputCut" : false,
            "output" : "",
            "state" : "unfinished"
          }
        ],
        "head" : "abc",
        "startedAt" : "2033-05-18T03:33:20Z"
      }
      """)
  }

  func testRefusesArgumentsThatTheToolsDoNotHave() throws {
    let work = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main")
    for (tool, arguments) in [
      ("list_repositories", [:]), ("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "new"]),
      ("request_review", ["workId": work.id]), ("read_review", ["workId": work.id]),
      ("answer_review_comment", ["workId": work.id, "commentId": "a", "solved": true]),
      ("read_checks", ["checkoutPath": fixture.repository.path]),
    ] as [(String, [String: Any])] {
      let refused = try call(tool, arguments.merging(["force": true]) { $1 })
      XCTAssertTrue(refused.isError, tool)
      XCTAssertTrue(refused.text.contains("force"), refused.text)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.path + "/app/.trees"))
    XCTAssertEqual(try store.reviews().requests, [])
  }

  func testSaysAboutAClaimWhatListWorkSays() throws {
    let now = date()
    try runGit(["switch", "-q", "-c", "side"], at: fixture.repository)
    date.set(now.addingTimeInterval(-3 * 24 * 60 * 60))
    try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "side")
    date.set(now)
    let isStale = { [self] in
      let checkouts = try XCTUnwrap(repositories()[0]["checkouts"] as? [[String: Any]])
      let claim = try XCTUnwrap((checkouts[0]["claims"] as? [[String: Any]])?.first)
      let entry = try XCTUnwrap((call("list_work").payload["entries"] as? [[String: Any]])?.first)
      XCTAssertEqual(claim["stale"] as? Bool, entry["stale"] as? Bool)
      return try XCTUnwrap(claim["stale"] as? Bool)
    }
    XCTAssertTrue(try isStale())
    try fixture.commit("An hour ago", at: "\(Int(now.timeIntervalSince1970) - 3_600) +0000")
    XCTAssertFalse(try isStale(), "A commit is a sign of life")
  }

  func testDoesNotCountCommitsAgainstAnUpstreamThatIsGone() throws {
    try runGit(["switch", "-q", "-c", "side"], at: fixture.repository)
    try fixture.commit("Only here")
    let checkout = { [self] in try XCTUnwrap((repositories()[0]["checkouts"] as? [[String: Any]])?.first) }
    XCTAssertEqual(try checkout()["aheadOfDefault"] as? Int, 1)
    XCTAssertNil(try checkout()["ahead"])
    try runGit(["config", "remote.origin.url", "/nowhere"], at: fixture.repository)
    try runGit(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/side", "main"], at: fixture.repository)
    try runGit(["branch", "--set-upstream-to", "origin/side"], at: fixture.repository)
    XCTAssertEqual(try checkout()["ahead"] as? Int, 1)
    XCTAssertEqual(try checkout()["upstreamGone"] as? Bool, false)
    try runGit(["update-ref", "-d", "refs/remotes/origin/side"], at: fixture.repository)
    XCTAssertEqual(try checkout()["upstream"] as? String, "origin/side")
    XCTAssertEqual(try checkout()["upstreamGone"] as? Bool, true)
    XCTAssertNil(try checkout()["ahead"], "Zero would read as pushed")
  }

  func testRefusesAPathThatIsNotAWholeOne() throws {
    for (path, reason) in [("app", "Path must be absolute"), ("/work/a\0b", "Path must not contain NUL")] {
      for (tool, arguments) in [
        ("list_repositories", ["repositoryPath": path]), ("create_worktree", ["repositoryPath": path, "branch": "a"]),
        ("read_checks", ["checkoutPath": path]),
      ] {
        let refused = try call(tool, arguments)
        XCTAssertTrue(refused.isError, tool)
        XCTAssertTrue(refused.text.contains(reason), "\(tool): \(refused.text)")
      }
    }
  }

  func testFindsARepositoryByOneOfItsWorktrees() throws {
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "feature/search"])
    let folder = try XCTUnwrap(made.payload["worktreePath"] as? String)
    for path in [fixture.repository.path, folder] {
      XCTAssertEqual(try repositories(["repositoryPath": path]).map { $0["name"] as? String }, ["app"], path)
    }
    for tool in ["list_repositories", "list_work"] {
      let elsewhere = try call(tool, ["repositoryPath": "/elsewhere"]).payload
      XCTAssertEqual(elsewhere["count"] as? Int, 0, tool)
      XCTAssertEqual(elsewhere["scanComplete"] as? Bool, false, tool)
      XCTAssertEqual(
        elsewhere["scanDiagnostics"] as? [String],
        ["No repository of the configuration was found at /elsewhere, so nothing but claims is known of it."], tool)
      XCTAssertEqual(try call(tool, ["repositoryPath": folder]).payload["scanComplete"] as? Bool, true, tool)
    }
    // The same folders, by the other name that macOS has for them.
    for path in [fixture.repository.path, folder] {
      let other = try XCTUnwrap(path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : nil)
      XCTAssertEqual(try repositories(["repositoryPath": other]).count, 1, other)
    }
  }

  func testMakesAWorktreeWhereTheConfigurationSays() throws {
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": " feature/search "])
    XCTAssertFalse(made.isError, made.text)
    let folder = fixture.repository.appendingPathComponent(".trees/search").path
    XCTAssertEqual(made.payload["worktreePath"] as? String, folder)
    XCTAssertEqual(made.payload["createdBranch"] as? Bool, true)
    XCTAssertEqual(made.payload["startedFrom"] as? String, "main")
    XCTAssertEqual(GitOutput.line(from: try fixtureGit(["branch", "--show-current"], at: URL(fileURLWithPath: folder))), "feature/search")
    let second = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "fix/search"])
    XCTAssertEqual(second.payload["worktreePath"] as? String, fixture.repository.appendingPathComponent(".trees/fix-search").path)
  }

  func testChecksOutABranchThatExists() throws {
    try runGit(["branch", "old"], at: fixture.repository)
    let moved = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "old", "startingFrom": "main"])
    XCTAssertTrue(moved.isError)
    XCTAssertTrue(moved.text.contains("so it can't start from another branch"), moved.text)
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "old"])
    XCTAssertFalse(made.isError, made.text)
    XCTAssertEqual(made.payload["createdBranch"] as? Bool, false)
    XCTAssertNil(made.payload["startedFrom"] as? String)
    let used = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "old"])
    XCTAssertTrue(used.isError)
    XCTAssertTrue(used.text.contains("already exists"), used.text)
  }

  func testStartsANewBranchWhereItIsTold() throws {
    let first = try fixture.hash("HEAD")
    try runGit(["branch", "base"], at: fixture.repository)
    try fixture.commit("Later")
    let arguments = ["repositoryPath": fixture.repository.path, "branch": "next"]
    let refused = try call("create_worktree", arguments.merging(["startingFrom": "nowhere"]) { $1 })
    XCTAssertTrue(refused.isError)
    XCTAssertTrue(refused.text.contains("There is no branch nowhere."), refused.text)
    let made = try call("create_worktree", arguments.merging(["startingFrom": "base"]) { $1 })
    XCTAssertEqual(made.payload["startedFrom"] as? String, "base")
    XCTAssertEqual(try fixture.hash("next"), first)
  }

  func testASessionThatClaimsTheWorktreeAsItsRepositoryFindsTheEarlierReview() throws {
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "feature/search"])
    let folder = try XCTUnwrap(made.payload["worktreePath"] as? String)
    let subject = ReviewSubject(repositoryPath: fixture.repository.path, branch: "feature/search")
    let first = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: subject.branch, worktreePath: folder)
    _ = try store.addComment("Here", at: .init(path: "a", line: 1, code: ""), of: subject)
    _ = try store.sendReview(of: subject, toWork: first.id)
    for (path, count) in [(folder, 1), (fixture.root.path, 0)] {
      let later = try registerWork(in: store, sessionID: path, repositoryPath: path, branch: subject.branch)
      XCTAssertEqual(try store.review(ofWork: later.id).comments.count, count, path)
    }
  }

  func testStartsWhereTheDefaultBranchWasFetchedLast() throws {
    let first = try fixture.hash("HEAD")
    let later = try fixture.commit("Later")
    try runGit(["config", "remote.origin.url", "/nowhere"], at: fixture.repository)
    try runGit(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/main", later], at: fixture.repository)
    try runGit(["branch", "-q", "--set-upstream-to", "origin/main"], at: fixture.repository)
    try runGit(["reset", "-q", "--hard", first], at: fixture.repository)
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "next"])
    XCTAssertEqual(made.payload["startedFrom"] as? String, "origin/main", made.text)
    XCTAssertEqual(try fixture.hash("next"), later)
  }

  func testContinuesABranchThatIsOnlyOnARemote() throws {
    try runGit(["switch", "-q", "-c", "pushed"], at: fixture.repository)
    let head = try fixture.commit("Pushed")
    let remote = fixture.root.appendingPathComponent("remote.git")
    try runGit(["clone", "-q", "--bare", fixture.repository.path, remote.path], at: fixture.root)
    try runGit(["remote", "add", "upstream", remote.path], at: fixture.repository)
    try runGit(["fetch", "-q", "upstream"], at: fixture.repository)
    try runGit(["switch", "-q", "main"], at: fixture.repository)
    try runGit(["branch", "-q", "-D", "pushed"], at: fixture.repository)
    let refused = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "upstream/pushed"])
    XCTAssertTrue(refused.isError, "It would be another branch, with the same name as the one of the remote")
    XCTAssertTrue(refused.text.contains("Leave out the name of the remote"), refused.text)
    let other = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "pushed", "startingFrom": "main"])
    XCTAssertTrue(other.isError)
    XCTAssertTrue(other.text.contains("as upstream/pushed"), other.text)
    let made = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "pushed"])
    XCTAssertEqual(made.payload["startedFrom"] as? String, "upstream/pushed", made.text)
    XCTAssertEqual(try fixture.hash("pushed"), head)
  }

  func testMakesNoWorktreeForWhatTheUserDidNotConfigure() throws {
    let other = fixture.root.appendingPathComponent("other")
    try initializeRepository(at: other)
    for (path, reason) in [
      (other.path, "is not a repository"), (fixture.root.appendingPathComponent("gone").path, "There is no repository"),
    ] {
      let refused = try call("create_worktree", ["repositoryPath": path, "branch": "a"])
      XCTAssertTrue(refused.isError, path)
      XCTAssertTrue(refused.text.contains(reason), refused.text)
    }
    let rules = ["protectedBranches", "worktreeFolder", "checks", "remote"]
    for rule in rules { XCTAssertNotNil(try repositories().first?[rule], rule) }
    try Data("version: [".utf8).write(to: store.fixtureConfiguration.fileURL)
    let unread = try call("create_worktree", ["repositoryPath": fixture.repository.path, "branch": "a"])
    XCTAssertTrue(unread.isError)
    XCTAssertTrue(unread.text.contains("The configuration file could not be loaded"), unread.text)
    XCTAssertEqual(try fixtureGit(["worktree", "list"], at: fixture.repository).split(separator: UInt8(ascii: "\n")).count, 1)
    let listed = try call("list_repositories")
    XCTAssertEqual(listed.payload["scanComplete"] as? Bool, false)
    let repository = try XCTUnwrap((listed.payload["repositories"] as? [[String: Any]])?.first)
    XCTAssertEqual(repository["name"] as? String, "app")
    for rule in rules { XCTAssertNil(repository[rule], rule) }
  }

  func testWithoutWorkspacesNothingIsComplete() throws {
    try Data("version: 1\nworkspaces: []\n".utf8).write(to: store.fixtureConfiguration.fileURL)
    for tool in ["list_work", "list_repositories"] { XCTAssertEqual(try call(tool).payload["scanComplete"] as? Bool, false, tool) }
  }

  func testKeepsThePasswordOfARemoteToItself() throws {
    let text = try String(contentsOf: store.fixtureConfiguration.fileURL, encoding: .utf8)
    try Data(text.replacing("https://", with: "https://user:token@").utf8).write(to: store.fixtureConfiguration.fileURL)
    let listed = try call("list_repositories")
    XCTAssertEqual(
      (listed.payload["repositories"] as? [[String: Any]])?.first?["remote"] as? String, "https://example.com/app.git", listed.text)
  }

  func testAnAgentTakesPartInAReview() throws {
    let work = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main")
    let asked = try call("request_review", ["workId": work.id, "note": "The parser"])
    XCTAssertEqual(asked.payload["note"] as? String, "The parser")
    XCTAssertEqual(try call("read_review", ["workId": work.id]).text, "The user has not reviewed this yet.")
    let subject = ReviewSubject(repositoryPath: work.repositoryPath, branch: "main")
    let comment = try store.addComment("Why?", at: .init(path: "a.txt", isRemoved: true, line: 3, code: "let a"), of: subject)
    XCTAssertEqual(try call("read_review", ["workId": work.id]).payload["count"] as? Int, 0, "It wasn’t sent")
    _ = try store.sendReview(of: subject, toWork: work.id)

    let read = try call("read_review", ["workId": work.id])
    XCTAssertEqual(read.text, "There is 1 comment. Not solved: 1.")
    let listed = try XCTUnwrap((read.payload["comments"] as? [[String: Any]])?.first)
    XCTAssertEqual(listed["commentId"] as? String, comment.id)
    XCTAssertEqual(listed["path"] as? String, "a.txt")
    XCTAssertEqual(listed["line"] as? Int, 3)
    XCTAssertEqual(listed["isRemovedLine"] as? Bool, true)
    XCTAssertEqual(listed["code"] as? String, "let a")
    XCTAssertNotNil(read.payload["reviewedAt"] as? String)

    let answer: [String: Any] = ["workId": work.id, "commentId": comment.id]
    let vague = try call("answer_review_comment", answer.merging(["text": "Done"]) { $1 })
    XCTAssertTrue(vague.isError, "It has to say whether it is solved")
    XCTAssertTrue(vague.text.contains("solved is required"), vague.text)
    let disagreed = try call("answer_review_comment", answer.merging(["solved": false, "text": "Because"]) { $1 })
    XCTAssertEqual(disagreed.payload["answer"] as? String, "Because")
    XCTAssertEqual(disagreed.payload["solved"] as? Bool, false)
    let solved = try call("answer_review_comment", answer.merging(["solved": true, "commit": "4c1d2e3"]) { $1 })
    XCTAssertEqual(solved.payload["commit"] as? String, "4c1d2e3")
    XCTAssertEqual(try call("read_review", ["workId": work.id]).text, "There is 1 comment. Not solved: 0.")
  }

  func testReadsHowTheChecksWent() throws {
    let path = fixture.repository.path
    XCTAssertEqual(try call("read_checks", ["checkoutPath": path]).text, "The user has not run any checks here.")
    var run = CheckRun(checkout: path, head: "abc", changeCount: 2, startedAt: fixtureRuntime.now(), commands: ["a", "b", "c", "d"])
    try store.save(run)
    XCTAssertEqual(try call("read_checks", ["checkoutPath": path]).text, "The checks have not finished.")
    (run.results[0].outcome, run.results[0].output) = (.ended(0), String(repeating: "y", count: 2_000))
    (run.results[1].outcome, run.results[1].output) = (.ended(2), String(repeating: "x", count: 40_000) + "end")
    (run.results[2].outcome, run.results[2].isCut) = (.stopped, true)
    run.results[3].outcome = .failed("Too slow")
    try store.save(run)
    let read = try call("read_checks", ["checkoutPath": path])
    XCTAssertEqual(read.text, "2 of 4 checks failed before they were stopped.")
    XCTAssertEqual(read.payload["head"] as? String, "abc")
    XCTAssertEqual(read.payload["changedFiles"] as? Int, 2)
    let checks = try XCTUnwrap(read.payload["checks"] as? [[String: Any]])
    XCTAssertEqual(checks.map { $0["state"] as? String }, ["passed", "failed", "stopped", "failed"])
    XCTAssertEqual(checks[1]["exitCode"] as? Int, 2)
    XCTAssertEqual(checks[3]["problem"] as? String, "Too slow")
    XCTAssertEqual((checks[0]["output"] as? String)?.utf8.count, 1_024)
    XCTAssertEqual(checks.map { $0["isOutputCut"] as? Bool }, [true, true, true, false])
    XCTAssertEqual((checks[1]["output"] as? String)?.utf8.count, 16 * 1_024)
    XCTAssertEqual((checks[1]["output"] as? String)?.hasSuffix("xend"), true)
  }
}
