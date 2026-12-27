import Darwin
import Foundation
import XCTest

@testable import LogbookCore

// The lock records native PID ownership independently of the capture's completion state.
private final class NativeWireOwner: @unchecked Sendable {
  private let lock = NSLock()
  private var started = false
  private var joined = false
  private var processID: pid_t?
  private var pendingCleanup: (@Sendable () -> Void)?
  let waitPermitted: @Sendable () -> Bool

  init(waitPermitted: @escaping @Sendable () -> Bool) { self.waitPermitted = waitPermitted }

  func didStart() { lock.withLock { started = true } }

  func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
    let (result, cleanup) = lock.withLock { () -> (ChildWaitResult, (@Sendable () -> Void)?) in
      processID = pid
      guard waitPermitted() else { return (.running, nil) }
      let result = DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
      if case .exited = result { joined = true }
      if case .failed(ECHILD) = result { joined = true }
      let cleanup = joined ? pendingCleanup : nil
      if joined { pendingCleanup = nil }
      return (result, cleanup)
    }
    cleanup?()
    return result
  }

  func cleanAfterJoin(_ cleanup: @escaping @Sendable () -> Void) {
    let cleanNow = lock.withLock {
      if !started || joined { return true }
      pendingCleanup = cleanup
      return false
    }
    if cleanNow { cleanup() }
  }

  var hasPendingChild: Bool { lock.withLock { started && !joined } }
  var pendingPID: pid_t? { lock.withLock { joined ? nil : processID } }
}

// Only a fixture launch carries the child argument. Selecting the same test normally runs the parent.
enum MCPFixtureChild: String {
  case wire = "testMCPWireCaptureEstablishesOwnedChildHome"
  case configuration = "testActualDefaultGitRoutesIgnoreOwnedHomeAndXDGConfiguration"

  private static let option = "-SessionLogbookFixtureChild"

  var isRunning: Bool { zip(CommandLine.arguments, CommandLine.arguments.dropFirst()).contains { $0 == Self.option && $1 == rawValue } }

  var arguments: [String] {
    [
      "xctest", Self.option, rawValue, "-XCTest", "SessionLogbookTests.MCPServerTests/\(rawValue)",
      Bundle(for: MCPServerTests.self).bundleURL.path,
    ]
  }
}

// XCTest verifies Foundation home, then exec replaces it: the outer capture owns the MCP's same PID.
enum MCPWireFixture {
  private struct Invocation: Codable {
    let databasePath: String
    let environment: [String: String]
    var arguments: [String] = []
  }

