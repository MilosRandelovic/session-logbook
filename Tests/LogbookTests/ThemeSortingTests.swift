import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

final class ThemeSortingTests: XCTestCase {
  func testPinsLeadInBothDirectionsAndRetainTheSelectedSortWithinEachGroup() {
    let groups = ["Alpha", "Bravo", "Charlie", "Delta"].enumerated().map { index, name in
      ThemeGroup(name: name, items: [item(repository: "/repo", updatedAt: Double(4 - index))])
    }
    let pins: Set<String> = ["Bravo", "Delta", "Filtered out"]
    XCTAssertEqual(groups.sorted(by: .name, direction: .ascending, pinned: pins).map(\.name), ["Bravo", "Delta", "Alpha", "Charlie"])
    XCTAssertEqual(groups.sorted(by: .name, direction: .descending, pinned: pins).map(\.name), ["Delta", "Bravo", "Charlie", "Alpha"])
    XCTAssertEqual(groups.sorted(by: .activity, direction: .ascending, pinned: pins).map(\.name), ["Delta", "Bravo", "Charlie", "Alpha"])
  }

  func testEqualActivityUnicodeSessionGroupsUseEncodedIdentityInBothInputOrders() {
    let composed = item(repository: "/a", updatedAt: 10, sessionID: "caf\u{00e9}")
    let decomposed = item(repository: "/b", updatedAt: 10, sessionID: "cafe\u{0301}")
    let expected = ["Y29kZXg=:Y2FmZcyB", "Y29kZXg=:Y2Fmw6k="]
    for items in [[composed, decomposed], [decomposed, composed]] {
      XCTAssertEqual(items.groupedBySession().map(\.id), expected, "Equal-activity grouping must use encoded identity")
      let groups = items.map { SessionGroup(sessionID: $0.sessionID, harness: $0.harness, items: [$0]) }
      for criterion in SessionSortCriterion.allCases {
        for direction in [SortDirection.ascending, .descending] {
          // Construct the localized comparison tie; these Unicode spellings need not tie in the native locale.
          XCTAssertEqual(
            groups.sorted(by: criterion, direction: direction, compareHarnessAndSession: { _, _ in .orderedSame }).map(\.id), expected,
            "Final session tie in \(criterion)/\(direction)")
        }
      }
    }
  }

  func testActivityOfADiscoveryLeavesOutADateThatIsInTheFutureOrNotOne() {
    let evaluatedAt = Date(timeIntervalSince1970: 200)
    let valid = Date(timeIntervalSince1970: 150)
    func activity(committed: Date, changed: Date) -> Date? {
      DiscoveredWork(
        workspaceID: "workspace", repositoryPath: "/repo", repositoryName: "repo", branch: "feature", lastCommitSubject: "Work",
        lastCommitAt: committed, workingTreeActivityAt: changed
      ).detectedActivityAt(noLaterThan: evaluatedAt)
    }
    for seconds: TimeInterval in [201, .infinity, -.infinity, .nan] {
      let invalid = Date(timeIntervalSince1970: seconds)
      XCTAssertEqual(activity(committed: invalid, changed: valid), valid, "\(seconds)")
      XCTAssertEqual(activity(committed: valid, changed: invalid), valid, "\(seconds)")
      XCTAssertNil(activity(committed: invalid, changed: invalid), "\(seconds)")
    }
  }

  func testBoundedDiscoveryAccessorRejectsSoleNegativeInfinityInEitherField() {
    let evaluatedAt = Date(timeIntervalSince1970: 1_700_000_000)
    let invalid = Date(timeIntervalSince1970: -.infinity)
    for commitField in [true, false] {
      let discovery = DiscoveredWork(
        workspaceID: "workspace", repositoryPath: "/repo", repositoryName: "repo", branch: "main", lastCommitSubject: "Metadata",
        lastCommitAt: commitField ? invalid : nil, workingTreeActivityAt: commitField ? nil : invalid)
      XCTAssertNil(discovery.detectedActivityAt(noLaterThan: evaluatedAt), commitField ? "commit" : "dirty")
    }
  }

  func testRepositoryAndSessionGroupsUseObservedActivityInsteadOfMetadataEdit() throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    var item = try registerWork(in: store)
    item.updatedAt = Date(timeIntervalSince1970: 500)
    item.heartbeatAt = Date(timeIntervalSince1970: 100)
    item.harnessActivityAt = Date(timeIntervalSince1970: 200)
    item.observedActivityAt = Date(timeIntervalSince1970: 250)
    let repository = RepositoryGroup(name: item.repositoryName, path: item.repositoryPath, items: [item])
    let session = SessionGroup(sessionID: item.sessionID, harness: item.harness, items: [item])
    XCTAssertEqual(repository.lastActivityAt.timeIntervalSince1970, 250)
    XCTAssertEqual(session.lastActivityAt.timeIntervalSince1970, 250)

