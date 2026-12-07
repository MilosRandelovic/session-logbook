import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeFixtureCleanupTests: XCTestCase {
  func testOwnershipCleanupPreRemovalUnavailableIdentityPreservesReplacementAndOriginal() throws {
    let parent = try NativeOwnershipFixture(prefix: "UnavailableCleanupParent")
    defer { parent.clean() }
    let fixture = try NativeOwnershipFixture(prefix: "UnavailableCleanup")
    let moved = parent.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: fixture.directory, to: moved)
    let identity = try NativeDirectoryCreationIdentity(at: moved)
    defer { recoverNativeFixture(at: moved, identity: identity, directory: fixture.owned) }
    let bytes = Data("replacement witness".utf8)
    try bytes.write(to: fixture.directory)
    let witness = try FileHandle(forReadingFrom: fixture.directory)
    defer { try? witness.close() }
    var replacement = stat()
    XCTAssertEqual(Darwin.fstat(witness.fileDescriptor, &replacement), 0)
    var operations = NativeFixtureRemovalOperations()
    var removed = false
    operations.afterRemoval = { _ in removed = true }
    let options = XCTExpectedFailure.Options()
    options.issueMatcher = { $0.compactDescription.contains("Native fixture directory identity is unavailable: \(fixture.directory.path)") }
    XCTExpectFailure("Pre-removal proof must refuse a regular-file replacement", options: options) { fixture.clean(operations: operations) }
    XCTAssertFalse(removed)
    var retained = stat()
    XCTAssertEqual(Darwin.lstat(fixture.directory.path, &retained), 0)
    XCTAssertEqual(retained.st_ino, replacement.st_ino)
    XCTAssertEqual(retained.st_dev, replacement.st_dev)
    XCTAssertEqual(retained.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(try Data(contentsOf: fixture.directory), bytes)
    try assertNativeObject(at: moved, identity: identity, descriptor: fixture.owned.descriptor)
    try FileManager.default.removeItem(at: fixture.directory)
    recoverNativeFixture(at: moved, identity: identity, directory: fixture.owned)
    assertNativeAbsence(moved)
  }

  func testOwnedCleanupFinalComparisonPreservesPostMatchReplacementAndOriginal() throws {
    let parent = try NativeOwnershipFixture(prefix: "PostMatchReplacement")
    defer { parent.clean() }
    let directory = try makeOwnedDirectoryFixture()
    let original = try captureNativeFixtureIdentity(for: directory)
    let moved = parent.directory.appendingPathComponent("moved")
    var replacement: NativeDirectoryCreationIdentity?
    var witness: OwnedDirectory?
    var movedIdentity: NativeDirectoryCreationIdentity?
    defer {
      if let replacement { recoverNativeFixture(at: directory.url, identity: replacement, directory: witness) }
      if let movedIdentity {
        recoverNativeFixture(at: moved, identity: movedIdentity, directory: directory)
      } else {
        recoverNativeFixture(at: directory.url, identity: original, directory: directory)
      }
    }
    var operations = OwnedFixtureCleanupOperations()
    operations.afterPathMatch = { _ in
      try! FileManager.default.moveItem(at: directory.url, to: moved)
      movedIdentity = try! NativeDirectoryCreationIdentity(at: moved)
      try! FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: false)
      replacement = try! NativeDirectoryCreationIdentity(at: directory.url)
      witness = try! OwnedDirectory.open(path: directory.url.path)
    }
    let options = XCTExpectedFailure.Options()
    options.issueMatcher = {
      $0.compactDescription.contains("XCTAssertEqual failed")
        || $0.compactDescription.contains("Native fixture identity changed before cleanup")
    }
    XCTExpectFailure("Final comparison must refuse the still-present post-match replacement", options: options) {
      removeOwnedDirectoryFixture(directory, operations: operations)
    }
    let movedProof = try XCTUnwrap(movedIdentity)
    XCTAssertEqual(movedProof.device, original.device)
    XCTAssertEqual(movedProof.inode, original.inode)
    XCTAssertEqual(movedProof.uid, original.uid)
    try assertNativeObject(at: moved, identity: movedProof, descriptor: directory.descriptor)
    try assertNativeObject(at: directory.url, identity: XCTUnwrap(replacement), descriptor: XCTUnwrap(witness).descriptor)
  }

  func testActualRecoveryRefusesMismatchedCapabilityAndPreservesTarget() throws {
    let target = try makeOwnedDirectoryFixture()
    let identity = try captureNativeFixtureIdentity(for: target)
    defer { recoverNativeFixture(at: target.url, identity: identity, directory: target) }
    let other = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(other) }
    let options = XCTExpectedFailure.Options()
    options.issueMatcher = {
      $0.compactDescription.contains(
        "Native fixture fallback cleanup refused: \(LogbookError.invalid("Independent native recovery proof failed: \(target.url.path)"))")
    }
    XCTExpectFailure("Recovery must refuse a capability belonging to another native directory", options: options) {
      recoverNativeFixture(at: target.url, identity: identity, directory: other)
    }
    try assertNativeObject(at: target.url, identity: identity, descriptor: target.descriptor)
    recoverNativeFixture(at: target.url, identity: identity, directory: target)
    assertNativeAbsence(target.url)
  }

  func testOwnedCleanupWrapperRemovesItsNativeDirectory() throws {
    let directory = try makeOwnedDirectoryFixture()
    let identity = try captureNativeFixtureIdentity(for: directory)
    defer { recoverNativeFixture(at: directory.url, identity: identity, directory: directory) }
    removeOwnedDirectoryFixture(directory)
    assertNativeAbsence(directory.url)
  }

  func testOwnershipCleanupWrapperRemovesItsNativeDirectory() throws {
    let fixture = try NativeOwnershipFixture(prefix: "ActualCleanup")
    let creation = try captureNativeFixtureIdentity(for: fixture.owned)
    defer { recoverNativeFixture(at: fixture.directory, identity: creation, directory: fixture.owned) }
    fixture.clean()
    assertNativeAbsence(fixture.directory)
  }

  func testActualCleanupWrappersReportReplacementRefusalAndRecoverOriginal() throws {
    for ownership in [false, true] { try exerciseReplacementRefusal(ownership: ownership) }
  }

  func testReplacementOpeningFailureRecoversProvenRoots() throws { try assertExceptionalRecovery(.opening) }
  func testReplacementVerificationFailureRecoversProvenRoots() throws { try assertExceptionalRecovery(.verification) }
  func testOriginalRestorationFailureRecoversProvenRoots() throws { try assertExceptionalRecovery(.restoration) }

  private enum ReplacementFailure { case opening, verification, restoration }

  private func assertExceptionalRecovery(_ failure: ReplacementFailure) throws {
    for ownership in [false, true] {
      var roots: (original: URL, parent: URL)?
      var replacement: (path: URL, identity: NativeDirectoryCreationIdentity)?
      var firstError: NSError?
      var expectedOperation = ""
      let expectedCode: Int32 = failure == .verification ? EBADF : ENOENT
      defer { if let replacement { recoverNativeFixture(at: replacement.path, identity: replacement.identity) } }
      XCTAssertThrowsError(
        try exerciseReplacementRefusal(
          ownership: ownership,
          openReplacement: { path in
            guard failure == .opening else { return try OwnedDirectory.open(path: path) }
            let missing = URL(fileURLWithPath: path).appendingPathComponent("missing").path
            expectedOperation = "Open directory component missing in \(missing)"
            do { return try OwnedDirectory.open(path: missing) } catch {
              firstError = error as NSError
              throw error
            }
          },
          verifyReplacement: { directory, path, identity in
            guard failure == .verification else {
              return try assertNativeObject(at: path, identity: identity, descriptor: directory.descriptor)
            }
            var operations = NativeFixtureIdentityOperations()
            operations.fstat = { _, information in Darwin.fstat(-1, information) }
            expectedOperation = "Inspect independent native recovery descriptor \(path.path)"
            do { try assertNativeObject(at: path, identity: identity, descriptor: directory.descriptor, operations: operations) } catch {
              firstError = error as NSError
              throw error
            }
          },
          restoreOriginal: { moved, original in
            guard failure == .restoration else { return try FileManager.default.moveItem(at: moved, to: original) }
            let missing = moved.deletingLastPathComponent().appendingPathComponent("missing/original")
            let result = Darwin.rename(moved.path, missing.path)
            let code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, ENOENT)
            expectedOperation = "Restore original fixture \(original.path)"
            let error = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(code)), operation: expectedOperation)
            firstError = error
            throw error
          }, observeFixture: { roots = ($0, $1) }, observeReplacement: { replacement = ($0, $1) })
      ) {
        assertNativePOSIXRefusal($0, code: expectedCode, operation: expectedOperation)
        XCTAssertEqual(($0 as NSError).localizedDescription, firstError?.localizedDescription)
      }
      let created = try XCTUnwrap(roots)
      XCTAssertNotNil(replacement)
      XCTAssertNotNil(firstError)
      assertNativeAbsence(created.original)
      assertNativeAbsence(created.parent)
    }
  }

  private func exerciseReplacementRefusal(
    ownership: Bool, openReplacement: (_ path: String) throws -> OwnedDirectory = { try OwnedDirectory.open(path: $0) },
    verifyReplacement: (_ directory: OwnedDirectory, _ path: URL, _ identity: NativeDirectoryCreationIdentity) throws -> Void = {
      try assertNativeObject(at: $1, identity: $2, descriptor: $0.descriptor)
    }, restoreOriginal: (_ moved: URL, _ original: URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
    observeFixture: (_ original: URL, _ parent: URL) -> Void = { _, _ in },
    observeReplacement: (_ path: URL, _ identity: NativeDirectoryCreationIdentity) -> Void = { _, _ in }
  ) throws {
    let parent = try NativeOwnershipFixture(prefix: "CleanupRecovery")
    defer { parent.clean() }
    let fixture = try NativeOwnershipFixture(prefix: "CleanupReplacement")
    let original = try captureNativeFixtureIdentity(for: fixture.owned)
    defer { recoverNativeFixture(at: fixture.directory, identity: original, directory: fixture.owned) }
    observeFixture(fixture.directory, parent.directory)
    let moved = parent.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: fixture.directory, to: moved)
    let recovery = try NativeDirectoryCreationIdentity(at: moved)
    XCTAssertEqual(recovery.device, original.device)
    XCTAssertEqual(recovery.inode, original.inode)
    XCTAssertEqual(recovery.uid, original.uid)
    try {
      try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false)
      let replacement = try NativeDirectoryCreationIdentity(at: fixture.directory)
      defer { recoverNativeFixture(at: fixture.directory, identity: replacement) }
      observeReplacement(fixture.directory, replacement)
      let replacementDirectory = try openReplacement(fixture.directory.path)
      try verifyReplacement(replacementDirectory, fixture.directory, replacement)
      XCTAssertNotEqual(replacement.inode, original.inode)
      let options = XCTExpectedFailure.Options()
      options.issueMatcher = { issue in
        issue.compactDescription.contains(
          ownership ? "Native fixture creation identity changed before removal" : "Owned fixture identity changed before cleanup")
      }
      XCTExpectFailure("Actual cleanup must report refusal of an unproven replacement", options: options) {
        if ownership { fixture.clean() } else { removeOwnedDirectoryFixture(fixture.owned) }
      }
      try assertNativeObject(at: moved, identity: recovery, descriptor: fixture.owned.descriptor)
      try assertNativeObject(at: fixture.directory, identity: replacement, descriptor: replacementDirectory.descriptor)
    }()
    assertNativeAbsence(fixture.directory)
    try restoreOriginal(moved, fixture.directory)
    try assertNativeObject(at: fixture.directory, identity: original, descriptor: fixture.owned.descriptor)
    if ownership { fixture.clean() } else { removeOwnedDirectoryFixture(fixture.owned) }
    assertNativeAbsence(fixture.directory)
    assertNativeAbsence(moved)
  }
}

func recoverNativeFixture(
  at path: URL, identity: NativeDirectoryCreationIdentity, directory: OwnedDirectory? = nil, file: StaticString = #filePath,
  line: UInt = #line
) {
  var information = stat()
  let result = Darwin.lstat(path.path, &information)
  let code = errno
  if result == -1, code == ENOENT { return }
  do {
    guard result == 0 else {
      throw contextualError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(code)), operation: "Inspect native fixture recovery path \(path.path)")
    }
    let capability = try directory ?? OwnedDirectory.open(path: path.path)
    try assertNativeObject(at: path, identity: identity, descriptor: capability.descriptor)
    try identity.remove(at: path)
  } catch { XCTFail("Native fixture fallback cleanup refused: \(error)", file: file, line: line) }
}

func captureNativeFixtureIdentity(
  for directory: OwnedDirectory, operations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()
) throws -> NativeDirectoryCreationIdentity {
  do {
    let identity = try NativeDirectoryCreationIdentity(at: directory.url, operations: operations)
    try assertNativeObject(at: directory.url, identity: identity, descriptor: directory.descriptor, operations: operations)
    return identity
  } catch {
    removeOwnedDirectoryFixture(directory)
    throw error
  }
}
