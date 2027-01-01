import Foundation
import XCTest

@testable import LogbookCore

final class GitWorktreeIdentityTests: XCTestCase {
  func testLiteralIDBreaksLocalizedTiesInBothOrientationsAndReverseInput() throws {
    let fixture = try NativeOwnershipFixture(prefix: "GitOrder")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("Repo")
    let linked = fixture.directory.appendingPathComponent("Repo-linked")
    try initialize(at: repository, branch: "feature/tied")
    try git(["worktree", "add", "--force", linked.path, "feature/tied"], at: repository)
    let workspace = root(fixture)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [workspace])
    XCTAssertEqual(scan.diagnostics, [])
    XCTAssertEqual(scan.items.count, 2, "Native tied checkout control must retain both discoveries")
    let first = try XCTUnwrap(scan.items.first)
    let second = try XCTUnwrap(scan.items.last)
    XCTAssertNotEqual(first.id, second.id)
    XCTAssertEqual(first.repositoryName.localizedStandardCompare(second.repositoryName), .orderedSame)
    XCTAssertEqual(first.branch.localizedStandardCompare(second.branch), .orderedSame)
    let lower = first.id < second.id ? first : second
    let higher = first.id < second.id ? second : first
    XCTAssertTrue(GitDiscovery.isOrderedBefore(lower, higher), "Literal ID must order the ascending tied orientation")
    XCTAssertFalse(GitDiscovery.isOrderedBefore(higher, lower), "Literal ID must reject the descending tied orientation")
    XCTAssertEqual([lower, higher].sorted(by: GitDiscovery.isOrderedBefore).map(\.id), [lower.id, higher.id])
    XCTAssertEqual(
      [higher, lower].sorted(by: GitDiscovery.isOrderedBefore).map(\.id), [lower.id, higher.id],
      "Literal ID must reorder reverse tied input")
    XCTAssertEqual(scan.items.map(\.id), [lower.id, higher.id], "Native scan must use the tied predicate")
  }

  func testForcedSameBranchCreditsDirtySecondCheckoutWhileDefaultMainIsClean() throws {
    let fixture = try NativeOwnershipFixture(prefix: "SameBranch")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("Repo")
    let linked = fixture.directory.appendingPathComponent("Repo-linked")
    try initialize(at: repository)
    try git(["worktree", "add", "--force", linked.path, "main"], at: repository)
    try Data("second checkout\n".utf8).write(to: linked.appendingPathComponent("dirty.txt"))
    let workspace = root(fixture)
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let secondDate = evaluatedAt.addingTimeInterval(-30)
    try FileManager.default.setAttributes([.modificationDate: secondDate], ofItemAtPath: linked.appendingPathComponent("dirty.txt").path)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { evaluatedAt }
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertEqual(scan.diagnostics, [])
    XCTAssertEqual(scan.items.count, 1, "Clean default main must stay hidden while its dirty second checkout remains")
    let second = scan.items.first { $0.worktreePath == canonicalPath(linked) }
    XCTAssertNotNil(second, "Matching worktree selection must retain the dirty second checkout")
    XCTAssertEqual(second?.repositoryPath, canonicalPath(repository))
    XCTAssertEqual(second?.branch, "main")
    XCTAssertEqual(second?.isDirty, true)
    XCTAssertEqual(second?.workingTreeActivityAt, secondDate)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let claim = try registerWork(in: store, repositoryPath: canonicalPath(repository), branch: "main", worktreePath: canonicalPath(linked))
    let reconciler = ActivityReconciler()
    let merged = reconciler.merge(
      items: [claim], discoveries: scan.items, harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertEqual(merged.first?.observedActivityAt, secondDate, "Explicit second checkout claim must receive its activity")
    XCTAssertNotNil(merged.first?.observedActivityAt, "Explicit second checkout claim credit must survive a clean primary main")
    let secondID = try XCTUnwrap(second?.id)
    try Data("first checkout\n".utf8).write(to: repository.appendingPathComponent("dirty.txt"))
    let firstDate = evaluatedAt.addingTimeInterval(-60)
    try FileManager.default.setAttributes([.modificationDate: firstDate], ofItemAtPath: repository.appendingPathComponent("dirty.txt").path)
    let both = discovery.scanFolders(in: [workspace])
    XCTAssertEqual(both.diagnostics, [])
    XCTAssertEqual(both.items.count, 2, "Each forced same-branch checkout must be inspected independently")
    let first = try XCTUnwrap(both.items.first { $0.worktreePath == canonicalPath(repository) })
    let secondAgain = try XCTUnwrap(both.items.first { $0.worktreePath == canonicalPath(linked) })
    XCTAssertEqual(first.workingTreeActivityAt, firstDate)
    XCTAssertEqual(secondAgain.workingTreeActivityAt, secondDate)
    XCTAssertEqual(secondAgain.id, secondID)
    XCTAssertNotEqual(first.id, secondAgain.id)
    for item in [first, secondAgain] {
      let checkout = try XCTUnwrap(item.worktreePath)
      let expectedID =
        "\(Data(canonicalPath(repository).utf8).base64EncodedString()):bWFpbg==:some:\(Data(checkout.utf8).base64EncodedString())"
      XCTAssertEqual(item.id, expectedID, "Attached checkout IDs must retain their exact established encoding")
    }
    XCTAssertFalse(reconciler.claimMatches(claim, discovery: first, workspaces: [workspace]))
    XCTAssertTrue(reconciler.claimMatches(claim, discovery: secondAgain, workspaces: [workspace]))
  }

  func testNativeDetachedDisplayLabelCannotCreditSamePathAttachedBranchClaim() throws {
    let fixture = try NativeOwnershipFixture(prefix: "DetachedClaim")
    defer { fixture.clean() }
    let (attached, detached, workspace) = try detachedCollision(in: fixture)
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ evaluatedAt }), databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
    let claim = try registerWork(
      in: store, repositoryPath: attached.repositoryPath, branch: attached.branch, worktreePath: attached.worktreePath)
    let samePathDetached = DiscoveredWork(
      workspaceID: detached.workspaceID, repositoryPath: detached.repositoryPath, repositoryName: detached.repositoryName,
      branch: detached.branch, worktreePath: attached.worktreePath, lastCommitSubject: detached.lastCommitSubject,
      lastCommitAt: detached.lastCommitAt, isDetachedCheckout: detached.isDetachedCheckout)
    let reconciler = ActivityReconciler()
    XCTAssertTrue(reconciler.claimMatches(claim, discovery: attached, workspaces: [workspace]))
    XCTAssertFalse(
      reconciler.claimMatches(claim, discovery: samePathDetached, workspaces: [workspace]),
      "Detached evidence must not match a branch claim even on the same effective path")
    let attachedCredit = reconciler.merge(
      items: [claim], discoveries: [attached], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertEqual(attachedCredit.first?.observedActivityAt, Date(timeIntervalSince1970: 1_700_000_000))
    let detachedCredit = reconciler.merge(
      items: [claim], discoveries: [samePathDetached], harnessActivity: [], workspaces: [workspace], evaluatedAt: evaluatedAt)
    XCTAssertNil(detachedCredit.first?.observedActivityAt, "Detached evidence must not credit the same-path branch claim")
  }

  func testDetachedIDDistinctionPreservesAttachedEncodingAndCodableDefaults() throws {
    let fixture = try NativeOwnershipFixture(prefix: "DetachedID")
    defer { fixture.clean() }
    let (attached, detached, _) = try detachedCollision(in: fixture)
    let samePathAttached = DiscoveredWork(
      workspaceID: detached.workspaceID, repositoryPath: detached.repositoryPath, repositoryName: detached.repositoryName,
      branch: detached.branch, worktreePath: detached.worktreePath, lastCommitSubject: detached.lastCommitSubject,
      lastCommitAt: detached.lastCommitAt)
    XCTAssertNotEqual(attached.id, detached.id, "Native attached and detached discoveries must have distinct IDs")
    XCTAssertNotEqual(samePathAttached.id, detached.id, "Detached identity must differ on the same effective path and literal branch")
    let expectedAttachedID =
      "\(Data(attached.repositoryPath.utf8).base64EncodedString()):\(Data(attached.branch.utf8).base64EncodedString()):some:\(Data(try XCTUnwrap(attached.worktreePath).utf8).base64EncodedString())"
    XCTAssertEqual(attached.id, expectedAttachedID, "Attached IDs must preserve their established encoding")
    XCTAssertEqual(detached.id, "detached:" + samePathAttached.id)
    for item in [attached, detached] {
      let decoded = try JSONDecoder().decode(DiscoveredWork.self, from: JSONEncoder().encode(item))
      XCTAssertEqual(decoded, item)
      XCTAssertEqual(decoded.id, item.id)
      XCTAssertEqual(decoded.isDetachedCheckout, item.isDetachedCheckout)
    }
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(detached)) as? [String: Any])
    legacy.removeValue(forKey: "isDetachedCheckout")
    let decodedLegacy = try JSONDecoder().decode(DiscoveredWork.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertFalse(decodedLegacy.isDetachedCheckout, "Missing detached flag must retain the backward-compatible attached default")
    XCTAssertEqual(decodedLegacy.id, samePathAttached.id)
  }

  private func detachedCollision(in fixture: NativeOwnershipFixture) throws -> (DiscoveredWork, DiscoveredWork, WorkspaceRoot) {
    let repository = fixture.directory.appendingPathComponent("Repo")
    let linked = fixture.directory.appendingPathComponent("Detached")
    try initialize(at: repository)
    let head = try git(["rev-parse", "HEAD"], at: repository).trimmingCharacters(in: .whitespacesAndNewlines)
    let label = "detached@\(head.prefix(8))"
    try git(["switch", "-c", label], at: repository)
    try git(["worktree", "add", "--detach", linked.path, "HEAD"], at: repository)
    let workspace = root(fixture)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { Date(timeIntervalSince1970: 2_000_000_000) }
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertEqual(scan.diagnostics, [])
    XCTAssertEqual(scan.items.count, 2)
    let attached = try XCTUnwrap(scan.items.first { !$0.isDetachedCheckout && $0.branch == label })
    let detached = try XCTUnwrap(scan.items.first { $0.isDetachedCheckout && $0.branch == label })
    XCTAssertEqual(attached.worktreePath, canonicalPath(repository))
    XCTAssertEqual(detached.worktreePath, canonicalPath(linked))
    XCTAssertEqual(attached.branch, detached.branch)
    return (attached, detached, workspace)
  }

  private func root(_ fixture: NativeOwnershipFixture) -> WorkspaceRoot {
    WorkspaceRoot(id: "workspace", path: canonicalPath(fixture.directory), name: "Workspace", addedAt: .distantPast)
  }

  private func initialize(at repository: URL, branch: String = "main") throws {
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    try git(["init", "-b", branch], at: repository)
    try git(["config", "user.name", "Logbook Tests"], at: repository)
    try git(["config", "user.email", "tests@logbook.local"], at: repository)
    try Data("initial\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try git(["add", "README.md"], at: repository)
    try git(["commit", "-m", "Initial commit"], at: repository)
  }

  @discardableResult private func git(_ arguments: [String], at directory: URL) throws -> String {
    return String(
      decoding: try fixtureGit(arguments, at: directory, options: FixtureGitOptions(commitDate: "1700000000 +0000", timeout: 20)),
      as: UTF8.self)
  }
}
