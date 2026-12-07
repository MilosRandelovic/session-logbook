import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeFixtureIdentityTests: XCTestCase {
  private enum IdentityField { case device, inode, uid }

  func testSyntheticCreationUIDOnlyMismatch() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let creation = try NativeDirectoryCreationIdentity(at: fixture.url)
    var operations = NativeFixtureIdentityOperations()
    operations.lstat = { path, information in
      let result = Darwin.lstat(path, information)
      if result == 0 { information.pointee.st_uid &+= 1 }
      return result
    }
    XCTAssertThrowsError(try NativeDirectoryCreationIdentity(at: fixture.url, operations: operations)) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Native fixture directory identity is unavailable: \(fixture.url.path)").errorDescription)
    }
    try assertNativeObject(at: fixture.url, identity: creation, descriptor: fixture.descriptor)
    XCTAssertNoThrow(try NativeDirectoryCreationIdentity(at: fixture.url))
  }

  func testSyntheticOpenedDeviceOnlyMismatch() throws { try assertOpenedMismatch(\.st_dev) }
  func testSyntheticOpenedInodeOnlyMismatch() throws { try assertOpenedMismatch(\.st_ino) }
  func testSyntheticOpenedUIDOnlyMismatch() throws { try assertOpenedMismatch(\.st_uid) }

  private func assertOpenedMismatch<Value: FixedWidthInteger>(
    _ field: WritableKeyPath<stat, Value>, file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture, file: file, line: line) }
    let creation = try NativeDirectoryCreationIdentity(at: fixture.url)
    var operations = NativeFixtureIdentityOperations()
    operations.fstat = { descriptor, information in
      let result = Darwin.fstat(descriptor, information)
      if result == 0 { information.pointee[keyPath: field] &+= 1 }
      return result
    }
    XCTAssertThrowsError(try creation.verifyOpened(fixture, at: fixture.url, operations: operations), file: file, line: line) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Opened fixture does not match its native creation identity: \(fixture.url.path)").errorDescription,
        file: file, line: line)
    }
    try assertNativeObject(at: fixture.url, identity: creation, descriptor: fixture.descriptor, file: file, line: line)
    XCTAssertNoThrow(try creation.verifyOpened(fixture, at: fixture.url), file: file, line: line)
  }

  func testSyntheticRemovalDeviceOnlyMismatch() throws { try assertRemovalMismatch(.device) }
  func testSyntheticRemovalInodeOnlyMismatch() throws { try assertRemovalMismatch(.inode) }
  func testSyntheticRemovalUIDOnlyMismatch() throws { try assertRemovalMismatch(.uid) }

  private func assertRemovalMismatch(_ field: IdentityField, file: StaticString = #filePath, line: UInt = #line) throws {
    let parent = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(parent, file: file, line: line) }
    let path = parent.url.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    let real = try NativeDirectoryCreationIdentity(at: path)
    let opened = try OwnedDirectory.open(path: path.path)
    let expected = NativeDirectoryCreationIdentity(
      canonical: real.canonical, device: real.device &+ (field == .device ? 1 : 0), inode: real.inode &+ (field == .inode ? 1 : 0),
      uid: real.uid &+ (field == .uid ? 1 : 0))
    XCTAssertThrowsError(try expected.remove(at: path), file: file, line: line) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Native fixture creation identity changed before removal: \(path.path)").errorDescription, file: file,
        line: line)
    }
    // Synthetic expected metadata is never cleanup authority; recovery uses live native proof.
    var information = stat()
    let result = Darwin.lstat(path.path, &information)
    XCTAssertEqual(result, 0, "Refusal must preserve the native target", file: file, line: line)
    if result == 0 {
      try assertNativeObject(at: path, identity: real, descriptor: opened.descriptor, file: file, line: line)
      try real.remove(at: path)
    } else {
      XCTAssertEqual(errno, ENOENT, "A wrongly removed target must not be cleaned again", file: file, line: line)
    }
    assertNativeAbsence(path, file: file, line: line)
  }

  func testCanonicalOnlyRemovalRefusesMovedSameNativeObject() throws {
    let parent = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(parent) }
    let original = parent.url.appendingPathComponent("original")
    let moved = parent.url.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    let creation = try NativeDirectoryCreationIdentity(at: original)
    let opened = try OwnedDirectory.open(path: original.path)
    try FileManager.default.moveItem(at: original, to: moved)
    let recovery = try NativeDirectoryCreationIdentity(at: moved)
    XCTAssertNotEqual(creation.canonical, recovery.canonical)
    XCTAssertEqual(creation.device, recovery.device)
    XCTAssertEqual(creation.inode, recovery.inode)
    XCTAssertEqual(creation.uid, recovery.uid)
    XCTAssertThrowsError(try creation.remove(at: moved)) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Native fixture creation identity changed before removal: \(moved.path)").errorDescription)
    }
    var information = stat()
    let result = Darwin.lstat(moved.path, &information)
    XCTAssertEqual(result, 0, "Canonical refusal must preserve the moved original")
    if result == 0 {
      try assertNativeObject(at: moved, identity: recovery, descriptor: opened.descriptor)
      try recovery.remove(at: moved)
    } else {
      XCTAssertEqual(errno, ENOENT, "A wrongly removed original must not be cleaned again")
    }
    assertNativeAbsence(original)
    assertNativeAbsence(moved)
  }

  func testSyntheticIndependentRecoveryCurrentOwnerRefusalPreservesNativeObject() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let real = try NativeDirectoryCreationIdentity(at: fixture.url)
    let synthetic = NativeDirectoryCreationIdentity(canonical: real.canonical, device: real.device, inode: real.inode, uid: real.uid &+ 1)
    var operations = NativeFixtureIdentityOperations()
    operations.lstat = { path, information in
      let result = Darwin.lstat(path, information)
      if result == 0 { information.pointee.st_uid = synthetic.uid }
      return result
    }
    operations.fstat = { descriptor, information in
      let result = Darwin.fstat(descriptor, information)
      if result == 0 { information.pointee.st_uid = synthetic.uid }
      return result
    }
    XCTAssertThrowsError(
      try assertNativeObject(at: fixture.url, identity: synthetic, descriptor: fixture.descriptor, operations: operations)
    ) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Independent native recovery proof failed: \(fixture.url.path)").errorDescription)
    }
    try assertNativeObject(at: fixture.url, identity: real, descriptor: fixture.descriptor)
    XCTAssertTrue(fixture.matchesCurrentPath)
  }

  func testIndependentRecoveryLstatFailurePreservesPOSIXContext() throws { try assertRecoveryFailure("path") }
  func testIndependentRecoveryFstatFailurePreservesPOSIXContext() throws { try assertRecoveryFailure("descriptor") }
  func testIndependentRecoveryRealpathFailurePreservesPOSIXContext() throws { try assertRecoveryFailure("resolution") }

  private func assertRecoveryFailure(_ fault: String) throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let identity = try NativeDirectoryCreationIdentity(at: fixture.url)
    let missing = fixture.url.appendingPathComponent("missing").path
    var operations = NativeFixtureIdentityOperations()
    let operation: String
    let code: Int32
    switch fault {
    case "path":
      operations.lstat = { _, information in Darwin.lstat(missing, information) }
      operation = "Inspect independent native recovery path \(fixture.url.path)"
      code = ENOENT
    case "descriptor":
      operations.fstat = { _, information in Darwin.fstat(-1, information) }
      operation = "Inspect independent native recovery descriptor \(fixture.url.path)"
      code = EBADF
    default:
      operations.realpath = { _ in Darwin.realpath(missing, nil) }
      operation = "Resolve independent native recovery path \(fixture.url.path)"
      code = ENOENT
    }
    XCTAssertThrowsError(
      try assertNativeObject(at: fixture.url, identity: identity, descriptor: fixture.descriptor, operations: operations)
    ) { assertNativePOSIXRefusal($0, code: code, operation: operation) }
    // Recovery and cleanup use the actual native samples, independently of the fault seam.
    try assertNativeObject(at: fixture.url, identity: identity, descriptor: fixture.descriptor)
    XCTAssertTrue(fixture.matchesCurrentPath)
  }
}