    item.heartbeatAt = Date(timeIntervalSince1970: 300)
    let laterHeartbeatRepository = RepositoryGroup(name: item.repositoryName, path: item.repositoryPath, items: [item])
    let laterHeartbeatSession = SessionGroup(sessionID: item.sessionID, harness: item.harness, items: [item])
    XCTAssertEqual(laterHeartbeatRepository.lastActivityAt.timeIntervalSince1970, 300)
    XCTAssertEqual(laterHeartbeatSession.lastActivityAt.timeIntervalSince1970, 300)
  }
  func testActivitySortSupportsBothDirectionsAndStableNameTies() {
    let groups = [group("Zulu", updates: [20]), group("Alpha", updates: [20]), group("Middle", updates: [10])]
    XCTAssertEqual(groups.sorted(by: .activity, direction: .descending).map(\.name), ["Alpha", "Zulu", "Middle"])
    XCTAssertEqual(groups.sorted(by: .activity, direction: .ascending).map(\.name), ["Middle", "Alpha", "Zulu"])
  }

  func testActivitySortUsesObservedWorkRatherThanMetadataEditTime() {
    var metadataEdited = item(repository: "/edited", updatedAt: 100)
    metadataEdited.heartbeatAt = Date(timeIntervalSince1970: 1)
    metadataEdited.harnessActivityAt = Date(timeIntervalSince1970: 10)
    metadataEdited.observedActivityAt = Date(timeIntervalSince1970: 15)
    let active = item(repository: "/active", updatedAt: 20)
    let themes = [ThemeGroup(name: "Edited", items: [metadataEdited]), ThemeGroup(name: "Active", items: [active])]
    XCTAssertEqual(themes.sorted(by: .activity, direction: .descending).map(\.name), ["Active", "Edited"])

    metadataEdited.observedActivityAt = Date(timeIntervalSince1970: 60)
    XCTAssertEqual(metadataEdited.lastActivityAt.timeIntervalSince1970, 60)
    XCTAssertEqual(
      [ThemeGroup(name: "Edited", items: [metadataEdited]), ThemeGroup(name: "Active", items: [active])].sorted(
        by: .activity, direction: .descending
      ).map(\.name), ["Edited", "Active"])
  }

  func testNameSortUsesLocalizedNaturalOrdering() {
    let groups = [group("Theme 10"), group("Theme 2"), group("Alpha")]
    XCTAssertEqual(groups.sorted(by: .name, direction: .ascending).map(\.name), ["Alpha", "Theme 2", "Theme 10"])
    XCTAssertEqual(groups.sorted(by: .name, direction: .descending).map(\.name), ["Theme 10", "Theme 2", "Alpha"])
  }

  func testWorkItemSortUsesAlphabeticalTieBreaker() {
    let groups = [group("Beta", updates: [1]), group("Alpha", updates: [1]), group("Largest", updates: [1, 2, 3])]
    XCTAssertEqual(groups.sorted(by: .workItems, direction: .descending).map(\.name), ["Largest", "Alpha", "Beta"])
    XCTAssertEqual(groups.sorted(by: .workItems, direction: .ascending).map(\.name), ["Alpha", "Beta", "Largest"])
  }

  func testRepositorySortCountsUniqueRepositoryPaths() {
    let oneRepository = ThemeGroup(name: "One", items: [item(repository: "/one", updatedAt: 1), item(repository: "/one", updatedAt: 2)])
    let twoRepositories = ThemeGroup(
      name: "Two", items: [item(repository: "/first", updatedAt: 1), item(repository: "/second", updatedAt: 2)])
    XCTAssertEqual([oneRepository, twoRepositories].sorted(by: .repositories, direction: .descending).map(\.name), ["Two", "One"])
  }

  func testLabelsAndDefaultDirectionsDescribeTheSelectedCriterion() {
    XCTAssertEqual(ThemeSortCriterion.activity.defaultDirection, .descending)
    XCTAssertEqual(ThemeSortCriterion.name.defaultDirection, .ascending)
    XCTAssertEqual(ThemeSortCriterion.workItems.displayName, "Work Items")
    XCTAssertEqual(ThemeSortCriterion.repositories.displayName, "Repositories")
    XCTAssertEqual(ThemeSortCriterion.activity.directionLabel(.ascending), "Oldest First")
    XCTAssertEqual(ThemeSortCriterion.activity.directionLabel(.descending), "Newest First")
    XCTAssertEqual(ThemeSortCriterion.name.directionLabel(.ascending), "A to Z")
    XCTAssertEqual(ThemeSortCriterion.name.directionLabel(.descending), "Z to A")
    XCTAssertEqual(ThemeSortCriterion.workItems.directionLabel(.ascending), "Fewest First")
    XCTAssertEqual(ThemeSortCriterion.repositories.directionLabel(.descending), "Most First")
  }

  func testSessionSortSupportsEveryCriterionAndStableTies() {
    let codexA = SessionGroup(
      sessionID: "session-a", harness: "codex",
      items: [item(repository: "/a", updatedAt: 10, sessionID: "session-a", harness: "codex", theme: "One")])
    let codexB = SessionGroup(
      sessionID: "session-b", harness: "codex",
      items: [
        item(repository: "/b", updatedAt: 30, sessionID: "session-b", harness: "codex", theme: "One"),
        item(repository: "/b", updatedAt: 31, sessionID: "session-b", harness: "codex", theme: "Two"),
      ])
    let claude = SessionGroup(
      sessionID: "session-c", harness: "claude-code",
      items: [item(repository: "/c", updatedAt: 20, sessionID: "session-c", harness: "claude-code", theme: "One")])
    let sessions = [codexB, codexA, claude]

    XCTAssertEqual(sessions.sorted(by: .activity, direction: .ascending).map(\.sessionID), ["session-a", "session-c", "session-b"])
    XCTAssertEqual(sessions.sorted(by: .harness, direction: .ascending).map(\.sessionID), ["session-c", "session-a", "session-b"])
    XCTAssertEqual(sessions.sorted(by: .harness, direction: .descending).map(\.sessionID), ["session-a", "session-b", "session-c"])
    XCTAssertEqual(sessions.sorted(by: .workItems, direction: .descending).map(\.sessionID), ["session-b", "session-c", "session-a"])
    XCTAssertEqual(sessions.sorted(by: .themes, direction: .descending).map(\.sessionID), ["session-b", "session-c", "session-a"])
  }

  func testSessionActivitySortUsesObservedActivityAheadOfMetadataEdits() {
    var observed = item(repository: "/observed", updatedAt: 100, sessionID: "observed")
    observed.heartbeatAt = Date(timeIntervalSince1970: 1)
    observed.harnessActivityAt = Date(timeIntervalSince1970: 10)
    observed.observedActivityAt = Date(timeIntervalSince1970: 50)
    var edited = item(repository: "/edited", updatedAt: 200, sessionID: "edited")
    edited.heartbeatAt = Date(timeIntervalSince1970: 20)
    let sessions = [
      SessionGroup(sessionID: "edited", harness: "codex", items: [edited]),
      SessionGroup(sessionID: "observed", harness: "codex", items: [observed]),
    ]
    XCTAssertEqual(sessions.sorted(by: .activity, direction: .descending).map(\.sessionID), ["observed", "edited"])
  }

  func testSessionSortLabelsAndDefaults() {
    XCTAssertEqual(SessionSortCriterion.harness.defaultDirection, .ascending)
    XCTAssertEqual(SessionSortCriterion.themes.defaultDirection, .descending)
    XCTAssertEqual(SessionSortCriterion.harness.displayName, "Harness")
    XCTAssertEqual(SessionSortCriterion.workItems.displayName, "Work Items")
    XCTAssertEqual(SessionSortCriterion.activity.directionLabel(.ascending), "Oldest First")
    XCTAssertEqual(SessionSortCriterion.activity.directionLabel(.descending), "Newest First")
    XCTAssertEqual(SessionSortCriterion.harness.directionLabel(.ascending), "A to Z")
    XCTAssertEqual(SessionSortCriterion.harness.directionLabel(.descending), "Z to A")
    XCTAssertEqual(SessionSortCriterion.workItems.directionLabel(.ascending), "Fewest First")
    XCTAssertEqual(SessionSortCriterion.themes.directionLabel(.descending), "Most First")
    XCTAssertEqual(SortDirection.allCases, [.ascending, .descending])
  }

  private func group(_ name: String, updates: [TimeInterval] = [0]) -> ThemeGroup {
    ThemeGroup(name: name, items: updates.map { item(repository: "/\(name)/\($0)", updatedAt: $0) })
  }

  private func item(
    repository: String, updatedAt: TimeInterval, sessionID: String = "session", harness: String = "codex", theme: String = "Theme"
  ) -> WorkItem {
    let date = Date(timeIntervalSince1970: updatedAt)
    return WorkItem(
      id: UUID().uuidString, sessionID: sessionID, harness: harness, theme: theme, repositoryPath: repository,
      repositoryName: URL(fileURLWithPath: repository).lastPathComponent, branch: UUID().uuidString, summary: "Work", worktreePath: nil,
      pullRequestURL: nil, pullRequestState: nil, checkStatus: .unknown, status: .active, createdAt: date, updatedAt: date,
      heartbeatAt: date, closedAt: nil)
  }
}
