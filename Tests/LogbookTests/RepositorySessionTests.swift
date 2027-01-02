import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

private let now = Date(timeIntervalSince1970: 2_000_000_000)

private func claim(
  _ id: String, session: String = "one", title: String? = nil, status: WorkStatus = .active, updated age: TimeInterval = 60,
  created: TimeInterval = 7_800, closed: TimeInterval? = nil
) -> WorkItem {
  WorkItem(
    id: id, sessionID: session, sessionTitle: title, harness: "claude-code", theme: "Theme", repositoryPath: "/work/app",
    repositoryName: "app", branch: id, summary: "Work on \(id)", worktreePath: nil, pullRequestURL: nil, pullRequestState: nil,
    checkStatus: .unknown, status: status, createdAt: now.addingTimeInterval(-created), updatedAt: now.addingTimeInterval(-age),
    heartbeatAt: now.addingTimeInterval(-age), closedAt: closed.map { now.addingTimeInterval(-$0) })
}

final class RepositorySessionTests: XCTestCase {
  private func session(_ items: WorkItem...) throws -> RepositorySession {
    try XCTUnwrap(RepositorySession(items.map { .init(item: $0, checkout: nil) }))
  }

  func testShowsWhatASessionStillWorksOnOrWhatItFinishedLast() throws {
    let working = try session(
      claim("old", status: .completed, updated: 10, closed: 10), claim("a", updated: 300), claim("b", title: "Scan", updated: 200))
    XCTAssertEqual(working.claims.map(\.id), ["b", "a"])
    XCTAssertEqual(working.title, "Scan")
    XCTAssertTrue(working.isOpen)
    let finished = try session(
      claim("old", status: .completed, updated: 90, closed: 90), claim("new", status: .completed, updated: 10, closed: 10))
    XCTAssertEqual(finished.claims.map(\.id), ["new"])
    XCTAssertEqual(finished.title, "Work on new")
    XCTAssertNil(RepositorySession([]))
    XCTAssertTrue(RepositorySession.precedes(working, finished), "One that still works comes before one that was active later")
    XCTAssertFalse(RepositorySession.precedes(finished, working))
  }

  func testSaysHowItIsGoing() throws {
    let day: TimeInterval = 86_400
    let states: [(WorkItem, summary: String, state: String)] = [
      (claim("a", updated: 120), "updated 2 min ago", "working for 2 hr, 10 min"),
      (claim("a", created: 30), "updated 1 min ago", "working"), (claim("a", status: .waiting), "updated 1 min ago", "waiting"),
      (claim("a", updated: 3 * day), "updated 3 days ago", "quiet since 3 days ago"),
      (claim("a", status: .completed, updated: 9, closed: 2 * day), "finished 2 days ago", "finished 2 days ago"),
      (claim("a", status: .abandoned, closed: day), "abandoned 1 day ago", "abandoned 1 day ago"),
    ]
    for (item, summary, state) in states {
      XCTAssertEqual(try session(item).summary(at: now), "Claude Code, " + summary)
      // The names of the units depend on the language of the Mac.
      let shown = try session(item).state(at: now)
      guard state.hasPrefix("working for") else {
        XCTAssertEqual(shown, "Claude Code, " + state)
        continue
      }
      XCTAssertTrue(shown.hasPrefix("Claude Code, working for "), shown)
      XCTAssertEqual(shown.split { !$0.isNumber }.map(String.init), ["2", "10"], shown)
    }
  }

  func testAFinishedSessionStaysListedForAMonth() {
    let day: TimeInterval = 86_400
    XCTAssertTrue(RepositorySession.isListed(claim("a", status: .completed, updated: 40 * day, closed: 29 * day), at: now))
    XCTAssertFalse(RepositorySession.isListed(claim("a", status: .completed, updated: day, closed: 31 * day), at: now))
    XCTAssertTrue(RepositorySession.isListed(claim("a", updated: 400 * day), at: now))
  }
}