  static func capture(
    standardInput: Data, databaseURL: URL, environment: [String: String] = [:], arguments: [String] = [], timeout: TimeInterval = 30,
    maximumOutputBytes: Int = 1_024 * 1_024, prepareHome: ((_ home: URL) throws -> Void)? = nil, afterLaunch: (() throws -> Void)? = nil,
    afterExec: ((_ pid: pid_t, _ home: URL) throws -> Void)? = nil, nativeWaitPermitted: @escaping @Sendable () -> Bool = { true }
  ) throws -> SubprocessOutput {
    let fixture = try NativeOwnershipFixture(prefix: "MCPWireHome")
    let owner = NativeWireOwner(waitPermitted: nativeWaitPermitted)
    defer {
      if owner.hasPendingChild { print("MCP_WIRE_HOME_RETAINED \(fixture.directory.path)") }
      owner.cleanAfterJoin { fixture.clean() }
    }
    let home = URL(fileURLWithPath: canonicalPath(fixture.directory))
    let identity = try NativeDirectoryCreationIdentity(at: home)
    for store in [".codex/sessions", ".claude/projects"] {
      try FileManager.default.createDirectory(at: home.appendingPathComponent(store), withIntermediateDirectories: true)
    }
    try prepareHome?(home)
    let invocation = Invocation(databasePath: databaseURL.path, environment: environment, arguments: arguments)
    try JSONEncoder().encode(invocation).write(to: home.appendingPathComponent("invocation.json"))
    var childEnvironment = ProcessInfo.processInfo.environment
    childEnvironment["CFFIXED_USER_HOME"] = home.path
    childEnvironment["HOME"] = home.path
    childEnvironment["SESSIONLOGBOOK_TEST_MCP_HOME"] = home.path
    childEnvironment["SESSIONLOGBOOK_TEST_MCP_DEVICE"] = String(identity.device)
    childEnvironment["SESSIONLOGBOOK_TEST_MCP_INODE"] = String(identity.inode)
    childEnvironment["SESSIONLOGBOOK_TEST_MCP_UID"] = String(identity.uid)
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.waitForChild = owner.wait
    let child = try capture.run(
      executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: MCPFixtureChild.wire.arguments, timeout: timeout,
      maximumOutputBytes: max(maximumOutputBytes, 512 * 1_024), standardInput: standardInput, environment: childEnvironment,
      afterLaunch: {
        owner.didStart()
        let deadline = ContinuousClock().now.advanced(by: .seconds(20))
        while owner.hasPendingChild && !FileManager.default.fileExists(atPath: home.appendingPathComponent("exec-ready").path) {
          try Task.checkCancellation()
          guard ContinuousClock().now < deadline else { throw SubprocessError.timedOut("native MCP fixture startup") }
          Thread.sleep(forTimeInterval: 0.01)
        }
        if let afterExec {
          var executedPID: pid_t?
          while ContinuousClock().now < deadline {
            try Task.checkCancellation()
            guard let pid = owner.pendingPID else { throw LogbookError.invalid("MCP exited before its native exec observation") }
            let state = try SubprocessCapture(runtime: fixtureRuntime).run(
              executable: URL(fileURLWithPath: "/bin/ps"), arguments: ["-p", String(pid), "-o", "comm="], timeout: 1)
            if state.status == 0, String(decoding: state.standardOutput, as: UTF8.self).contains("session-logbook-mcp"),
              owner.hasPendingChild
            {
              executedPID = pid
              break
            }
            Thread.sleep(forTimeInterval: 0.01)
          }
          guard let executedPID else { throw SubprocessError.timedOut("native MCP exec observation") }
          try afterExec(executedPID, home)
        }
        try afterLaunch?()
      })
    let diagnostic = String(decoding: child.standardOutput + child.standardError, as: UTF8.self)
    let boundary = executionBoundary(home.path)
    guard let stdoutBoundary = child.standardOutput.range(of: boundary), let stderrBoundary = child.standardError.range(of: boundary) else {
      throw LogbookError.invalid("Owned MCP wire child failed: \(diagnostic)")
    }
    let output = Data(child.standardOutput.suffix(from: stdoutBoundary.upperBound))
    let error = Data(child.standardError.suffix(from: stderrBoundary.upperBound))
    guard output.count <= maximumOutputBytes, error.count <= maximumOutputBytes else {
      throw SubprocessError.outputLimit("session-logbook-mcp")
    }
    return SubprocessOutput(status: child.status, standardOutput: output, standardError: error)
  }

