import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeFixtureAcquisitionTests: XCTestCase {
  func testOwnershipCleanupPreRemovalMissingPathPreservesMovedNativeDirectory() throws {
    let parent = try NativeOwnershipFixture(prefix: "MissingCleanupParent")
    defer { parent.clean() }
    let fixture = try NativeOwnershipFixture(prefix: "MissingCleanup")
    let identity = try NativeDirectoryCreationIdentity(at: fixture.directory)
    let moved = parent.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: fixture.directory, to: moved)
    let movedIdentity = try NativeDirectoryCreationIdentity(at: moved)
    defer { recoverNativeFixture(at: moved, identity: movedIdentity, directory: fixture.owned) }
    var operations = NativeFixtureRemovalOperations()
    var removed = false
    operations.afterRemoval = { _ in removed = true }
    let options = XCTExpectedFailure.Options()
    options.issueMatcher = {
      $0.compactDescription.contains("Inspect native fixture directory \(fixture.directory.path)")
        && $0.compactDescription.contains("NSPOSIXErrorDomain Code=2")
    }
    XCTExpectFailure("Pre-removal acquisition must report the missing native binding", options: options) {
      fixture.clean(operations: operations)
    }
    XCTAssertFalse(removed)
    assertNativeAbsence(fixture.directory)
    XCTAssertEqual(movedIdentity.inode, identity.inode)
    XCTAssertEqual(movedIdentity.device, identity.device)
    try assertNativeObject(at: moved, identity: movedIdentity, descriptor: fixture.owned.descriptor)
    recoverNativeFixture(at: moved, identity: movedIdentity, directory: fixture.owned)
    assertNativeAbsence(moved)
  }

  func testCaptureAcquisitionAndVerificationFailuresPreserveNativeCauseAndRemoveProvenCreation() throws {
    for fault in ["path", "resolution", "descriptor"] {
      let directory = try makeOwnedDirectoryFixture()
      let identity = try NativeDirectoryCreationIdentity(at: directory.url)
      defer { recoverNativeFixture(at: directory.url, identity: identity, directory: directory) }
      var operations = NativeFixtureIdentityOperations()
      let missing = directory.url.appendingPathComponent("missing").path
      let operation: String
      let code: Int32
      switch fault {
      case "path":
        operations.lstat = { _, information in Darwin.lstat(missing, information) }
        operation = "Inspect native fixture directory"
        code = ENOENT
      case "resolution":
        operations.realpath = { _ in Darwin.realpath(missing, nil) }
        operation = "Resolve native fixture directory"
        code = ENOENT
      default:
        operations.fstat = { _, information in Darwin.fstat(-1, information) }
        operation = "Inspect independent native recovery descriptor"
        code = EBADF
      }
      XCTAssertThrowsError(try captureNativeFixtureIdentity(for: directory, operations: operations)) {
        assertNativePOSIXRefusal($0, code: code, operation: "\(operation) \(directory.url.path)")
      }
      assertNativeAbsence(directory.url)
      var information = stat()
      XCTAssertEqual(Darwin.fstat(directory.descriptor, &information), 0)
      XCTAssertEqual(information.st_ino, identity.inode)
      XCTAssertEqual(information.st_dev, identity.device)
      XCTAssertEqual(information.st_uid, identity.uid)
    }
  }

  func testInitialConstructorIdentityFailuresRetainUnprovedDirectory() throws {
    for ownership in [false, true] {
      for fault in ["path", "resolution", "unavailable"] {
        var path: URL?
        var identity: NativeDirectoryCreationIdentity?
        var witness: OwnedDirectory?
        var opened = false
        var operations = NativeFixtureIdentityOperations()
        operations.lstat = { candidate, information in
          let url = URL(fileURLWithPath: candidate)
          path = url
          identity = try! NativeDirectoryCreationIdentity(at: url)
          witness = try! OwnedDirectory.open(path: candidate)
          if fault == "path" { return Darwin.lstat(url.appendingPathComponent("missing").path, information) }
          let result = Darwin.lstat(candidate, information)
          if result == 0, fault == "unavailable" { information.pointee.st_mode = S_IFREG }
          return result
        }
        if fault == "resolution" { operations.realpath = { candidate in Darwin.realpath(candidate + "/missing", nil) } }
        defer { if let path, let identity { recoverNativeFixture(at: path, identity: identity, directory: witness) } }
        let open: (_ path: String) throws -> OwnedDirectory = {
          opened = true
          return try OwnedDirectory.open(path: $0)
        }
        XCTAssertThrowsError(
          try ownership
            ? NativeOwnershipFixture(prefix: "InitialIdentity", openDirectory: open, identityOperations: operations).owned
            : makeOwnedDirectoryFixture(openDirectory: open, identityOperations: operations)
        ) {
          if fault == "unavailable" {
            XCTAssertEqual(
              ($0 as? LogbookError)?.errorDescription,
              LogbookError.invalid("Native fixture directory identity is unavailable: \(path!.path)").errorDescription)
          } else {
            assertNativePOSIXRefusal(
              $0, code: ENOENT, operation: "\(fault == "path" ? "Inspect" : "Resolve") native fixture directory \(path!.path)")
          }
        }
        XCTAssertFalse(opened, "Initial proof failure must precede capability construction")
        let retained = try XCTUnwrap(path)
        let creation = try XCTUnwrap(identity)
        try assertNativeObject(at: retained, identity: creation, descriptor: XCTUnwrap(witness).descriptor)
        recoverNativeFixture(at: retained, identity: creation, directory: witness)
        assertNativeAbsence(retained)
      }
    }
  }

  func testActualRecoveryAcceptsAbsentAndRefusesNonENOENTUnavailableAndRetainedTargets() throws {
    let directory = try makeOwnedDirectoryFixture()
    let identity = try NativeDirectoryCreationIdentity(at: directory.url)
    defer { recoverNativeFixture(at: directory.url, identity: identity, directory: directory) }
    let file = directory.url.appendingPathComponent("file")
    try Data("witness".utf8).write(to: file)
    let cases: [(URL, String)] = [
      (file.appendingPathComponent("child"), "Inspect native fixture recovery path"), (file, "Open directory component file"),
      (directory.url, "Independent native recovery proof failed"),
    ]
    let other = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(other) }
    for (path, context) in cases {
      let options = XCTExpectedFailure.Options()
      options.issueMatcher = {
        $0.compactDescription.contains("Native fixture fallback cleanup refused") && $0.compactDescription.contains(context)
      }
      XCTExpectFailure("Actual recovery conservatively refuses \(context)", options: options) {
        recoverNativeFixture(at: path, identity: identity, directory: path == directory.url ? other : nil)
      }
      try assertNativeObject(at: directory.url, identity: identity, descriptor: directory.descriptor)
      XCTAssertEqual(try Data(contentsOf: file), Data("witness".utf8))
    }
    recoverNativeFixture(at: directory.url, identity: identity, directory: directory)
    assertNativeAbsence(directory.url)
    recoverNativeFixture(at: directory.url, identity: identity, directory: directory)
    assertNativeAbsence(directory.url)
  }

  func testActualOwnedCleanupDescriptorAndPathAcquisitionFailuresRetainNativeObject() throws {
    let directory = try makeOwnedDirectoryFixture()
    let identity = try NativeDirectoryCreationIdentity(at: directory.url)
    defer { recoverNativeFixture(at: directory.url, identity: identity, directory: directory) }
    var operations = OwnedFixtureCleanupOperations()
    operations.fstat = { _, information in Darwin.fstat(-1, information) }
    let options = XCTExpectedFailure.Options()
    let native = contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)), operation: "Inspect owned fixture cleanup descriptor \(directory.url.path)")
    options.issueMatcher = {
      $0.compactDescription.contains(native.localizedDescription) && $0.compactDescription.contains("NSPOSIXErrorDomain Code=9")
    }
    XCTExpectFailure("Actual descriptor failure must retain its contextual native cause", options: options) {
      removeOwnedDirectoryFixture(directory, operations: operations)
    }
    try assertNativeObject(at: directory.url, identity: identity, descriptor: directory.descriptor)
    let parent = try NativeOwnershipFixture(prefix: "PathAcquisition")
    defer { parent.clean() }
    let moved = parent.directory.appendingPathComponent("moved")
    operations = OwnedFixtureCleanupOperations()
    operations.afterPathMatch = { _ in try! FileManager.default.moveItem(at: directory.url, to: moved) }
    options.issueMatcher = { $0.compactDescription.contains("Inspect native fixture directory \(directory.url.path)") }
    XCTExpectFailure("Path acquisition after the live match must refuse a vanished binding", options: options) {
      removeOwnedDirectoryFixture(directory, operations: operations)
    }
    assertNativeAbsence(directory.url)
    let recovery = try NativeDirectoryCreationIdentity(at: moved)
    XCTAssertEqual(recovery.inode, identity.inode)
    XCTAssertEqual(recovery.device, identity.device)
    XCTAssertEqual(recovery.uid, identity.uid)
    try assertNativeObject(at: moved, identity: recovery, descriptor: directory.descriptor)
    recoverNativeFixture(at: moved, identity: recovery, directory: directory)
    assertNativeAbsence(moved)
  }

  func testActualWrappersReportPostRemovalNativeFailureAndRetainedReplacement() throws {
    for ownership in [false, true] {
      for retained in [false, true] {
        let fixture = try NativeOwnershipFixture(prefix: "PostRemoval")
        let original = try NativeDirectoryCreationIdentity(at: fixture.directory)
        var replacement: NativeDirectoryCreationIdentity?
        var witness: OwnedDirectory?
        defer { recoverNativeFixture(at: fixture.directory, identity: replacement ?? original, directory: witness ?? fixture.owned) }
        var operations = NativeFixtureRemovalOperations()
        var observedAbsence = false
        operations.afterRemoval = { path in
          assertNativeAbsence(path)
          observedAbsence = true
          if retained {
            try! FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            replacement = try! NativeDirectoryCreationIdentity(at: path)
            witness = try! OwnedDirectory.open(path: path.path)
          }
        }
        if !retained { operations.lstat = { _, information in Darwin.fstat(-1, information) } }
        let options = XCTExpectedFailure.Options()
        let native = contextualError(
          NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)), operation: "Verify native fixture removal \(fixture.directory.path)")
        options.issueMatcher = {
          $0.compactDescription.contains(
            retained ? "Native fixture remains after removal: \(fixture.directory.path)" : native.localizedDescription)
        }
        XCTExpectFailure("Actual wrapper must report post-removal \(retained ? "retention" : "native failure")", options: options) {
          if ownership {
            fixture.clean(operations: operations)
          } else {
            removeOwnedDirectoryFixture(fixture.owned, operations: OwnedFixtureCleanupOperations(removal: operations))
          }
        }
        XCTAssertTrue(observedAbsence, "The checkpoint must follow actual removal")
        if retained {
          let creation = try XCTUnwrap(replacement)
          try assertNativeObject(at: fixture.directory, identity: creation, descriptor: XCTUnwrap(witness).descriptor)
          recoverNativeFixture(at: fixture.directory, identity: creation, directory: witness)
        }
        assertNativeAbsence(fixture.directory)
      }
    }
  }
}
