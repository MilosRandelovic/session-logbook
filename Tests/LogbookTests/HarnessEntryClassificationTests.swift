import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class HarnessEntryClassificationTests: XCTestCase {
  func testDotPrefixedRegularTranscriptIsSilentlyExcluded() throws { try assertEntryFilter(.dotName) }

  func testDecoratedDotRegularTranscriptIsSilentlyExcluded() throws { try assertEntryFilter(.decoratedDotName) }

  func testHiddenFlagRegularTranscriptIsSilentlyExcluded() throws { try assertEntryFilter(.hiddenFlag) }

  func testNonJSONLRegularTranscriptIsSilentlyExcluded() throws { try assertEntryFilter(.extensionName) }

  func testSymlinkTranscriptIsSilentlyClassifiedBeforeOpen() throws { try assertEntryFilter(.symlink) }

  private enum ExcludedEntry {
    case dotName, decoratedDotName, hiddenFlag, extensionName, symlink

    var name: String {
      switch self {
      case .dotName: ".excluded.jsonl"
      case .decoratedDotName: ".\u{0301}excluded.jsonl"
      case .extensionName: "excluded.txt"
      case .hiddenFlag, .symlink: "excluded.jsonl"
      }
    }
  }

  private func assertEntryFilter(_ excludedEntry: ExcludedEntry, file: StaticString = #filePath, line: UInt = #line) throws {
    if let selectedHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] {
      let nativeHome = NSHomeDirectory()
      var selectedInformation = stat()
      var nativeInformation = stat()
      XCTAssertEqual(stat(selectedHome, &selectedInformation), 0, file: file, line: line)
      XCTAssertEqual(stat(nativeHome, &nativeInformation), 0, file: file, line: line)
      XCTAssertEqual(
        canonicalPath(URL(fileURLWithPath: nativeHome)), canonicalPath(URL(fileURLWithPath: selectedHome)), file: file, line: line)
      XCTAssertEqual(nativeInformation.st_dev, selectedInformation.st_dev, file: file, line: line)
      XCTAssertEqual(nativeInformation.st_ino, selectedInformation.st_ino, file: file, line: line)
      XCTAssertEqual(nativeInformation.st_uid, getuid(), file: file, line: line)
      XCTAssertEqual(nativeInformation.st_uid, selectedInformation.st_uid, file: file, line: line)
    }
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture, file: file, line: line) }
    let base = URL(fileURLWithPath: canonicalPath(fixture.url))
    let workspaceURL = base.appendingPathComponent("workspace")
    let repository = workspaceURL.appendingPathComponent("repo")
    try initializeRepository(at: repository, branch: "feature/entry-filter")
    let activityAt = fixtureRuntime.now()
    let workspace = WorkspaceRoot(id: "selected", path: canonicalPath(workspaceURL), name: "selected", addedAt: activityAt)
    for harness in ["codex", "claude-code"] {
      let sessions = base.appendingPathComponent(harness)
      let emptyStore = base.appendingPathComponent("empty-\(harness)")
      try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
      try FileManager.default.createDirectory(at: emptyStore, withIntermediateDirectories: false)
      let positive = sessions.appendingPathComponent("visible.jsonl")
      let excluded = sessions.appendingPathComponent(excludedEntry.name)
      let target = base.appendingPathComponent("target-\(harness).jsonl")
      for (url, identity) in [(positive, "visible"), (excludedEntry == .symlink ? target : excluded, "excluded")] {
        let record =
          harness == "codex"
          ? "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(identity)\",\"cwd\":\"\(repository.path)\"}}\n"
          : "{\"type\":\"user\",\"sessionId\":\"\(identity)\",\"cwd\":\"\(repository.path)\",\"gitBranch\":\"feature/entry-filter\"}\n"
        try Data(record.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: activityAt], ofItemAtPath: url.path)
      }
      if excludedEntry == .symlink { try FileManager.default.createSymbolicLink(at: excluded, withDestinationURL: target) }
      var information = stat()
      XCTAssertEqual(lstat(excluded.path, &information), 0, file: file, line: line)
      XCTAssertEqual(information.st_mode & S_IFMT, excludedEntry == .symlink ? S_IFLNK : S_IFREG, file: file, line: line)
      XCTAssertEqual(information.st_flags & UInt32(UF_HIDDEN), 0, file: file, line: line)
      if excludedEntry == .hiddenFlag {
        XCTAssertEqual(chflags(excluded.path, information.st_flags | UInt32(UF_HIDDEN)), 0, file: file, line: line)
      }
      defer {
        if excludedEntry == .hiddenFlag {
          XCTAssertEqual(chflags(excluded.path, information.st_flags), 0, "Restore fixture flags", file: file, line: line)
          var restored = stat()
          XCTAssertEqual(lstat(excluded.path, &restored), 0, file: file, line: line)
          XCTAssertEqual(restored.st_flags, information.st_flags, file: file, line: line)
        }
      }
      var classifiedInformation = stat()
      XCTAssertEqual(lstat(excluded.path, &classifiedInformation), 0, file: file, line: line)
      XCTAssertEqual(
        classifiedInformation.st_flags & UInt32(UF_HIDDEN), excludedEntry == .hiddenFlag ? UInt32(UF_HIDDEN) : 0, file: file, line: line)
      var discovery = HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: harness == "codex" ? sessions : emptyStore,
        claudeProjectsURL: harness == "claude-code" ? sessions : emptyStore)
      // File classification does not depend on native checkout-query timing.
      discovery.activityCheckout = { path, root, _ in
        XCTAssertEqual(path, canonicalPath(repository), file: file, line: line)
        XCTAssertEqual(root, workspace.path, file: file, line: line)
        return verifiedCheckout(path: path, branch: "feature/entry-filter", activityAt: activityAt)
      }
      discovery.checkoutDiscovery.capture = { _ in
        throw LogbookError.invalid("Entry-classification fixture must use its injected checkout proof")
      }
      let scan = discovery.scan(in: [workspace], since: activityAt.addingTimeInterval(-60))
      XCTAssertEqual(scan.diagnostics, [], "Entry filters must silently exclude \(harness)/\(excludedEntry.name)", file: file, line: line)
      XCTAssertEqual(scan.items.map(\.sessionID), ["visible"], "Only visible regular jsonl sibling is credited", file: file, line: line)
      let activity = try XCTUnwrap(scan.items.first, file: file, line: line)
      XCTAssertEqual(activity.harness, harness, file: file, line: line)
      XCTAssertEqual(activity.workingDirectory, canonicalPath(repository), file: file, line: line)
      XCTAssertEqual(activity.verifiedCheckout.map { canonicalWorkspacePath($0.path) }, canonicalPath(repository), file: file, line: line)
      XCTAssertEqual(activity.verifiedCheckout?.branch, "feature/entry-filter", file: file, line: line)
      XCTAssertEqual(
        activity.activityAt.timeIntervalSince1970, activityAt.timeIntervalSince1970, accuracy: 0.000_001, file: file, line: line)
    }
  }
}