  static func captureInteractive(databaseURL: URL, standardInput: Data? = nil, arguments: [String] = []) throws -> SubprocessOutput {
    let fixture = try NativeOwnershipFixture(prefix: "MCPInteractiveHome")
    let owner = NativeWireOwner(waitPermitted: { true })
    defer { owner.cleanAfterJoin { fixture.clean() } }
    let home = URL(fileURLWithPath: canonicalPath(fixture.directory))
    let identity = try NativeDirectoryCreationIdentity(at: home)
    for store in [".codex/sessions", ".claude/projects"] {
      try FileManager.default.createDirectory(at: home.appendingPathComponent(store), withIntermediateDirectories: true)
    }
    try JSONEncoder().encode(Invocation(databasePath: databaseURL.path, environment: [:], arguments: arguments)).write(
      to: home.appendingPathComponent("invocation.json"))
    var environment = ProcessInfo.processInfo.environment
    environment["CFFIXED_USER_HOME"] = home.path
    environment["HOME"] = home.path
    environment["SESSIONLOGBOOK_TEST_MCP_HOME"] = home.path
    environment["SESSIONLOGBOOK_TEST_MCP_DEVICE"] = String(identity.device)
    environment["SESSIONLOGBOOK_TEST_MCP_INODE"] = String(identity.inode)
    environment["SESSIONLOGBOOK_TEST_MCP_UID"] = String(identity.uid)
    let input = Pipe()
    let output = Pipe()
    let error = Pipe()
    defer {
      for pipe in [input, output, error] {
        pipe.fileHandleForReading.closeFile()
        pipe.fileHandleForWriting.closeFile()
      }
    }
    var options = DescriptorProcessOptions()
    options.waitForChild = owner.wait
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: MCPFixtureChild.wire.arguments, output: output, error: error,
      standardInput: input.fileHandleForReading, environment: environment, options: options)
    owner.didStart()
    input.fileHandleForReading.closeFile()
    defer {
      input.fileHandleForWriting.closeFile()
      if process.isRunning { process.kill() }
      XCTAssertEqual(process.wait(timeout: .now() + 5), .success, "Interactive child must join before home cleanup")
    }
    var streams = [Data(), Data()]
    var ended = [false, false]
    let descriptors = [output.fileHandleForReading.fileDescriptor, error.fileHandleForReading.fileDescriptor]
    func pump(until deadline: ContinuousClock.Instant) throws {
      try Task.checkCancellation()
      guard ContinuousClock().now < deadline else { throw SubprocessError.timedOut("interactive MCP response with stdin open") }
      var polling = descriptors.enumerated().map { pollfd(fd: ended[$0.offset] ? -1 : $0.element, events: Int16(POLLIN), revents: 0) }
      let ready = polling.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), 20) }
      let pollError = ready < 0 ? errno : 0
      if ready < 0, pollError == EINTR { return }
      guard ready >= 0 else {
        throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(pollError)), operation: "Poll interactive MCP output")
      }
      for index in polling.indices where polling[index].revents != 0 {
        var bytes = [UInt8](repeating: 0, count: 4_096)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptors[index], $0.baseAddress, $0.count) }
        let readError = count < 0 ? errno : 0
        if count < 0, readError == EINTR { continue }
        guard count >= 0 else {
          throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(readError)), operation: "Read interactive MCP output")
        }
        guard streams[index].count + count <= 512 * 1_024 else { throw SubprocessError.outputLimit("interactive MCP") }
        if count == 0 { ended[index] = true } else { streams[index].append(contentsOf: bytes.prefix(count)) }
      }
    }
    let boundary = executionBoundary(home.path)
    let startup = ContinuousClock().now.advanced(by: .seconds(20))
    while streams.contains(where: { $0.range(of: boundary) == nil }) { try pump(until: startup) }
    if let standardInput {
      let descriptor = input.fileHandleForWriting.fileDescriptor
      guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else {
        throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), operation: "Configure interactive MCP producer")
      }
      let deadline = ContinuousClock().now.advanced(by: .seconds(2))
      var offset = 0
      while offset < standardInput.count {
        try pump(until: deadline)
        let count = standardInput.withUnsafeBytes {
          Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), min(4_096, $0.count - offset))
        }
        let writeError = count < 0 ? errno : 0
        if count < 0, writeError == EINTR || writeError == EAGAIN { continue }
        guard count > 0 else {
          throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(writeError)), operation: "Write interactive MCP input")
        }
        offset += count
      }
      while ended.contains(false) { try pump(until: deadline) }
      guard process.wait(timeout: .now() + 2) == .success else { throw SubprocessError.timedOut("interactive hook exit with stdin open") }
      XCTAssertGreaterThanOrEqual(fcntl(descriptor, F_GETFD), 0, "Hook must exit before input EOF")
    } else {
      for id in [1, 2] {
        try input.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}\n".utf8))
        let deadline = ContinuousClock().now.advanced(by: .seconds(2))
        func hasResponse() throws -> Bool {
          let start = try XCTUnwrap(streams[0].range(of: boundary)).upperBound
          let records = streams[0].suffix(from: start).split(separator: 10)
          return records.contains {
            guard let value = try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] else { return false }
            return value["id"] as? Int == id && value["result"] != nil && value["error"] == nil
          }
        }
        while try !hasResponse() { try pump(until: deadline) }
        XCTAssertGreaterThanOrEqual(fcntl(input.fileHandleForWriting.fileDescriptor, F_GETFD), 0, "Response must precede input EOF")
      }
    }
    input.fileHandleForWriting.closeFile()
    let drainDeadline = ContinuousClock().now.advanced(by: .seconds(5))
    while ended.contains(false) { try pump(until: drainDeadline) }
    guard process.wait(timeout: .now() + 5) == .success else { throw SubprocessError.timedOut("interactive MCP native join") }
    XCTAssertFalse(owner.hasPendingChild, "Native ownership must end before fixture cleanup")
    let starts = try streams.map { try XCTUnwrap($0.range(of: boundary)).upperBound }
    return SubprocessOutput(
      status: try process.terminationStatus(), standardOutput: Data(streams[0].suffix(from: starts[0])),
      standardError: Data(streams[1].suffix(from: starts[1])))
  }

  static func runNativeChild() throws {
    let inherited = ProcessInfo.processInfo.environment
    guard let requested = inherited["SESSIONLOGBOOK_TEST_MCP_HOME"] else {
      throw LogbookError.invalid("Missing owned home for MCP wire child")
    }
    let home = URL(fileURLWithPath: NSHomeDirectory())
    let identity = try sampledHomeIdentity(at: home, environment: inherited, prefix: "SESSIONLOGBOOK_TEST_MCP_")
    guard identity.canonical == requested, String(identity.device) == inherited["SESSIONLOGBOOK_TEST_MCP_DEVICE"],
      String(identity.inode) == inherited["SESSIONLOGBOOK_TEST_MCP_INODE"],
      String(identity.uid) == inherited["SESSIONLOGBOOK_TEST_MCP_UID"], identity.uid == getuid()
    else { throw LogbookError.invalid("MCP wire child home does not match its owned native creation") }
    if inherited["SESSIONLOGBOOK_TEST_MCP_COMPARISON_CONTROL"] == "1" {
      print("NATIVE_HOME_COMPARISON_ACCEPTED")
      return
    }
    print("MCP_WIRE_INPUT_READ_STARTED")
    let invocation = try JSONDecoder().decode(Invocation.self, from: Data(contentsOf: home.appendingPathComponent("invocation.json")))
    var environment = inherited
    for key in [
      "CODEX_THREAD_ID", "CLAUDE_SESSION_ID", "CURSOR_SESSION_ID", "OPENCODE_SESSION_ID", "GROK_SESSION_ID", "SESSIONLOGBOOK_HARNESS",
      "GROK_HOME",
    ] { environment.removeValue(forKey: key) }
    environment.merge(invocation.environment) { _, new in new }
    environment["SESSIONLOGBOOK_DATABASE_PATH"] = invocation.databasePath
    environment["CFFIXED_USER_HOME"] = home.path
    let executable = Bundle(for: MCPServerTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("session-logbook-mcp")
    let options = DescriptorProcessOptions()
    var argumentVector = try DescriptorProcess.allocate(
      [executable.path] + invocation.arguments, options: options, operation: "Prepare owned MCP exec arguments")
    defer { for pointer in argumentVector.compactMap({ $0 }) { options.releaseString(pointer) } }
    var environmentVector = try DescriptorProcess.allocate(
      environment.map { "\($0.key)=\($0.value)" }, options: options, operation: "Prepare owned MCP exec environment")
    defer { for pointer in environmentVector.compactMap({ $0 }) { options.releaseString(pointer) } }
    // Flush XCTest's buffered preamble before the boundary; only subsequent bytes belong to MCP.
    fflush(nil)
    let boundary = executionBoundary(identity.canonical)
    try Data().write(to: home.appendingPathComponent("exec-ready"))
    try FileHandle.standardOutput.write(contentsOf: boundary)
    try FileHandle.standardError.write(contentsOf: boundary)
    let result = argumentVector.withUnsafeMutableBufferPointer { arguments in
      environmentVector.withUnsafeMutableBufferPointer { variables in
        execve(executable.path, arguments.baseAddress!, variables.baseAddress!)
      }
    }
    let errorNumber = errno
    throw contextualError(
      NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Replace native XCTest with MCP (\(result))")
  }

  private static func executionBoundary(_ path: String) -> Data { Data("\nMCP_WIRE_EXECUTING \(path)\n".utf8) }

  // These fields are synthetic comparison controls; the underlying directory is always sampled natively first.
  static func sampledHomeIdentity(at home: URL, environment: [String: String], prefix: String) throws -> NativeDirectoryCreationIdentity {
    let native = try NativeDirectoryCreationIdentity(at: home)
    let field = environment[prefix + "SAMPLED_FIELD"]
    return NativeDirectoryCreationIdentity(
      canonical: native.canonical + (field == "canonical" ? "/different" : ""), device: native.device &+ (field == "device" ? 1 : 0),
      inode: native.inode &+ (field == "inode" ? 1 : 0), uid: native.uid &+ (field == "uid" || field == "ownership" ? 1 : 0))
  }

  static func assertNativeChildRejectsWrongHome(configuration: Bool) throws {
    let inherited = ProcessInfo.processInfo.environment
    let outer = try NativeOwnershipFixture(prefix: "MCPWrongFoundationHome")
    defer { outer.clean() }
    let fixture = try NativeOwnershipFixture(prefix: "MCPRejectedHome")
    defer { fixture.clean() }
    let home = URL(fileURLWithPath: canonicalPath(fixture.directory))
    let identity = try NativeDirectoryCreationIdentity(at: home)
    let prefix = configuration ? "SESSIONLOGBOOK_TEST_CONFIG_" : "SESSIONLOGBOOK_TEST_MCP_"
    var environment = inherited
    environment["HOME"] = home.path
    environment["CFFIXED_USER_HOME"] = canonicalPath(outer.directory)
    environment[prefix + "HOME"] = home.path
    environment[prefix + "DEVICE"] = String(identity.device)
    environment[prefix + "INODE"] = String(identity.inode)
    environment[prefix + "UID"] = String(identity.uid)
    let child: MCPFixtureChild = configuration ? .configuration : .wire
    let output = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: child.arguments, timeout: 20, maximumOutputBytes: 256 * 1_024,
      environment: environment, afterLaunch: nil)
    let diagnostic = String(decoding: output.standardOutput + output.standardError, as: UTF8.self)
    let mismatch =
      configuration
      ? "Configuration child home does not match its owned native creation" : "MCP wire child home does not match its owned native creation"
    XCTAssertEqual(output.status, 1, diagnostic)
    XCTAssertTrue(diagnostic.contains(mismatch), "Native child must throw the exact owned-home mismatch before inspection: \(diagnostic)")
    XCTAssertFalse(
      diagnostic.contains(configuration ? "CONFIG_STORE_ENUMERATION_STARTED" : "MCP_WIRE_INPUT_READ_STARTED"),
      "Native child must reject its home before store enumeration or fixture input")
    XCTAssertFalse(diagnostic.contains("MCP_WIRE_JOINED"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("output.json").path))
  }
}
