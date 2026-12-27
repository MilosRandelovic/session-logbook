import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeChildIdentityTests: XCTestCase {
  func testNativeMCPHomeCanonicalComparison() throws { try assertHomeComparison(configuration: false, field: "canonical") }
  func testNativeMCPHomeDeviceComparison() throws { try assertHomeComparison(configuration: false, field: "device") }
  func testNativeMCPHomeInodeComparison() throws { try assertHomeComparison(configuration: false, field: "inode") }
  func testNativeMCPHomeUIDComparison() throws { try assertHomeComparison(configuration: false, field: "uid") }
  func testNativeMCPHomeOwnershipComparison() throws { try assertHomeComparison(configuration: false, field: "ownership") }
  func testNativeConfigHomeCanonicalComparison() throws { try assertHomeComparison(configuration: true, field: "canonical") }
  func testNativeConfigHomeDeviceComparison() throws { try assertHomeComparison(configuration: true, field: "device") }
  func testNativeConfigHomeInodeComparison() throws { try assertHomeComparison(configuration: true, field: "inode") }
  func testNativeConfigHomeUIDComparison() throws { try assertHomeComparison(configuration: true, field: "uid") }
  func testNativeConfigHomeOwnershipComparison() throws { try assertHomeComparison(configuration: true, field: "ownership") }

  private func assertHomeComparison(configuration: Bool, field: String) throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeHomeComparison")
    defer { fixture.clean() }
    let home = URL(fileURLWithPath: canonicalPath(fixture.directory))
    let native = try NativeDirectoryCreationIdentity(at: home)
    let prefix = configuration ? "SESSIONLOGBOOK_TEST_CONFIG_" : "SESSIONLOGBOOK_TEST_MCP_"
    let child: MCPFixtureChild = configuration ? .configuration : .wire
    let refusal =
      configuration
      ? "Configuration child home does not match its owned native creation" : "MCP wire child home does not match its owned native creation"
    var environment = ProcessInfo.processInfo.environment.filter {
      !$0.key.hasPrefix("SESSIONLOGBOOK_TEST_MCP_") && !$0.key.hasPrefix("SESSIONLOGBOOK_TEST_CONFIG_")
    }
    environment["HOME"] = home.path
    environment["CFFIXED_USER_HOME"] = home.path
    environment[prefix + "HOME"] = native.canonical
    environment[prefix + "DEVICE"] = String(native.device)
    environment[prefix + "INODE"] = String(native.inode)
    environment[prefix + "UID"] = String(native.uid)
    environment[prefix + "COMPARISON_CONTROL"] = "1"
    func launch(_ variables: [String: String]) throws -> SubprocessOutput {
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: child.arguments, timeout: 20, maximumOutputBytes: 256 * 1_024,
        standardInput: Data("unread fixture input\n".utf8), environment: variables, afterLaunch: nil)
    }
    // Expected and sampled mismatches change one field only; ownership changes both UID fields together.
    for sampled in field == "ownership" ? [true] : [false, true] {
      var fault = environment
      if sampled { fault[prefix + "SAMPLED_FIELD"] = field }
      if !sampled || field == "ownership" {
        switch field {
        case "canonical": fault[prefix + "HOME"] = native.canonical + "/different"
        case "device": fault[prefix + "DEVICE"] = String(native.device &+ 1)
        case "inode": fault[prefix + "INODE"] = String(native.inode &+ 1)
        default: fault[prefix + "UID"] = String(native.uid &+ 1)
        }
      }
      let output = try launch(fault)
      let diagnostic = String(decoding: output.standardOutput + output.standardError, as: UTF8.self)
      XCTAssertEqual(output.status, 1, diagnostic)
      XCTAssertTrue(diagnostic.contains(refusal), "Exact home comparison must refuse: \(diagnostic)")
      for forbidden in [
        "NATIVE_HOME_COMPARISON_ACCEPTED", "MCP_WIRE_INPUT_READ_STARTED", "CONFIG_STORE_ENUMERATION_STARTED", "MCP_WIRE_EXECUTING",
        "\"jsonrpc\"",
      ] { XCTAssertFalse(diagnostic.contains(forbidden), "Refusal must precede input, enumeration and protocol output: \(forbidden)") }
      try assertNativeObject(at: home, identity: native, descriptor: fixture.owned.descriptor)
    }
    let recovered = try launch(environment)
    let diagnostic = String(decoding: recovered.standardOutput + recovered.standardError, as: UTF8.self)
    XCTAssertEqual(recovered.status, 0, diagnostic)
    XCTAssertTrue(diagnostic.contains("NATIVE_HOME_COMPARISON_ACCEPTED"), diagnostic)
    XCTAssertFalse(diagnostic.contains(refusal), diagnostic)
    try assertNativeObject(at: home, identity: native, descriptor: fixture.owned.descriptor)
  }
}

private func assertNativeObject(at path: URL, identity: NativeDirectoryCreationIdentity, descriptor: Int32) throws {
  var pathInformation = stat()
  var descriptorInformation = stat()
  let pathResult = Darwin.lstat(path.path, &pathInformation)
  let pathError = errno
  guard pathResult == 0 else {
    throw contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(pathError)), operation: "Inspect independent native recovery path \(path.path)")
  }
  let descriptorResult = Darwin.fstat(descriptor, &descriptorInformation)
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
  let resolution = Darwin.realpath(path.path, nil)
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
