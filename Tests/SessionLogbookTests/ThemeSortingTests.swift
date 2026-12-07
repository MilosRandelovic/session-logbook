import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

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

  func testConstructedLocalizedRepositoryTieUsesLiteralPathOrderForBothInputs() {
    let upper = inventory("Repo", path: "/fixture/A")
    let lower = inventory("Repo", path: "/fixture/a")
    XCTAssertNotEqual(Data(upper.path.utf8), Data(lower.path.utf8))
    // This constructs a comparator tie; it does not claim these paths tie in a native locale.
    for values in [[upper, lower], [lower, upper]] {
      for direction in [SortDirection.ascending, .descending] {
        let ordered = values.sorted(
          by: .name, direction: direction, evaluatedAt: Date(timeIntervalSince1970: 100), compareNamesAndPaths: { _, _ in .orderedSame })
        XCTAssertEqual(ordered.map { Data($0.path.utf8) }, [Data("/fixture/A".utf8), Data("/fixture/a".utf8)])
      }
    }
  }

  func testCustomRepositoryActivitySortBoundsEachUnclaimedDateAtInjectedTime() {
    let evaluatedAt = Date(timeIntervalSince1970: 200)
    for invalid in [
      Date(timeIntervalSince1970: 201), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -.infinity),
      Date(timeIntervalSince1970: .nan),
    ] {
      for commitIsInvalid in [false, true] {
        let alternate = DiscoveredWork(
          workspaceID: "workspace", repositoryPath: "/alternate", repositoryName: "alternate", branch: "feature", lastCommitSubject: "Work",
          lastCommitAt: commitIsInvalid ? invalid : Date(timeIntervalSince1970: 150),
          workingTreeActivityAt: commitIsInvalid ? Date(timeIntervalSince1970: 150) : invalid)
        let invalidOnly = DiscoveredWork(
          workspaceID: "workspace", repositoryPath: "/invalid", repositoryName: "invalid", branch: "feature", lastCommitSubject: "Work",
          lastCommitAt: invalid, workingTreeActivityAt: invalid)
        let inventories = [
          inventory("invalid", discoveries: [invalidOnly]), inventory("baseline", discoveries: [discovery("baseline", at: 100)]),
          inventory("alternate", discoveries: [alternate]),
        ]
        XCTAssertEqual(inventories[2].lastActivityAt(noLaterThan: evaluatedAt), Date(timeIntervalSince1970: 150))
        XCTAssertEqual(inventories[0].lastActivityAt(noLaterThan: evaluatedAt), .distantPast)
        XCTAssertEqual(
          inventories.sorted(by: .activity, direction: .descending, evaluatedAt: evaluatedAt).map(\.name),
          ["alternate", "baseline", "invalid"], "custom bounded order")
        XCTAssertEqual(
          inventories.sorted(by: .activity, direction: .ascending, evaluatedAt: evaluatedAt).map(\.name),
          ["invalid", "baseline", "alternate"], "custom bounded ascending order")
      }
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

    let dirtyDiscovery = DiscoveredWork(
      workspaceID: "workspace", repositoryPath: "/dirty", repositoryName: "dirty", branch: "main", lastCommitSubject: "Old",
      lastCommitAt: Date(timeIntervalSince1970: 2), workingTreeActivityAt: Date(timeIntervalSince1970: 50), isDirty: true)
    let inventories = [inventory("Edited", claims: [metadataEdited]), inventory("Dirty", discoveries: [dirtyDiscovery])]
    XCTAssertEqual(
      inventories.sorted(by: .activity, direction: .descending, evaluatedAt: fixtureRuntime.now()).map(\.name), ["Dirty", "Edited"])
    metadataEdited.observedActivityAt = Date(timeIntervalSince1970: 60)
    XCTAssertEqual(metadataEdited.lastActivityAt.timeIntervalSince1970, 60)
    XCTAssertEqual(
      [ThemeGroup(name: "Edited", items: [metadataEdited]), ThemeGroup(name: "Active", items: [active])].sorted(
        by: .activity, direction: .descending
      ).map(\.name), ["Edited", "Active"])
    XCTAssertEqual(
      [inventory("Edited", claims: [metadataEdited]), inventory("Dirty", discoveries: [dirtyDiscovery])].sorted(
        by: .activity, direction: .descending, evaluatedAt: fixtureRuntime.now()
      ).map(\.name), ["Edited", "Dirty"])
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

  func testRepositorySortSupportsEveryCriterion() {
    let alpha = inventory(
      "Alpha", claims: [item(repository: "/alpha", updatedAt: 10, pullRequest: true)], discoveries: [discovery("Alpha", at: 20)])
    let beta = inventory(
      "Beta",
      claims: [
        item(repository: "/beta", updatedAt: 30, pullRequest: true), item(repository: "/beta", updatedAt: 31, pullRequest: true),
        item(repository: "/beta", updatedAt: 32),
      ])
    let gamma = inventory(
      "Gamma", claims: [item(repository: "/gamma", updatedAt: 15)],
      discoveries: [discovery("Gamma", branch: "one"), discovery("Gamma", branch: "two")])
    let inventories = [alpha, beta, gamma]

    XCTAssertEqual(
      inventories.sorted(by: .activity, direction: .descending, evaluatedAt: fixtureRuntime.now()).map(\.name), ["Beta", "Alpha", "Gamma"])
    XCTAssertEqual(
      inventories.sorted(by: .name, direction: .ascending, evaluatedAt: fixtureRuntime.now()).map(\.name), ["Alpha", "Beta", "Gamma"])
    XCTAssertEqual(
      inventories.sorted(by: .workItems, direction: .ascending, evaluatedAt: fixtureRuntime.now()).map(\.name), ["Alpha", "Beta", "Gamma"])
    XCTAssertEqual(
      inventories.sorted(by: .pullRequests, direction: .descending, evaluatedAt: fixtureRuntime.now()).map(\.name),
      ["Beta", "Alpha", "Gamma"])
    XCTAssertEqual(
      inventories.sorted(by: .localBranches, direction: .descending, evaluatedAt: fixtureRuntime.now()).map(\.name),
      ["Gamma", "Alpha", "Beta"])
  }

  func testRepositorySortUsesNaturalNameAndPathTieBreakers() {
    let repo10 = inventory("Repo 10", path: "/z")
    let repo2B = inventory("Repo 2", path: "/b")
    let repo2A = inventory("Repo 2", path: "/a")
    XCTAssertEqual(
      [repo10, repo2B, repo2A].sorted(by: .name, direction: .ascending, evaluatedAt: fixtureRuntime.now()).map(\.path), ["/a", "/b", "/z"])
    XCTAssertEqual(
      [repo2A, repo10].sorted(by: .name, direction: .descending, evaluatedAt: fixtureRuntime.now()).map(\.name), ["Repo 10", "Repo 2"])
  }

  func testRepositorySortLabelsAndCounts() {
    let repository = inventory(
      "Repo", claims: [item(repository: "/repo", updatedAt: 1, pullRequest: true), item(repository: "/repo", updatedAt: 2)],
      discoveries: [discovery("Repo", at: 3)])
    XCTAssertEqual(repository.lastActivityAt(noLaterThan: fixtureRuntime.now()).timeIntervalSince1970, 3)
    XCTAssertEqual(repository.workItemCount, 3)
    XCTAssertEqual(repository.pullRequestCount, 1)
    XCTAssertEqual(repository.localBranchCount, 2)
    XCTAssertEqual(RepositorySortCriterion.name.defaultDirection, .ascending)
    XCTAssertEqual(RepositorySortCriterion.activity.defaultDirection, .descending)
    XCTAssertEqual(RepositorySortCriterion.pullRequests.displayName, "Pull Requests")
    XCTAssertEqual(RepositorySortCriterion.localBranches.displayName, "Local Branches")
    XCTAssertEqual(RepositorySortCriterion.activity.directionLabel(.ascending), "Oldest First")
    XCTAssertEqual(RepositorySortCriterion.activity.directionLabel(.descending), "Newest First")
    XCTAssertEqual(RepositorySortCriterion.name.directionLabel(.ascending), "A to Z")
    XCTAssertEqual(RepositorySortCriterion.name.directionLabel(.descending), "Z to A")
    XCTAssertEqual(RepositorySortCriterion.workItems.directionLabel(.ascending), "Fewest First")
    XCTAssertEqual(RepositorySortCriterion.localBranches.directionLabel(.descending), "Most First")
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

  private func inventory(_ name: String, path: String? = nil, claims: [WorkItem] = [], discoveries: [DiscoveredWork] = [])
    -> RepositoryInventory
  { RepositoryInventory(path: path ?? "/\(name)", name: name, claims: claims, discoveries: discoveries) }

  private func discovery(_ repository: String, branch: String = "feature", at: TimeInterval? = nil) -> DiscoveredWork {
    DiscoveredWork(
      workspaceID: "workspace", repositoryPath: "/\(repository)", repositoryName: repository, branch: branch, lastCommitSubject: "Work",
      lastCommitAt: at.map(Date.init(timeIntervalSince1970:)))
  }

  private func item(
    repository: String, updatedAt: TimeInterval, pullRequest: Bool = false, sessionID: String = "session", harness: String = "codex",
    theme: String = "Theme"
  ) -> WorkItem {
    let date = Date(timeIntervalSince1970: updatedAt)
    return WorkItem(
      id: UUID().uuidString, sessionID: sessionID, harness: harness, theme: theme, repositoryPath: repository,
      repositoryName: URL(fileURLWithPath: repository).lastPathComponent, branch: UUID().uuidString, summary: "Work", worktreePath: nil,
      pullRequestURL: pullRequest ? "https://example.com/pull/1" : nil, pullRequestState: pullRequest ? .open : nil, checkStatus: .unknown,
      status: .active, createdAt: date, updatedAt: date, heartbeatAt: date, closedAt: nil)
  }
}
