import Foundation
import XCTest

@testable import LogbookCore

final class BroadestWorkspaceUnicodeTests: XCTestCase {
  func testPrependAndCombiningDescendantSelectBroadestGrantInBothOrders() throws {
    let owned = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(owned) }
    let broad = owned.url.appendingPathComponent("workspace\u{0600}")
    let narrow = broad.appendingPathComponent("\u{0301}")
    try FileManager.default.createDirectory(at: narrow, withIntermediateDirectories: true)
    XCTAssertEqual(broad.path.count, narrow.path.count)
    XCTAssertLessThan(broad.path.utf8.count, narrow.path.utf8.count)
    for roots in [[narrow, broad], [broad, narrow]] {
      let resolution = workspacePathResolution(
        narrow.path, grants: roots.map { WorkspacePathGrant(lexicalPath: $0.path, canonicalRoot: $0.path) })
      XCTAssertEqual(resolution.authorizedRoot, broad.path)
    }
  }

  func testPrependBroadAncestorReplacementWithholdsStableCombiningDescendantInBothOrders() throws {
    for narrowFirst in [true, false] {
      let owned = try makeOwnedDirectoryFixture()
      defer { removeOwnedDirectoryFixture(owned) }
      let broad = URL(fileURLWithPath: canonicalWorkspacePath(owned.url.path)).appendingPathComponent("workspace\u{0600}")
      let narrow = broad.appendingPathComponent("\u{0301}")
      let repository = narrow.appendingPathComponent("repo")
      try initializeRepository(at: repository, branch: "feature/unicode")
      let broadDirectory = try OwnedDirectory.open(path: broad.path)
      let narrowDirectory = try OwnedDirectory.open(path: narrow.path)
      let repositoryDirectory = try OwnedDirectory.open(path: repository.path)
      XCTAssertEqual(broad.path.count, narrow.path.count)
      let roots = narrowFirst ? [narrow, broad] : [broad, narrow]
      let workspaces = roots.map { WorkspaceRoot(id: $0.path, path: $0.path, name: $0.lastPathComponent, addedAt: .distantPast) }
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      let control = discovery.scanFolders(in: workspaces)
      XCTAssertTrue(control.items.contains { $0.repositoryPath == repository.path && $0.branch == "feature/unicode" })
      XCTAssertTrue(control.diagnostics.isEmpty, "\(control.diagnostics)")
      discovery.directoryOpened = { path in
        guard path.lastPathComponent == "repo", broadDirectory.matchesCurrentPath else { return }
        do {
          let moved = owned.url.appendingPathComponent("moved")
          try FileManager.default.moveItem(at: broad, to: moved)
          try FileManager.default.createDirectory(at: broad, withIntermediateDirectories: false)
          try FileManager.default.moveItem(at: moved.appendingPathComponent("\u{0301}"), to: narrow)
        } catch { XCTFail("Could not replace broad ancestor: \(error)") }
      }
      let scan = discovery.scanFolders(in: workspaces)
      XCTAssertFalse(broadDirectory.matchesCurrentPath)
      XCTAssertTrue(narrowDirectory.matchesCurrentPath)
      XCTAssertTrue(repositoryDirectory.matchesCurrentPath)
      XCTAssertFalse(scan.items.contains { $0.repositoryPath == repository.path })
      XCTAssertTrue(scan.diagnostics.contains { $0.contains("changed") }, "\(scan.diagnostics)")
    }
  }
}
