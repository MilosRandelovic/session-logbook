import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class DirtyPathProofTests: XCTestCase {
  func testUnchangedNestedDirtyPathPublishesItsExactDate() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let file = fixture.repository.appendingPathComponent("sources/nested/file.swift")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("dirty".utf8).write(to: file)
    try UnicodeGitFixture.git(["add", "--", "sources/nested/file.swift"], at: fixture.repository)
    let date = fixture.evaluatedAt.addingTimeInterval(-60)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { fixture.evaluatedAt }
    let workspace = WorkspaceRoot(id: "selected", path: fixture.repository.path, name: "repo", addedAt: fixture.evaluatedAt)
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertTrue(scan.diagnostics.isEmpty, "Unchanged native ancestry must remain usable: \(scan.diagnostics)")
    let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
    XCTAssertEqual(item.workingTreeActivityAt, date)
    XCTAssertTrue(item.isDirty)
  }

  private enum Phase: Equatable { case beforeOpenSymlink, beforeMetadata, afterMetadata, publication, resourceFailure(Int32) }

  func testSymlinkReplacementBeforeDirtyParentOpenCannotCreditStableSibling() throws {
    try proveMovedAncestor(phase: .beforeOpenSymlink, includeStablePath: true)
  }

  func testControlledDirtyParentResourceFailureStaysInvalidAfterLaterNativeOpen() throws {
    for errorNumber in [EMFILE, ENFILE] { try proveMovedAncestor(phase: .resourceFailure(errorNumber), includeStablePath: true) }
  }

  func testDirtyParentAcquisitionFailurePreservesItsContextualPOSIXCause() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let directory = try OwnedDirectory.open(path: fixture.repository.path)
    for errorNumber in [EMFILE, ENFILE] {
      var directories: [Data: OwnedDirectory] = [:]
      let operations = DirectoryChildOpeningOperations(open: { _, _, _ in
        errno = errorNumber
        return -1
      })
      XCTAssertThrowsError(
        try directory.modificationObservation(relativePath: "sources/file.swift", directories: &directories, childOpening: operations)
      ) { error in
        guard case .directoryAcquisition(let path, let cause) = error as? OwnedModificationFailure else {
          return XCTFail("Expected failed directory proof, not unavailable leaf metadata: \(error)")
        }
        XCTAssertEqual(path, "sources/file.swift")
        XCTAssertEqual(cause.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(cause.code, Int(errorNumber))
        XCTAssertTrue(cause.localizedDescription.hasPrefix("Open child directory sources in \(directory.url.path)"))
        let native = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(native?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(native?.code, Int(errorNumber))
        let bridged = error as NSError
        XCTAssertEqual(bridged.domain, OwnedModificationFailure.errorDomain)
        XCTAssertEqual((bridged.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(errorNumber))
      }
      XCTAssertTrue(directories.isEmpty)
    }
  }

  func testCancellationBetweenNativeDirtyParentOpensRemainsCancellation() async throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let parent = fixture.repository.appendingPathComponent("sources/nested")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    try Data("dirty".utf8).write(to: parent.appendingPathComponent("file.swift"))
    let worker = Task.detached {
      let directory = try OwnedDirectory.open(path: fixture.repository.path)
      var directories: [Data: OwnedDirectory] = [:]
      return Result {
        try directory.modificationObservation(
          relativePath: "sources/nested/file.swift", directories: &directories,
          directoryOpened: { _ in withUnsafeCurrentTask { $0?.cancel() } })
      }
    }
    let result = try await worker.value
    XCTAssertThrowsError(try result.get()) {
      XCTAssertTrue($0 is CancellationError, "Cancelled acquisition must not become a proof failure: \($0)")
    }
  }

  func testMovedDirtyAncestorIsWithheldDuringInspection() throws { try proveMovedAncestor(phase: .beforeMetadata) }

  func testMovedDirtyAncestorIsWithheldAfterMetadataRead() throws { try proveMovedAncestor(phase: .afterMetadata) }

  func testMovedDirtyAncestorIsWithheldAtPublication() throws { try proveMovedAncestor(phase: .publication) }

  func testFutureDirtyDateStillRetainsAncestryThroughPublication() throws {
    try proveMovedAncestor(phase: .publication, futureMetadata: true)
  }

  func testMixedStableAndMovedDirtyPathsCannotCreditAnExplicitCheckoutDuringInspection() throws {
    try proveMovedAncestor(phase: .beforeMetadata, includeStablePath: true)
    try proveMovedAncestor(phase: .afterMetadata, includeStablePath: true)
  }

  private func proveMovedAncestor(phase: Phase, includeStablePath: Bool = false, futureMetadata: Bool = false) throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let source = fixture.repository.appendingPathComponent("sources")
    let file = source.appendingPathComponent("nested/file.swift")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("dirty".utf8).write(to: file)
    try UnicodeGitFixture.git(["add", "--", "sources/nested/file.swift"], at: fixture.repository)
    try FileManager.default.setAttributes(
      [.modificationDate: fixture.evaluatedAt.addingTimeInterval(futureMetadata ? 60 : -60)], ofItemAtPath: file.path)
    if case .resourceFailure = phase {
      let later = source.appendingPathComponent("nested/later.swift")
      try Data("later native sample".utf8).write(to: later)
      try UnicodeGitFixture.git(["add", "--", "sources/nested/later.swift"], at: fixture.repository)
      try FileManager.default.setAttributes([.modificationDate: fixture.evaluatedAt.addingTimeInterval(-30)], ofItemAtPath: later.path)
    }
    if includeStablePath {
      let stable = fixture.repository.appendingPathComponent("z-stable.swift")
      try Data("stable dirty file".utf8).write(to: stable)
      try FileManager.default.setAttributes([.modificationDate: fixture.evaluatedAt.addingTimeInterval(-30)], ofItemAtPath: stable.path)
    }
    try UnicodeGitFixture.git(["branch", "z-trigger"], at: fixture.repository)
    let selected = try OwnedDirectory.open(path: fixture.repository.path)
    let openedSource = try selected.child(named: "sources")
    let moved = fixture.directory.appendingPathComponent("outside-selected-root")
    let moveOnce = DispatchSemaphore(value: 0)
    moveOnce.signal()
    let relocate: @Sendable () -> Void = {
      guard moveOnce.wait(timeout: .now()) == .success else { return }
      do {
        try FileManager.default.moveItem(at: source, to: moved)
        if phase == .beforeOpenSymlink {
          try FileManager.default.createSymbolicLink(at: source, withDestinationURL: moved)
        } else {
          try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        }
      } catch { XCTFail("Controlled dirty ancestry relocation failed: \(error)") }
    }
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { fixture.evaluatedAt }
    let metadataRead = DispatchSemaphore(value: 0)
    discovery.dirtyInformationRead = { metadataRead.signal() }
    let laterNativeOpen = DispatchSemaphore(value: 0)
    if case .resourceFailure(let errorNumber) = phase {
      discovery.dirtyDirectoryOpening.open = { descriptor, name, flags in
        if name == "sources", moveOnce.wait(timeout: .now()) == .success {
          errno = errorNumber
          return -1
        }
        let opened = Darwin.openat(descriptor, name, flags)
        if name == "sources", opened >= 0 { laterNativeOpen.signal() }
        return opened
      }
    } else if phase == .beforeOpenSymlink {
      discovery.dirtyPathWillInspect = { if $0 == "sources/nested/file.swift" { relocate() } }
    } else if phase == .publication {
      discovery.branchWillInspect = { if $0 == "z-trigger" { relocate() } }
    } else if phase == .afterMetadata {
      discovery.dirtyInformationRead = {
        metadataRead.signal();
        relocate()
      }
    } else {
      let canonicalSource = canonicalPath(source)
      discovery.dirtyDirectoryOpened = { if macOSRootAlias($0.url.path) == canonicalSource { relocate() } }
    }
    let workspace = WorkspaceRoot(id: "selected", path: fixture.repository.path, name: "repo", addedAt: fixture.evaluatedAt)
    let scan = discovery.scanFolders(in: [workspace])
    XCTAssertTrue(selected.matchesCurrentPath, "Checkout identity must not mask dirty-child substitution")
    XCTAssertTrue(fixture.owned.matchesCurrentPath, "Enclosing fixture identity must stay unchanged")
    if case .resourceFailure = phase {
      XCTAssertTrue(openedSource.matchesCurrentPath, "Controlled resource refusal must not substitute a directory")
      XCTAssertEqual(laterNativeOpen.wait(timeout: .now()), .success, "A later dirty path must acquire the real directory successfully")
    } else {
      XCTAssertFalse(openedSource.matchesCurrentPath, "Actual opened dirty ancestor must have moved")
      XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("nested/file.swift").path))
    }
    XCTAssertFalse(scan.diagnostics.isEmpty)
    XCTAssertEqual(
      metadataRead.wait(timeout: .now()), phase == .beforeMetadata && !includeStablePath ? .timedOut : .success,
      "A changed ancestor must be refused before reading its file metadata")
    switch phase {
    case .beforeOpenSymlink, .resourceFailure:
      XCTAssertTrue(
        scan.diagnostics.contains { $0.contains("Could not acquire dirty directory proof for sources/nested/") }, "\(scan.diagnostics)")
    default:
      let diagnosticPhase = phase == .publication ? "before scan publication" : "during inspection"
      XCTAssertTrue(scan.diagnostics.contains { $0.contains("Dirty path ancestry changed \(diagnosticPhase)") }, "\(scan.diagnostics)")
    }
    let item = try XCTUnwrap(scan.items.first { $0.branch == "main" })
    XCTAssertNil(item.workingTreeActivityAt, "Moved outside ancestry must not receive activity credit")
    XCTAssertNil(item.worktreePath, "An invalid checkout publishes branch metadata only")
    XCTAssertEqual(item.lastCommitAt, Date(timeIntervalSince1970: 1_700_000_000), "Safe branch metadata remains visible")
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ fixture.evaluatedAt }), databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3")
    )
    let claim = try registerWork(in: store, repositoryPath: fixture.repository.path, branch: "main", worktreePath: fixture.repository.path)
    let reconciled = ActivityReconciler().merge(
      items: [claim], discoveries: [item], harnessActivity: [], workspaces: [workspace], evaluatedAt: fixture.evaluatedAt)
    XCTAssertNil(reconciled.first?.observedActivityAt, "Safe branch metadata must not credit an explicit checkout claim")
  }

  func testSharedDirtyDirectoriesReuseCapabilitiesWithoutPerFileGrowth() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let parent = fixture.repository.appendingPathComponent("sources/nested")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let directory = try OwnedDirectory.open(path: fixture.repository.path)
    var directories: [Data: OwnedDirectory] = [:]
    var observations: [OwnedModificationObservation] = []
    for index in 0..<300 {
      let name = "file-\(index).swift"
      let file = parent.appendingPathComponent(name)
      try Data("dirty".utf8).write(to: file)
      let date = fixture.evaluatedAt.addingTimeInterval(-60)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      let observation = try XCTUnwrap(directory.modificationObservation(relativePath: "sources/nested/\(name)", directories: &directories))
      observations.append(observation)
      XCTAssertEqual(observation.date, date)
    }
    XCTAssertEqual(directories.count, 2, "Shared parent capability count is independent of dirty file count")
    XCTAssertEqual(Set(observations.flatMap(\.ancestors).map { ObjectIdentifier($0) }).count, 3)
    XCTAssertTrue(observations.allSatisfy(\.hasStableAncestry))
  }

  func testDirtyDirectoryResourceBoundRefusesMoreProofWithoutDroppingOwnedCapabilities() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let directory = try OwnedDirectory.open(path: fixture.repository.path)
    var directories: [Data: OwnedDirectory] = [:]
    for index in 0..<257 {
      let parent = fixture.repository.appendingPathComponent("parent-\(index)")
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
      try Data("dirty".utf8).write(to: parent.appendingPathComponent("file"))
      try FileManager.default.setAttributes(
        [.modificationDate: fixture.evaluatedAt.addingTimeInterval(-60)], ofItemAtPath: parent.appendingPathComponent("file").path)
      if index < 256 {
        XCTAssertNotNil(try directory.modificationObservation(relativePath: "parent-\(index)/file", directories: &directories))
      } else {
        XCTAssertThrowsError(try directory.modificationObservation(relativePath: "parent-\(index)/file", directories: &directories)) {
          XCTAssertEqual($0.localizedDescription, "Dirty path directory proof exceeded its resource limit")
        }
      }
    }
    XCTAssertEqual(directories.count, 256)
    XCTAssertTrue(directories.values.allSatisfy(\.matchesCurrentPath))
    try UnicodeGitFixture.git(["add", "."], at: fixture.repository)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { fixture.evaluatedAt }
    let scan = discovery.scanFolders(in: [fixture.workspace])
    let metadata = try XCTUnwrap(scan.items.first { $0.branch == "main" })
    XCTAssertNil(metadata.worktreePath, "Exhausted directory proof cannot publish checkout credit from remaining stable files")
    XCTAssertNil(metadata.workingTreeActivityAt)
    XCTAssertEqual(metadata.lastCommitAt, Date(timeIntervalSince1970: 1_700_000_000))
    XCTAssertTrue(
      scan.diagnostics.contains { $0.contains("Dirty path directory proof exceeded its resource limit") }, "\(scan.diagnostics)")
  }
}
