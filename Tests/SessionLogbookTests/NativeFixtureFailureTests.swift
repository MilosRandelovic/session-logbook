import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeFixtureFailureTests: XCTestCase {
  func testOwnedConstructorSyntheticDeviceForwarding() throws { try assertConstructorComparison(ownership: false, field: \.st_dev) }
  func testOwnedConstructorSyntheticInodeForwarding() throws { try assertConstructorComparison(ownership: false, field: \.st_ino) }
  func testOwnedConstructorSyntheticUIDForwarding() throws { try assertConstructorComparison(ownership: false, field: \.st_uid) }
  func testOwnershipConstructorSyntheticDeviceForwarding() throws { try assertConstructorComparison(ownership: true, field: \.st_dev) }
  func testOwnershipConstructorSyntheticInodeForwarding() throws { try assertConstructorComparison(ownership: true, field: \.st_ino) }
  func testOwnershipConstructorSyntheticUIDForwarding() throws { try assertConstructorComparison(ownership: true, field: \.st_uid) }

  private func assertConstructorComparison<Value: FixedWidthInteger>(ownership: Bool, field: WritableKeyPath<stat, Value>) throws {
    var created: URL?
    var identity: NativeDirectoryCreationIdentity?
    var opened: OwnedDirectory?
    var samples = 0
    var operations = NativeFixtureIdentityOperations()
    operations.fstat = { descriptor, information in
      samples += 1
      let result = Darwin.fstat(descriptor, information)
      if result == 0 { information.pointee[keyPath: field] &+= 1 }
      return result
    }
    let open: (_ path: String) throws -> OwnedDirectory = { path in
      let url = URL(fileURLWithPath: path)
      created = url
      identity = try NativeDirectoryCreationIdentity(at: url)
      let directory = try OwnedDirectory.open(path: path)
      opened = directory
      return directory
    }
    XCTAssertThrowsError(
      try ownership
        ? NativeOwnershipFixture(prefix: "SyntheticConstructor", openDirectory: open, identityOperations: operations).owned
        : makeOwnedDirectoryFixture(openDirectory: open, identityOperations: operations)
    ) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Opened fixture does not match its native creation identity: \(created!.path)").errorDescription)
    }
    XCTAssertEqual(samples, 1, "Constructor must consume the forwarded native sample exactly once")
    let path = try XCTUnwrap(created)
    let native = try XCTUnwrap(identity)
    let directory = try XCTUnwrap(opened)
    var information = stat()
    XCTAssertEqual(Darwin.fstat(directory.descriptor, &information), 0, "Opened native object must remain owned")
    XCTAssertEqual(information.st_dev, native.device)
    XCTAssertEqual(information.st_ino, native.inode)
    XCTAssertEqual(information.st_uid, native.uid)
    let result = Darwin.lstat(path.path, &information)
    let code = errno
    XCTAssertEqual(result, -1, "Constructor cleanup must remove its creation")
    if result == 0 {
      try assertNativeObject(at: path, identity: native, descriptor: directory.descriptor)
      try native.remove(at: path)
    } else {
      XCTAssertEqual(code, ENOENT)
    }
  }

  func testOwnedConstructorPreservesOperationalAndCleanupFailures() throws { try assertDoubleFailure(ownership: false) }
  func testOwnershipConstructorPreservesOperationalAndCleanupFailures() throws { try assertDoubleFailure(ownership: true) }

  private func assertDoubleFailure(ownership: Bool) throws {
    let parent = try NativeOwnershipFixture(prefix: "ConstructorDoubleFailure")
    defer { parent.clean() }
    let moved = parent.directory.appendingPathComponent("moved")
    var originalPath: URL?
    var originalIdentity: NativeDirectoryCreationIdentity?
    var originalDirectory: OwnedDirectory?
    var replacementIdentity: NativeDirectoryCreationIdentity?
    var replacementDirectory: OwnedDirectory?
    var initial: NSError?
    let open: (_ path: String) throws -> OwnedDirectory = { path in
      let original = URL(fileURLWithPath: path)
      originalPath = original
      originalIdentity = try NativeDirectoryCreationIdentity(at: original)
      originalDirectory = try OwnedDirectory.open(path: path)
      try FileManager.default.moveItem(at: original, to: moved)
      try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
      replacementIdentity = try NativeDirectoryCreationIdentity(at: original)
      replacementDirectory = try OwnedDirectory.open(path: path)
      do { return try OwnedDirectory.open(path: original.appendingPathComponent("missing").path) } catch {
        initial = error as NSError
        throw error
      }
    }
    XCTAssertThrowsError(
      try ownership
        ? NativeOwnershipFixture(prefix: "DoubleFailure", openDirectory: open).owned : makeOwnedDirectoryFixture(openDirectory: open)
    ) {
      let failure = $0 as NSError
      XCTAssertEqual(failure.domain, initial?.domain)
      XCTAssertEqual(failure.code, initial?.code)
      XCTAssertEqual((failure.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription, initial?.localizedDescription)
      XCTAssertTrue(failure.localizedDescription.contains("cleanup refused"))
      let cleanup = failure.userInfo["NativeFixtureCleanupError"] as? NSError
      XCTAssertEqual(
        cleanup?.localizedDescription,
        LogbookError.invalid("Native fixture creation identity changed before removal: \(originalPath!.path)").localizedDescription)
      XCTAssertEqual(initial?.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(initial?.code, Int(ENOENT))
      XCTAssertTrue(initial!.localizedDescription.contains("Open directory component missing"))
    }
    let original = try XCTUnwrap(originalPath)
    let movedIdentity = try NativeDirectoryCreationIdentity(at: moved)
    let creation = try XCTUnwrap(originalIdentity)
    guard movedIdentity.device == creation.device, movedIdentity.inode == creation.inode, movedIdentity.uid == creation.uid else {
      throw LogbookError.invalid("Moved original is not the constructor's native creation")
    }
    let replacement = try XCTUnwrap(replacementIdentity)
    try assertNativeObject(at: moved, identity: movedIdentity, descriptor: XCTUnwrap(originalDirectory).descriptor)
    try assertNativeObject(at: original, identity: replacement, descriptor: XCTUnwrap(replacementDirectory).descriptor)
    try movedIdentity.remove(at: moved)
    try replacement.remove(at: original)
  }
}