func assertNativeAbsence(_ path: URL, file: StaticString = #filePath, line: UInt = #line) {
  var information = stat()
  let result = Darwin.lstat(path.path, &information)
  let errorNumber = errno
  XCTAssertEqual(result, -1, file: file, line: line)
  XCTAssertEqual(errorNumber, ENOENT, file: file, line: line)
}

func assertNativeObject(
  at path: URL, identity: NativeDirectoryCreationIdentity, descriptor: Int32,
  operations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations(), file: StaticString = #filePath, line: UInt = #line
) throws {
  var pathInformation = stat()
  var descriptorInformation = stat()
  let pathResult = operations.lstat(path.path, &pathInformation)
  let pathError = errno
  guard pathResult == 0 else {
    throw contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(pathError)), operation: "Inspect independent native recovery path \(path.path)")
  }
  let descriptorResult = operations.fstat(descriptor, &descriptorInformation)
  let descriptorError = errno
  guard descriptorResult == 0 else {
    throw contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(descriptorError)),
      operation: "Inspect independent native recovery descriptor \(path.path)")
  }
  guard pathInformation.st_mode & S_IFMT == S_IFDIR, descriptorInformation.st_mode & S_IFMT == S_IFDIR,
    pathInformation.st_dev == identity.device, descriptorInformation.st_dev == identity.device, pathInformation.st_ino == identity.inode,
    descriptorInformation.st_ino == identity.inode, pathInformation.st_uid == identity.uid, descriptorInformation.st_uid == identity.uid,
    identity.uid == getuid()
  else { throw LogbookError.invalid("Independent native recovery proof failed: \(path.path)") }
  let resolution = operations.realpath(path.path)
  let resolutionError = errno
  guard let resolved = resolution else {
    throw contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(resolutionError)), operation: "Resolve independent native recovery path \(path.path)")
  }
  defer { free(resolved) }
  guard Data(String(cString: resolved).utf8) == Data(identity.canonical.utf8) else {
    throw LogbookError.invalid("Independent canonical recovery proof failed: \(path.path)")
  }
}
