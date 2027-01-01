import Foundation
import XCTest

@testable import LogbookCore

final class WorktreeAncestryTests: XCTestCase {
  func testRetainedInventoryWorktreeAncestryWithholdsOriginalLeafAfterParentReplacement() throws {
    for inventoryOnly in [false, true] {
      let temporary = try makeTemporaryDirectory(prefix: "RetainedWorktreeAncestry")
      defer { try? FileManager.default.removeItem(at: temporary) }
      let root = URL(fileURLWithPath: canonicalPath(temporary))
      let parent = root.appendingPathComponent("a-parent")
      let moved = root.appendingPathComponent("renamed-parent")
      let linked = parent.appendingPathComponent("linked")
      let main = root.appendingPathComponent("b-main")
      let sibling = root.appendingPathComponent("c-sibling")
      try initializeRepository(at: main)
      try runGit(["worktree", "add", "-b", "feature/linked", linked.path], at: main)
      try initializeRepository(at: sibling, branch: "feature/sibling")
      try Data("dirty linked\n".utf8).write(to: linked.appendingPathComponent("README.md"))
      try Data("dirty sibling\n".utf8).write(to: sibling.appendingPathComponent("README.md"))
      let leaf = try OwnedDirectory.open(path: linked.path)
      let originalParent = try OwnedDirectory.open(path: parent.path)
      let query: (_ arguments: [String]) throws -> Data = { arguments in
        let result = try captureFixtureGit(arguments, directory: leaf)
        XCTAssertEqual(result.status, 0)
        return result.standardOutput
      }
      let head = try query(["rev-parse", "HEAD"])
      let branch = try query(["symbolic-ref", "--quiet", "--short", "HEAD"])
      let common = try query(["rev-parse", "--path-format=absolute", "--git-common-dir"])
      let workspace = WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: fixtureRuntime.now())
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.enumerateDirectory = { directory in
        try directory.entries().filter { !inventoryOnly || directory.url.path != root.path || $0 != "a-parent" }
      }
      let control = discovery.scanFolders(in: [workspace])
      let positive = try XCTUnwrap(control.items.first { $0.branch == "feature/linked" })
      XCTAssertEqual(positive.worktreePath, linked.path)
      XCTAssertTrue(positive.isDirty)
      XCTAssertNotNil(positive.workingTreeActivityAt)
      discovery.directoryOpened = { directory in
        guard directory.lastPathComponent == "c-sibling" else { return }
        do {
          try FileManager.default.moveItem(at: parent, to: moved)
          try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
          try FileManager.default.moveItem(at: moved.appendingPathComponent("linked"), to: linked)
        } catch { XCTFail("Could not replace parent: \(error)") }
      }
      let scan = discovery.scanFolders(in: [workspace])
      XCTAssertTrue(leaf.hasSameIdentity(as: try OwnedDirectory.open(path: linked.path)))
      XCTAssertFalse(originalParent.hasSameIdentity(as: try OwnedDirectory.open(path: parent.path)))
      XCTAssertEqual(try query(["rev-parse", "HEAD"]), head)
      XCTAssertEqual(try query(["symbolic-ref", "--quiet", "--short", "HEAD"]), branch)
      XCTAssertEqual(try query(["rev-parse", "--path-format=absolute", "--git-common-dir"]), common)
      let metadata = try XCTUnwrap(scan.items.first { $0.repositoryPath == main.path && $0.branch == "feature/linked" })
      XCTAssertNil(metadata.worktreePath)
      XCTAssertFalse(metadata.isDirty)
      XCTAssertNil(metadata.workingTreeActivityAt)
      XCTAssertEqual(metadata.lastCommitSubject, positive.lastCommitSubject)
      XCTAssertEqual(metadata.lastCommitAt, positive.lastCommitAt)
      XCTAssertTrue(
        scan.items.filter { $0.branch == "feature/linked" }.allSatisfy {
          $0.worktreePath == nil && !$0.isDirty && $0.workingTreeActivityAt == nil
        })
      XCTAssertTrue(scan.items.contains { $0.repositoryPath == sibling.path && $0.isDirty && $0.workingTreeActivityAt != nil })
      XCTAssertTrue(
        scan.diagnostics.contains {
          $0.contains("a-parent/linked") && ($0.contains("no longer matches") || $0.contains("changed before scan publication"))
        }, "\(scan.diagnostics)")
    }
  }
}
