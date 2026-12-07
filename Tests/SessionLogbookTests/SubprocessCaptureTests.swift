import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativeOwnershipFixture: Sendable {
  let directory: URL
  let owned: OwnedDirectory
  private let identity: NativeDirectoryCreationIdentity

  init(
    prefix: String, openDirectory: (_ path: String) throws -> OwnedDirectory = { try OwnedDirectory.open(path: $0) },
    identityOperations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()
  ) throws {
    directory = try makeTemporaryDirectory(prefix: prefix)
    identity = try NativeDirectoryCreationIdentity(at: directory, operations: identityOperations)
    do {
      owned = try openDirectory(directory.path)
      try identity.verifyOpened(owned, at: directory, operations: identityOperations)
    } catch {
      do { try identity.remove(at: directory) } catch let cleanupError {
        let contextual = contextualError(
          error, operation: "Clean native fixture after constructor failure; cleanup refused: \(cleanupError)")
        var details = contextual.userInfo
        details["NativeFixtureCleanupError"] = cleanupError as NSError
        throw NSError(domain: contextual.domain, code: contextual.code, userInfo: details)
      }
      throw error
    }
  }

  func clean(operations: NativeFixtureRemovalOperations = NativeFixtureRemovalOperations()) {
    // Native creation proof does not depend on the current Swift task's cancellation state.
    XCTAssertNoThrow(try identity.remove(at: directory, operations: operations))
  }
}

// The lock protects the completion count shared by reader callbacks and assertions.
private final class ReaderExitProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var completed = 0

  func record() {
    Thread.sleep(forTimeInterval: 0.2)
    lock.withLock { completed += 1 }
  }

  var completionCount: Int { lock.withLock { completed } }
}

// NSLock protects descriptor, failure and PID observations across the readers, reaper and test.
final class FatalPipeFailureProbe: @unchecked Sendable {
  private let lock = NSLock()
  private let stream: String
  private let operation: String
  private var targetDescriptor: Int32?
  private var storedPID: pid_t?
  private var failures = 0
  private var nativePolls: Set<Int32> = []
  private var nativeReads: Set<Int32> = []
  private let unaffectedRead = DispatchSemaphore(value: 0)

  init(stream: String, operation: String) {
    self.stream = stream
    self.operation = operation
  }

  func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
    lock.withLock { storedPID = pid }
    return DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
  }

  func poll(_ descriptor: UnsafeMutablePointer<pollfd>, _ count: nfds_t, _ timeout: Int32) -> Int32 {
    if operation == "Poll" && lock.withLock({ targetDescriptor == descriptor.pointee.fd }) { return fail() }
    let result = Darwin.poll(descriptor, count, timeout)
    lock.withLock { _ = nativePolls.insert(descriptor.pointee.fd) }
    return result
  }

  func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    let result = Darwin.read(descriptor, buffer, count)
    guard result > 0, let buffer else { return result }
    let bytes = Data(bytes: buffer, count: result)
    if bytes == Data(stream.utf8) {
      lock.withLock { targetDescriptor = descriptor }
      if operation == "Read" { return Int(fail()) }
    } else {
      XCTAssertEqual(bytes, Data((stream == "stdout" ? "stderr" : "stdout").utf8))
      lock.withLock { _ = nativeReads.insert(descriptor) }
      unaffectedRead.signal()
    }
    return result
  }

  private func fail() -> Int32 {
    XCTAssertEqual(unaffectedRead.wait(timeout: .now() + 3), .success, "The unaffected reader must perform its native read")
    lock.withLock { failures += 1 }
    errno = EIO
    return -1
  }

  var pid: pid_t? { lock.withLock { storedPID } }
  var failureCount: Int { lock.withLock { failures } }
  var unaffectedNativeOperations: Bool { lock.withLock { nativeReads.contains { $0 != targetDescriptor && nativePolls.contains($0) } } }
}

// The lock protects staging observations and the retained handle across capture callbacks and assertions.
private final class InputStagingProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var storedPath: String?
  private var storedDescriptor: Int32?
  private var retainedHandle: FileHandle?
  private var unlinkAttempts = 0
  private var successfulRewinds = 0
  private var launches = 0

  func create(_ template: UnsafeMutablePointer<CChar>) -> Int32 {
    let descriptor = Darwin.mkstemp(template)
    if descriptor >= 0 {
      lock.withLock {
        storedPath = String(cString: template)
        storedDescriptor = descriptor
      }
    }
    return descriptor
  }

  func unlink(_ path: UnsafePointer<CChar>, failFirst: Bool) -> Int32 {
    let shouldFail = lock.withLock { () -> Bool in
      unlinkAttempts += 1
      return failFirst && unlinkAttempts == 1
    }
    if shouldFail {
      errno = EACCES
      return -1
    }
    return Darwin.unlink(path)
  }

  var path: String? { lock.withLock { storedPath } }
  var descriptor: Int32? { lock.withLock { storedDescriptor } }

  func retain(_ handle: FileHandle) { lock.withLock { retainedHandle = handle } }

  func recordRewind() { lock.withLock { successfulRewinds += 1 } }
  func recordLaunch() { lock.withLock { launches += 1 } }
  var rewindCount: Int { lock.withLock { successfulRewinds } }
  var launchCount: Int { lock.withLock { launches } }

  func closeRetainedHandle() { try? lock.withLock { try retainedHandle?.close() } }
}

// The lock serializes allocation and release counts; the failure index is immutable.
private final class AllocationProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var attempts = 0
  private var releases = 0
  private var allocated: [UInt: UnsafeMutablePointer<CChar>] = [:]
  private var releaseCounts: [UInt: Int] = [:]
  let failingAttempt: Int

  init(failingAttempt: Int) { self.failingAttempt = failingAttempt }

  func duplicate(_ value: String) -> UnsafeMutablePointer<CChar>? {
    lock.withLock {
      attempts += 1
      guard attempts != failingAttempt, let pointer = strdup(value) else { return nil }
      allocated[UInt(bitPattern: pointer)] = pointer
      return pointer
    }
  }

  func release(_ pointer: UnsafeMutablePointer<CChar>) {
    let firstRelease = lock.withLock {
      releases += 1
      let address = UInt(bitPattern: pointer)
      releaseCounts[address, default: 0] += 1
      return releaseCounts[address] == 1
    }
    if firstRelease { free(pointer) }
  }

  var releasedCount: Int { lock.withLock { releases } }
  var allocationCount: Int { lock.withLock { allocated.count } }
  var attemptCount: Int { lock.withLock { attempts } }
  var everyPointerReleasedOnce: Bool { lock.withLock { allocated.keys.allSatisfy { releaseCounts[$0] == 1 } } }

  func cleanUnreleasedPointers() {
    lock.withLock {
      for (address, pointer) in allocated where releaseCounts[address] == nil {
        free(pointer)
        releaseCounts[address] = 1
      }
    }
  }
}

// The lock retains actual handles and their open descriptors across capture callbacks and assertions.
private final class ReadingPipeHandleProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var handles: [(stream: String, handle: FileHandle, descriptor: Int32)] = []

  func retain(standardOutput: FileHandle, standardError: FileHandle, outputWriter: FileHandle, errorWriter: FileHandle) {
    lock.withLock {
      handles = [
        ("stdout", standardOutput, standardOutput.fileDescriptor), ("stderr", standardError, standardError.fileDescriptor),
        ("stdout writer", outputWriter, outputWriter.fileDescriptor), ("stderr writer", errorWriter, errorWriter.fileDescriptor),
      ]
    }
  }

  func assertClosedBeforeCleanup() {
    lock.withLock {
      XCTAssertEqual(handles.count, 4)
      for entry in handles {
        XCTAssertEqual(fcntl(entry.descriptor, F_GETFD), -1, "Explicit reading close required for \(entry.stream)")
        XCTAssertEqual(errno, EBADF, "Explicit reading close required for \(entry.stream)")
      }
    }
  }

  func cleanRetainedHandles() { lock.withLock { for entry in handles { try? entry.handle.close() } } }
}

// The lock protects the persistent injected failure and emergency native-reap permission.
private final class PersistentWaitFailureProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var calls = 0
  private var childPID: pid_t?
  private var emergencyReap = false
  private var signals: [Int32] = []
  let entered = DispatchSemaphore(value: 0)

  func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
    let emergency = lock.withLock {
      calls += 1
      childPID = pid
      return emergencyReap
    }
    entered.signal()
    return emergency ? DescriptorProcessOptions.nativeWait(pid: pid, flags: flags) : .failed(EIO)
  }

  func signal(pid: pid_t, number: Int32) -> Int32 {
    lock.withLock { signals.append(number) }
    return Darwin.kill(pid, number) == 0 ? 0 : errno
  }

  func permitEmergencyReap() { lock.withLock { emergencyReap = true } }
  func joinNativeOwnershipAfterProcessStopped() {
    lock.withLock {
      guard let childPID else { return XCTFail("Emergency cleanup needs the actual direct-child PID") }
      switch DescriptorProcessOptions.nativeWait(pid: childPID, flags: WNOHANG) {
      case .failed(let code): XCTAssertEqual(code, ECHILD)
      case .exited: break
      case .running:
        XCTAssertEqual(Darwin.kill(childPID, SIGKILL), 0, "Native ownership must be stopped independently of process completion")
        var result = DescriptorProcessOptions.nativeWait(pid: childPID, flags: 0)
        while case .interrupted = result { result = DescriptorProcessOptions.nativeWait(pid: childPID, flags: 0) }
        guard case .exited = result else { return XCTFail("Emergency native reap failed: \(result)") }
      case .interrupted: XCTFail("Emergency ownership check was interrupted")
      }
    }
  }
  var callCount: Int { lock.withLock { calls } }
  var pid: pid_t? { lock.withLock { childPID } }
  var sentSignals: [Int32] { lock.withLock { signals } }
}

// The lock serializes native signal/reap and records native PID/ECHILD completion independently of process state.
private final class ChildWaitProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var waitCount = 0
  private var signaled: [Int32] = []
  private var childPID: pid_t?
  private var nativeCompleted = false
  private var recovering = false
  let firstWait = DispatchSemaphore(value: 0)

  private let sendNativeSignal: @Sendable (_ pid: pid_t, _ number: Int32) -> Int32

  init(sendNativeSignal: @escaping @Sendable (_ pid: pid_t, _ number: Int32) -> Int32 = { Darwin.kill($0, $1) == 0 ? 0 : errno }) {
    self.sendNativeSignal = sendNativeSignal
  }

  func wait(pid: pid_t, flags: Int32, firstResult: ChildWaitResult) -> ChildWaitResult {
    let first = lock.withLock { () -> Bool in
      childPID = pid
      waitCount += 1
      return waitCount == 1
    }
    if first {
      firstWait.signal()
      return firstResult
    }
    return lock.withLock {
      let result = DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
      if case .exited = result { nativeCompleted = true }
      if case .failed(ECHILD) = result { nativeCompleted = true }
      return result
    }
  }

  func signal(pid: pid_t, number: Int32) -> Int32 {
    lock.withLock {
      guard !nativeCompleted else { return ESRCH }
      signaled.append(number)
      return sendNativeSignal(pid, number)
    }
  }

  func signal(pid: pid_t, number: Int32, reportedError: Int32) -> Int32 {
    guard lock.withLock({ recovering }) else { return reportedError }
    return signal(pid: pid, number: number)
  }

  var signals: [Int32] { lock.withLock { signaled } }
  var pid: pid_t? { lock.withLock { childPID } }

  func cleanNativeChild(after process: DescriptorProcess) {
    lock.withLock { recovering = true }
    process.kill()
    guard process.wait(timeout: .now() + 3) == .success, let pid else {
      return XCTFail("Native child cleanup requires the reaper to stop and an independently observed PID")
    }
    var status: Int32 = 0
    let (first, firstError) = lock.withLock {
      let result = Darwin.waitpid(pid, &status, WNOHANG)
      let errorNumber = errno
      if result == pid || (result == -1 && errorNumber == ECHILD) { nativeCompleted = true }
      return (result, errorNumber)
    }
    if first == -1, firstError == ECHILD {
      print("NATIVE_CHILD fixture-cleanup joined pid=\(pid)")
      return
    }
    if first == pid {
      print("NATIVE_CHILD fixture-cleanup joined pid=\(pid)")
      return
    }
    guard first == 0 else { return XCTFail("Independent native child wait failed: \(firstError)") }
    // The stopped reaper cannot release this still-unreaped native child while the fixture signals it.
    let signalError = signal(pid: pid, number: SIGKILL)
    XCTAssertEqual(signalError, 0, "Fixture-owned native kill failed: \(signalError)")
    let deadline = ContinuousClock().now.advanced(by: .seconds(3))
    while ContinuousClock().now < deadline {
      let (result, errorNumber) = lock.withLock {
        let result = Darwin.waitpid(pid, &status, WNOHANG)
        let errorNumber = errno
        if result == pid || (result == -1 && errorNumber == ECHILD) { nativeCompleted = true }
        return (result, errorNumber)
      }
      if result == pid || (result == -1 && errorNumber == ECHILD) {
        print("NATIVE_CHILD fixture-cleanup joined pid=\(pid)")
        return
      }
      guard result == 0 || (result == -1 && errorNumber == EINTR) else { return XCTFail("Native cleanup wait failed: \(errorNumber)") }
      Thread.sleep(forTimeInterval: 0.01)
    }
    XCTFail("Fixture-owned native child failed to join within its cleanup deadline")
  }
}

// The lock owns the native PID from spawn until native waitpid, independently of capture's mutable process state.
private final class NativeInheritedPipeWriter: @unchecked Sendable {
  private let lock = NSLock()
  private var pid: pid_t?
  private var launchError: Error?
  private var joining = false

  func start(output: FileHandle, error: FileHandle) {
    lock.withLock {
      guard pid == nil, !joining else {
        XCTFail("Inherited writer already has a native owner")
        return
      }
      do {
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        sigaddset(&mask, SIGTERM)
        try check(posix_spawnattr_setsigdefault(&attributes, &mask))
        try check(posix_spawn_file_actions_adddup2(&actions, output.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, error.fileDescriptor, STDERR_FILENO))
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        var arguments = ["/bin/sh", "-c", "while :; do :; done"].map { (argument: String) in strdup(argument) }
        defer { for pointer in arguments.compactMap({ $0 }) { free(pointer) } }
        guard arguments.allSatisfy({ $0 != nil }) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM)) }
        arguments.append(nil)
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var launched: pid_t = 0
        let result = arguments.withUnsafeMutableBufferPointer { arguments in
          environment.withUnsafeMutableBufferPointer { environment in
            posix_spawn(&launched, "/bin/sh", &actions, &attributes, arguments.baseAddress!, environment.baseAddress!)
          }
        }
        try check(result)
        pid = launched
        print("NATIVE_CHILD inherited-writer created pid=\(launched)")
      } catch { launchError = error }
    }
  }

  var ownedPID: pid_t? { lock.withLock { pid } }

  func join(beforeWait: (() -> Void)? = nil) throws {
    let pid = try lock.withLock {
      if let launchError { throw launchError }
      guard !joining else { throw LogbookError.invalid("Inherited writer join is already owned") }
      guard let pid = self.pid else { throw LogbookError.invalid("Inherited writer was not created") }
      joining = true
      return pid
    }
    defer { lock.withLock { joining = false } }
    // No other reaper owns this PID; native completion releases it before any later signal.
    try lock.withLock { try check(Darwin.kill(pid, SIGTERM) == 0 ? 0 : errno) }
    beforeWait?()
    let deadline = ContinuousClock().now.advanced(by: .seconds(3))
    while ContinuousClock().now < deadline {
      var status: Int32 = 0
      let (result, errorNumber) = lock.withLock {
        let result = Darwin.waitpid(pid, &status, WNOHANG)
        let errorNumber = errno
        if result == pid || (result == -1 && errorNumber == ECHILD) { self.pid = nil }
        return (result, errorNumber)
      }
      if result == pid {
        XCTAssertEqual(status & 0x7f, SIGTERM)
        XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
        print("NATIVE_CHILD inherited-writer joined pid=\(pid)")
        return
      }
      guard result == 0 || (result == -1 && errorNumber == EINTR) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)) }
      Thread.sleep(forTimeInterval: 0.01)
    }
    try lock.withLock { try check(Darwin.kill(pid, SIGKILL) == 0 ? 0 : errno) }
    let killDeadline = ContinuousClock().now.advanced(by: .seconds(3))
    while ContinuousClock().now < killDeadline {
      var status: Int32 = 0
      let (result, errorNumber) = lock.withLock {
        let result = Darwin.waitpid(pid, &status, WNOHANG)
        let errorNumber = errno
        if result == pid || (result == -1 && errorNumber == ECHILD) { self.pid = nil }
        return (result, errorNumber)
      }
      if result == pid {
        print("NATIVE_CHILD inherited-writer emergency-joined pid=\(pid)")
        throw LogbookError.invalid("Inherited writer needed emergency cleanup after its termination deadline")
      }
      guard result == 0 || (result == -1 && errorNumber == EINTR) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)) }
      Thread.sleep(forTimeInterval: 0.01)
    }
    throw LogbookError.invalid("Inherited writer remained natively owned after its kill deadline")
  }

  private func check(_ result: Int32) throws { guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(result)) } }
}

// The lock protects failures recorded by process callbacks while the test reads snapshots.
private final class ProcessFailureProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var failures: [NSError] = []
  func record(_ error: NSError) { lock.withLock { failures.append(error) } }
  var errors: [NSError] { lock.withLock { failures } }
}

// The process state serializes the two test threads; the wrapper only transfers its immutable reference.
private final class ConcurrentProcessReference: @unchecked Sendable {
  let process: DescriptorProcess

  init(_ process: DescriptorProcess) { self.process = process }
}

// The lock protects the reap permission and PID; native waitpid remains the only completion source.
private final class HeldNativeReapProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var permitted = false
  private var childPID: pid_t?
  let entered = DispatchSemaphore(value: 0)
  let reaped = DispatchSemaphore(value: 0)

  func permit() { lock.withLock { permitted = true } }
  var pid: pid_t? { lock.withLock { childPID } }

  func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
    let allowed = lock.withLock {
      childPID = pid
      return permitted
    }
    entered.signal()
    guard allowed else { return .running }
    let result = DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
    if case .exited = result { reaped.signal() }
    return result
  }
}

// The lock serializes native reap and emergency signals, so cleanup cannot signal a released PID.
private final class CancellationCheckpointChildProbe: @unchecked Sendable {
  private let probeNativeLock = NSLock()
  private var childPID: pid_t?
  private var ownershipEnded = false
  private let sendEmergencySignal: @Sendable (_ pid: pid_t, _ signal: Int32) -> Int32
  let waitCallbacks = DispatchGroup()
  let holdCompletion: Bool
  let nativeWaitEntered = DispatchSemaphore(value: 0)
  let nativeCompletion = DispatchSemaphore(value: 0)
  let releaseCompletion = DispatchSemaphore(value: 0)

  init(
    holdCompletion: Bool = false,
    sendEmergencySignal: @escaping @Sendable (_ pid: pid_t, _ signal: Int32) -> Int32 = { Darwin.kill($0, $1) == 0 ? 0 : errno }
  ) {
    self.holdCompletion = holdCompletion
    self.sendEmergencySignal = sendEmergencySignal
  }
  var pid: pid_t? { probeNativeLock.withLock { childPID } }
  var ownershipHasEnded: Bool { probeNativeLock.withLock { ownershipEnded } }

  func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
    waitCallbacks.enter()
    defer { waitCallbacks.leave() }
    let result = probeNativeLock.withLock {
      childPID = pid
      let result = DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
      if case .exited = result { ownershipEnded = true }
      if case .failed(ECHILD) = result { ownershipEnded = true }
      return result
    }
    nativeWaitEntered.signal()
    let completed: Bool
    switch result {
    case .exited, .failed(ECHILD): completed = true
    default: completed = false
    }
    if completed {
      nativeCompletion.signal()
      if holdCompletion { XCTAssertEqual(releaseCompletion.wait(timeout: .now() + 5), .success) }
    }
    return result
  }

  func assertionWait(flags: Int32 = WNOHANG) -> ChildWaitResult? {
    probeNativeLock.withLock {
      guard let childPID else { return nil }
      let result = DescriptorProcessOptions.nativeWait(pid: childPID, flags: flags)
      if case .exited = result { ownershipEnded = true }
      if case .failed(ECHILD) = result { ownershipEnded = true }
      return result
    }
  }

  func assertLiveOwnedChild() {
    guard case .running? = assertionWait() else { return XCTFail("Live child must remain natively owned") }
    XCTAssertFalse(ownershipHasEnded)
  }

  func emergencyKillIfOwned() {
    probeNativeLock.withLock { if !ownershipEnded, let childPID { XCTAssertEqual(sendEmergencySignal(childPID, SIGKILL), 0) } }
    releaseCompletion.signal()
  }
}

final class SubprocessCaptureTests: XCTestCase {
  func testCancellationProbeAssertionPIDEndsOwnershipBeforeEmergencySignal() throws {
    try assertCancellationProbeCompletion(assertionWait: true, alreadyJoined: false)
  }

  func testCancellationProbeAssertionECHILDEndsOwnershipBeforeEmergencySignal() throws {
    try assertCancellationProbeCompletion(assertionWait: true, alreadyJoined: true)
  }

  func testCancellationProbeReaperPIDEndsOwnershipBeforeEmergencySignal() throws {
    try assertCancellationProbeCompletion(assertionWait: false, alreadyJoined: false)
  }

  func testCancellationProbeReaperECHILDEndsOwnershipBeforeEmergencySignal() throws {
    try assertCancellationProbeCompletion(assertionWait: false, alreadyJoined: true)
  }

  private func assertCancellationProbeCompletion(assertionWait: Bool, alreadyJoined: Bool) throws {
    let heldReap = HeldNativeReapProbe()
    let signals = ReaderExitProbe()
    let probe = CancellationCheckpointChildProbe(sendEmergencySignal: { _, _ in
      signals.record()
      return 0
    })
    var options = DescriptorProcessOptions()
    options.waitForChild = heldReap.wait
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], output: Pipe(), error: Pipe(),
      environment: [:], options: options)
    var nativeOwnershipEnded = false
    defer {
      if !nativeOwnershipEnded { process.kill() }
      heldReap.permit()
      process.waitUntilExit()
      probe.waitCallbacks.wait()
    }
    XCTAssertEqual(heldReap.entered.wait(timeout: .now() + 3), .success)
    let pid = try XCTUnwrap(heldReap.pid)
    print("NATIVE_CHILD cancellation-probe created pid=\(pid)")
    let initial = probe.wait(pid: pid, flags: WNOHANG)
    if case .exited = initial { nativeOwnershipEnded = true }
    if case .failed(ECHILD) = initial { nativeOwnershipEnded = true }
    guard case .running = initial else { return XCTFail("Probe control must begin with a live native child") }
    XCTAssertFalse(probe.ownershipHasEnded, "Running result must retain probe ownership")
    process.kill()
    if alreadyJoined {
      var result = DescriptorProcessOptions.nativeWait(pid: pid, flags: 0)
      while case .interrupted = result { result = DescriptorProcessOptions.nativeWait(pid: pid, flags: 0) }
      if case .exited = result { nativeOwnershipEnded = true }
      if case .failed(ECHILD) = result { nativeOwnershipEnded = true }
      guard case .exited(SIGKILL) = result else { return XCTFail("Independent native PID reap required, got \(result)") }
    }
    var result = assertionWait ? probe.assertionWait(flags: 0) : probe.wait(pid: pid, flags: 0)
    while case .interrupted? = result { result = assertionWait ? probe.assertionWait(flags: 0) : probe.wait(pid: pid, flags: 0) }
    if case .exited? = result { nativeOwnershipEnded = true }
    if case .failed(ECHILD)? = result { nativeOwnershipEnded = true }
    if alreadyJoined {
      guard case .failed(ECHILD)? = result else {
        return XCTFail("Probe must observe actual native ECHILD, got \(String(describing: result))")
      }
    } else {
      guard case .exited(SIGKILL)? = result else {
        return XCTFail("Probe must observe actual native PID reap, got \(String(describing: result))")
      }
    }
    XCTAssertTrue(probe.ownershipHasEnded, "Native completion must end probe ownership before any emergency signal")
    probe.emergencyKillIfOwned()
    XCTAssertEqual(signals.completionCount, 0, "Native completion must prohibit every later emergency signal")
    heldReap.permit()
    process.waitUntilExit()
    assertNativeChildJoined(pid)
    print("NATIVE_CHILD cancellation-probe joined pid=\(pid)")
  }

  func testLiveChildCancellationEntersOwnedCleanupBeforeDeadlineOnBothRoutes() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiveChildCancellationCheckpoint")
    let directory = fixture.directory
    let owned = fixture.owned
    defer { fixture.clean() }
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let ready = directory.appendingPathComponent("ready-\(descriptor == nil ? "inherited" : "descriptor")")
      let probe = CancellationCheckpointChildProbe()
      let pipes = ReadingPipeHandleProbe()
      defer { pipes.cleanRetainedHandles() }
      let readerExits = ReaderExitProbe()
      let cleanupEntered = DispatchSemaphore(value: 0)
      let launchReady = DispatchSemaphore(value: 0)
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.waitForChild = probe.wait
      capture.pipeHandlesCreated = pipes.retain
      capture.shutdownWait = { seconds in
        XCTAssertEqual(seconds, 1, "Cancellation cleanup must start with deadline remaining")
        probe.assertLiveOwnedChild()
        cleanupEntered.signal()
      }
      let task = Task.detached {
        Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; printf ready > \"$1\"; while :; do :; done", "fixture", ready.path], timeout: 10,
            workingDirectoryDescriptor: descriptor, environment: [:], afterLaunch: { launchReady.signal() },
            onReaderExit: readerExits.record)
        }
      }
      XCTAssertEqual(launchReady.wait(timeout: .now() + 3), .success)
      XCTAssertNoThrow(try waitForReadyFile(at: ready))
      XCTAssertEqual(probe.nativeWaitEntered.wait(timeout: .now() + 3), .success)
      probe.assertLiveOwnedChild()
      task.cancel()
      let cleanup = { cleanupEntered.wait(timeout: .now() + 1) }()
      XCTAssertEqual(cleanup, .success, "Live-child cancellation must enter owned cleanup before the ten-second deadline")
      if cleanup != .success { probe.emergencyKillIfOwned() }
      let completion = { probe.nativeCompletion.wait(timeout: .now() + 3) }()
      XCTAssertEqual(completion, .success, "Live-child cancellation must natively complete before fixture recovery")
      // Preserve production's completion failure before independently recovering the still-owned child.
      probe.emergencyKillIfOwned()
      if completion != .success { XCTAssertEqual(probe.nativeCompletion.wait(timeout: .now() + 3), .success) }
      let result = await task.value
      switch result {
      case .success: XCTFail("Live-child cancellation returned output")
      case .failure(let error): XCTAssertTrue(error is CancellationError, "Expected live-child CancellationError, got \(error)")
      }
      { probe.waitCallbacks.wait() }()
      let pid = try XCTUnwrap(probe.pid)
      assertNativeChildJoined(pid)
      print("NATIVE_CHILD cancellation-checkpoint joined pid=\(pid) recovery=\(completion != .success)")
      XCTAssertEqual(readerExits.completionCount, 2)
      pipes.assertClosedBeforeCleanup()
    }
  }

  func testPostChildCancellationEntersOwnedCleanupBeforeReaderGraceOnBothRoutes() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "PostChildCancellationCheckpoint")
    let owned = fixture.owned
    defer { fixture.clean() }
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let probe = CancellationCheckpointChildProbe()
      let pipes = ReadingPipeHandleProbe()
      defer { pipes.cleanRetainedHandles() }
      let readersEntered = DispatchSemaphore(value: 0)
      let releaseReaders = DispatchSemaphore(value: 0)
      let cleanupEntered = DispatchSemaphore(value: 0)
      let graceEntered = DispatchSemaphore(value: 0)
      let readerExits = ReaderExitProbe()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.waitForChild = probe.wait
      capture.pipeHandlesCreated = pipes.retain
      capture.afterChildJoin = {
        XCTAssertEqual(probe.nativeCompletion.wait(timeout: .now()), .success)
        XCTAssertEqual(readersEntered.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(readersEntered.wait(timeout: .now() + 3), .success)
        XCTAssertFalse(Task.isCancelled)
        withUnsafeCurrentTask { task in
          XCTAssertNotNil(task)
          task?.cancel()
        }
        XCTAssertTrue(Task.isCancelled)
      }
      capture.shutdownWait = { _ in
        XCTAssertEqual(graceEntered.wait(timeout: .now()), .timedOut, "Post-child cancellation cleanup must precede reader grace")
        XCTAssertEqual(readerExits.completionCount, 0)
        cleanupEntered.signal()
        releaseReaders.signal()
        releaseReaders.signal()
      }
      capture.readerWait = { _ in
        graceEntered.signal()
        XCTFail("Post-child cancellation must enter owned cleanup before reader grace")
        releaseReaders.signal()
        releaseReaders.signal()
      }
      let task = Task.detached {
        Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 29"], timeout: 10, workingDirectoryDescriptor: descriptor,
            environment: [:], afterLaunch: nil,
            onReaderExit: {
              readersEntered.signal()
              XCTAssertEqual(releaseReaders.wait(timeout: .now() + 5), .success)
              readerExits.record()
            })
        }
      }
      let result = await task.value
      switch result {
      case .success: XCTFail("Post-child cancellation returned output")
      case .failure(let error): XCTAssertTrue(error is CancellationError, "Expected post-child CancellationError, got \(error)")
      }
      XCTAssertEqual(cleanupEntered.wait(timeout: .now()), .success, "Post-child cancellation must use owned cleanup")
      XCTAssertEqual(graceEntered.wait(timeout: .now()), .timedOut, "Post-child cancellation must bypass reader grace")
      XCTAssertEqual(readerExits.completionCount, 2)
      assertNativeChildJoined(try XCTUnwrap(probe.pid))
      pipes.assertClosedBeforeCleanup()
    }
  }

  func testSuccessfulReaderJoinCancellationWinsOverRecordedPipeErrorOnBothRoutes() async throws {
    let directory = try makeTemporaryDirectory(prefix: "SuccessfulReaderJoinCancellationCheckpoint")
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(owned.matchesCurrentPath)
      if owned.matchesCurrentPath { XCTAssertNoThrow(try FileManager.default.removeItem(at: directory)) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      for cancelled in [false, true] {
        let probe = CancellationCheckpointChildProbe()
        let pipes = ReadingPipeHandleProbe()
        defer { pipes.cleanRetainedHandles() }
        let releaseFailure = DispatchSemaphore(value: 0)
        let readerFinished = DispatchSemaphore(value: 0)
        let joined = DispatchSemaphore(value: 0)
        let beforeReturn = DispatchSemaphore(value: 0)
        let readerExits = ReaderExitProbe()
        var capture = SubprocessCapture(runtime: fixtureRuntime)
        capture.processOptions.waitForChild = probe.wait
        capture.pipeHandlesCreated = pipes.retain
        capture.readPipe = { descriptor, pointer, count in
          let result = Darwin.read(descriptor, pointer, count)
          guard result > 0, let pointer else { return result }
          let bytes = Data(bytes: pointer, count: result)
          if bytes == Data("stdout".utf8) {
            XCTAssertEqual(releaseFailure.wait(timeout: .now() + 5), .success)
            errno = EIO
            return -1
          }
          XCTAssertEqual(bytes, Data("stderr".utf8))
          return result
        }
        capture.readerWait = { _ in
          XCTAssertEqual(probe.nativeCompletion.wait(timeout: .now()), .success)
          if let pid = probe.pid {
            var status: Int32 = 0
            XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
            XCTAssertEqual(errno, ECHILD)
            XCTAssertEqual(Darwin.kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
          } else {
            XCTFail("Native completion must retain the joined PID")
          }
          releaseFailure.signal()
          XCTAssertEqual(readerFinished.wait(timeout: .now() + 3), .success)
          XCTAssertEqual(readerFinished.wait(timeout: .now() + 3), .success)
        }
        capture.afterReadersJoin = {
          XCTAssertEqual(readerExits.completionCount, 2, "Cancellation must occur only after both actual readers joined")
          XCTAssertFalse(Task.isCancelled)
          joined.signal()
          if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        }
        capture.beforeReturn = { beforeReturn.signal() }
        let task = Task.detached {
          Result {
            try capture.run(
              executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2"], timeout: 10,
              workingDirectoryDescriptor: descriptor, environment: [:], afterLaunch: nil,
              onReaderExit: {
                readerExits.record()
                readerFinished.signal()
              })
          }
        }
        let result = await task.value
        switch result {
        case .success: XCTFail("Recorded pipe error returned output")
        case .failure(let error):
          if cancelled {
            XCTAssertTrue(error is CancellationError, "Successful-reader-join cancellation must win over recorded EIO, got \(error)")
          } else {
            assertNativePOSIXRefusal(error, code: EIO, operation: "Read stdout for sh")
          }
        }
        XCTAssertEqual(joined.wait(timeout: .now()), .success)
        XCTAssertEqual(beforeReturn.wait(timeout: .now()), .timedOut, "The recorded error must make beforeReturn unreachable")
        XCTAssertEqual(readerExits.completionCount, 2)
        assertNativeChildJoined(try XCTUnwrap(probe.pid))
        pipes.assertClosedBeforeCleanup()
      }
    }
  }

  func testPersistentInjectedWaitFailureUsesNativeFallbackAndJoinedPIDReportsECHILD() throws {
    let fixture = try NativeOwnershipFixture(prefix: "PersistentWaitFailure")
    defer { fixture.clean() }
    let probe = PersistentWaitFailureProbe()
    let failures = ProcessFailureProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { probe.wait(pid: $0, flags: $1) }
    options.sendSignal = { probe.signal(pid: $0, number: $1) }
    options.failureRecorded = failures.record
    let output = Pipe()
    let error = Pipe()
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], directoryDescriptor: fixture.owned.descriptor,
      output: output, error: error, environment: [:], options: options)
    defer {
      probe.permitEmergencyReap()
      process.kill()
      let stopped = process.wait(timeout: .now() + 3)
      XCTAssertEqual(stopped, .success, "Emergency cleanup must stop the process reaper before independent native cleanup")
      if stopped == .success { probe.joinNativeOwnershipAfterProcessStopped() }
      if let pid = probe.pid { assertNativeChildJoined(pid) }
      output.fileHandleForReading.closeFile()
      error.fileHandleForReading.closeFile()
    }
    XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
    let joined = process.wait(timeout: .now() + 3)
    XCTAssertEqual(joined, .success, "Persistent injected failure must switch to native reap")
    XCTAssertEqual(probe.callCount, 1, "Only the first wait may use the persistently failing injection")
    XCTAssertEqual(probe.sentSignals, [SIGKILL], "The owned child must receive the actual native kill")
    guard joined == .success else { return }
    XCTAssertEqual(failures.errors.count, 1)
    if let first = failures.errors.first { assertNativePOSIXRefusal(first, code: EIO, operation: "Reap child for sh") }
    XCTAssertThrowsError(try process.terminationStatus()) { error in
      assertNativePOSIXRefusal(error, code: EIO, operation: "Reap child for sh")
      XCTAssertTrue((error as NSError) === failures.errors.first, "Completion must preserve the original first cause")
    }
    let pid = try XCTUnwrap(probe.pid)
    assertNativeChildJoined(pid)
    switch DescriptorProcessOptions.nativeWait(pid: pid, flags: WNOHANG) {
    case .failed(let code): XCTAssertEqual(code, ECHILD, "Native negative wait must preserve ECHILD for the actually joined PID")
    default: XCTFail("Native negative wait must report failed ECHILD for the actually joined PID")
    }
  }

  func testSubprocessFailuresRetainsEqualCodeAndDescriptionWithDifferentDomains() throws {
    let first = NSError(domain: "FirstDomain", code: 17, userInfo: [NSLocalizedDescriptionKey: "same context"])
    let second = NSError(domain: "OtherDomain", code: 17, userInfo: [NSLocalizedDescriptionKey: "same context"])
    try assertActualCleanupCauses(recorded: [first, second], expected: [first, second], message: "Different domains must survive")
  }

  func testSubprocessFailuresRetainsEqualDomainAndDescriptionWithDifferentCodes() throws {
    let first = NSError(domain: "SameDomain", code: 17, userInfo: [NSLocalizedDescriptionKey: "same context"])
    let second = NSError(domain: "SameDomain", code: 18, userInfo: [NSLocalizedDescriptionKey: "same context"])
    try assertActualCleanupCauses(recorded: [first, second], expected: [first, second], message: "Different codes must survive")
  }

  func testSubprocessFailuresRetainsEqualDomainAndCodeWithDifferentContextDescriptions() throws {
    let native = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
    let first = contextualError(native, operation: "Read stdout for fixture")
    let second = contextualError(native, operation: "Read stderr for fixture")
    try assertActualCleanupCauses(recorded: [first, second], expected: [first, second], message: "Different contexts must survive")
  }

  func testSubprocessFailuresDeduplicatesExactDuplicateAndKeepsOriginalFirstCause() throws {
    let first = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), operation: "Read stdout for fixture")
    let duplicate = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), operation: "Read stdout for fixture")
    try assertActualCleanupCauses(
      recorded: [first, duplicate, first], expected: [first], message: "Exact duplicate multiplicity must be one")
  }

  private func assertActualCleanupCauses(recorded: [NSError], expected: [NSError], message: String) throws {
    let failures = SubprocessFailures()
    for error in recorded { failures.record(error) }
    let cleanup = failures.cleanupPending(command: "fixture")
    XCTAssertEqual(cleanup.domain, "SessionLogbook.SubprocessCleanup")
    XCTAssertEqual(cleanup.code, 1)
    XCTAssertEqual(cleanup.localizedDescription, "Cleanup of child for fixture is still pending; owned reaping continues")
    let first = try XCTUnwrap(expected.first)
    XCTAssertTrue((failures.first as NSError?) === first, "The accumulator must preserve its original first cause")
    XCTAssertTrue((cleanup.userInfo[NSUnderlyingErrorKey] as? NSError) === first, "Cleanup must preserve its original first cause")
    let causes = try XCTUnwrap(cleanup.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError])
    XCTAssertEqual(causes.count, expected.count, message)
    for (actual, wanted) in zip(causes, expected) {
      XCTAssertTrue(actual === wanted, message)
      XCTAssertEqual(actual.domain, wanted.domain, message)
      XCTAssertEqual(actual.code, wanted.code, message)
      XCTAssertEqual(actual.localizedDescription, wanted.localizedDescription, message)
      XCTAssertEqual(
        causes.filter { $0.domain == wanted.domain && $0.code == wanted.code && $0.localizedDescription == wanted.localizedDescription }
          .count, 1, message)
    }
  }

  func testActualPipeBuffersRetainBoundedBytesAcrossOverflowAndAfterFullWithIndependentStreams() throws {
    for chunks in [["abcdef"], ["ab", "cdef"], ["abcd", "ef", "gh"]] {
      let failures = SubprocessFailures()
      let output = PipeBuffer(maximumBytes: 4, failures: failures, command: "fixture")
      let error = PipeBuffer(maximumBytes: 4, failures: failures, command: "fixture")
      error.append(Data("ERR".utf8))
      for chunk in chunks { output.append(Data(chunk.utf8)) }
      XCTAssertEqual(output.result, Data("abcd".utf8), "Bounded retained stdout bytes must be the exact prefix for \(chunks)")
      XCTAssertEqual(error.result, Data("ERR".utf8), "Independent stderr must retain its in-limit bytes")
      guard case SubprocessError.outputLimit("fixture") = try XCTUnwrap(failures.first) else {
        return XCTFail("Expected fixture output limit")
      }
      error.append(Data("OR".utf8))
      error.append(Data("ignored".utf8))
      XCTAssertEqual(error.result, Data("ERRO".utf8), "Bounded retained stderr bytes must stay full after later append")
      XCTAssertEqual(output.result, Data("abcd".utf8), "Independent stdout must retain its bounded prefix")
    }
    let failures = SubprocessFailures()
    let output = PipeBuffer(maximumBytes: 4, failures: failures, command: "control")
    let error = PipeBuffer(maximumBytes: 4, failures: failures, command: "control")
    output.append(Data("ab".utf8))
    output.append(Data("cd".utf8))
    output.append(Data())
    error.append(Data("ok".utf8))
    XCTAssertEqual(output.result, Data("abcd".utf8))
    XCTAssertEqual(error.result, Data("ok".utf8))
    XCTAssertNil(failures.first, "In-limit controls must succeed without overflow")
    XCTAssertEqual(
      try XCTUnwrap(failures.cleanupPending(command: "control").userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError]).count, 0)
  }

  func testRetainedReadingPipesAreExplicitlyClosedOnSuccessAndFailureOnBothLaunchRoutes() throws {
    let directory = try makeTemporaryDirectory(prefix: "NativeReadingClosure")
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(owned.matchesCurrentPath)
      try? FileManager.default.removeItem(at: directory)
    }
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      for fails in [false, true] {
        let probe = ReadingPipeHandleProbe()
        defer { probe.cleanRetainedHandles() }
        var capture = SubprocessCapture(runtime: fixtureRuntime)
        capture.pipeHandlesCreated = { probe.retain(standardOutput: $0, standardError: $1, outputWriter: $2, errorWriter: $3) }
        if fails {
          XCTAssertThrowsError(
            try capture.run(
              executable: URL(fileURLWithPath: "/nonexistent/session-logbook-test"), arguments: [], timeout: 3,
              workingDirectoryDescriptor: descriptor, environment: [:], afterLaunch: nil)
          ) { error in assertNativePOSIXRefusal(error, code: ENOENT, operation: "Launch session-logbook-test") }
        } else {
          let output = try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2"], timeout: 3,
            workingDirectoryDescriptor: descriptor, environment: [:], afterLaunch: nil)
          XCTAssertEqual(output.status, 0)
          XCTAssertEqual(output.standardOutput, Data("stdout".utf8))
          XCTAssertEqual(output.standardError, Data("stderr".utf8))
        }
        probe.assertClosedBeforeCleanup()
      }
    }
  }

  func testCompletedEnvironmentVectorReleasesEachPointerOnceAfterNativeSuccessAndSpawnFailure() throws {
    for fails in [false, true] {
      let probe = AllocationProbe(failingAttempt: .max)
      defer { probe.cleanUnreleasedPointers() }
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.duplicateString = probe.duplicate
      capture.processOptions.releaseString = probe.release
      let executable = URL(fileURLWithPath: fails ? "/nonexistent/session-logbook-test" : "/bin/sh")
      let result = Result {
        try capture.run(
          executable: executable, arguments: ["-c", "printf '%s:%s' \"$A\" \"$B\""], timeout: 3,
          environment: ["A": "allocated", "B": "environment"], afterLaunch: nil)
      }
      if fails {
        switch result {
        case .success: XCTFail("Missing executable launched")
        case .failure(let error): assertNativePOSIXRefusal(error, code: ENOENT, operation: "Launch session-logbook-test")
        }
      } else {
        let output = try result.get()
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.standardOutput, Data("allocated:environment".utf8))
      }
      XCTAssertEqual(probe.allocationCount, 5)
      XCTAssertEqual(probe.releasedCount, 5, "Completed environment vector must release every allocation")
      XCTAssertTrue(probe.everyPointerReleasedOnce, "Each completed vector pointer must be released exactly once")
    }
  }

  func testAlreadyCancelledCaptureWithoutInputDoesNoPreparationLaunchOrReaderWork() async throws {
    for cancelled in [false, true] {
      let allocations = AllocationProbe(failingAttempt: .max)
      defer { allocations.cleanUnreleasedPointers() }
      let pipes = ReaderExitProbe()
      let staging = InputStagingProbe()
      let reads = ReaderExitProbe()
      let readerExits = ReaderExitProbe()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.pipeHandlesCreated = { _, _, _, _ in pipes.record() }
      capture.inputStaging.createFile = { staging.create($0) }
      capture.processOptions.duplicateString = allocations.duplicate
      capture.processOptions.releaseString = allocations.release
      capture.readPipe = { descriptor, buffer, count in
        reads.record()
        return Darwin.read(descriptor, buffer, count)
      }
      let task = Task.detached {
        if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        XCTAssertEqual(Task.isCancelled, cancelled)
        return Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf control"], timeout: 3, environment: [:],
            afterLaunch: { staging.recordLaunch() }, onReaderExit: readerExits.record)
        }
      }
      let result = await task.value
      XCTAssertNil(staging.descriptor)
      if cancelled {
        switch result {
        case .success: XCTFail("Initially cancelled capture returned output")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "Expected initial CancellationError, got \(error)")
        }
        XCTAssertEqual(pipes.completionCount, 0, "Initial cancellation must precede pipe creation")
        XCTAssertEqual(allocations.attemptCount, 0, "Initial cancellation must precede launch preparation")
        XCTAssertEqual(staging.launchCount, 0, "Initial cancellation must precede native launch")
        XCTAssertEqual(reads.completionCount, 0, "Initial cancellation must precede reader work")
        XCTAssertEqual(readerExits.completionCount, 0, "Initial cancellation must precede reader creation")
      } else {
        let output = try result.get()
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.standardOutput, Data("control".utf8))
        XCTAssertEqual(pipes.completionCount, 1)
        XCTAssertEqual(allocations.attemptCount, 3)
        XCTAssertEqual(staging.launchCount, 1)
        XCTAssertGreaterThan(reads.completionCount, 0)
        XCTAssertEqual(readerExits.completionCount, 2)
      }
    }
  }

  func testOwnedSignalESRCHIsBenignAndOtherSignalErrorsKeepExactPOSIXCause() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeSignalESRCH")
    let directory = fixture.directory
    defer { fixture.clean() }
    for code in [ESRCH, EACCES] {
      let ready = directory.appendingPathComponent("ready-\(code)")
      let finish = directory.appendingPathComponent("finish-\(code)")
      let probe = ChildWaitProbe()
      let failures = ProcessFailureProbe()
      var options = DescriptorProcessOptions()
      options.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .running) }
      options.sendSignal = { probe.signal(pid: $0, number: $1, reportedError: code) }
      options.failureRecorded = failures.record
      let output = Pipe()
      let error = Pipe()
      let process = try DescriptorProcess(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf '%s' $$ > \"$1\"; while [ ! -f \"$2\" ]; do :; done; exit 23", "fixture", ready.path, finish.path],
        output: output, error: error, environment: [:], options: options)
      defer {
        probe.cleanNativeChild(after: process)
        output.fileHandleForReading.closeFile()
        error.fileHandleForReading.closeFile()
      }
      XCTAssertEqual(probe.firstWait.wait(timeout: .now() + 3), .success)
      try waitForReadyFile(at: ready)
      XCTAssertTrue(process.isRunning)
      process.terminate()
      if code == ESRCH {
        XCTAssertTrue(failures.errors.isEmpty, "ESRCH must not record a signal failure while ownership is held")
      } else {
        XCTAssertEqual(failures.errors.count, 1)
        if let failure = failures.errors.first { assertNativePOSIXRefusal(failure, code: EACCES, operation: "Signal child for sh") }
      }
      try Data().write(to: finish)
      XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
      if code == ESRCH {
        let result = Result { try process.terminationStatus() }
        XCTAssertEqual(try? result.get(), 23, "Benign ESRCH must preserve the actual native exit status")
      } else {
        XCTAssertThrowsError(try process.terminationStatus()) { error in
          assertNativePOSIXRefusal(error, code: EACCES, operation: "Signal child for sh")
        }
      }
      try assertNativeChildJoined(XCTUnwrap(probe.pid))
    }
  }

  func testNativeSignaledExitReturnsSignalNumberAndNormalExitReturnsExitCode() throws {
    let directory = try makeTemporaryDirectory(prefix: "NativeSignalStatus")
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      XCTAssertTrue(owned.matchesCurrentPath)
      try? FileManager.default.removeItem(at: directory)
    }
    for signaled in [false, true] {
      let ready = directory.appendingPathComponent("ready-\(signaled)")
      let probe = HeldNativeReapProbe()
      var options = DescriptorProcessOptions()
      options.waitForChild = { probe.wait(pid: $0, flags: $1) }
      let output = Pipe()
      let error = Pipe()
      let process = try DescriptorProcess(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", signaled ? "trap - TERM; printf ready > \"$1\"; while :; do :; done" : "exit 37", "fixture", ready.path],
        output: output, error: error, environment: [:], options: options)
      defer {
        probe.permit()
        process.kill()
        process.waitUntilExit()
        output.fileHandleForReading.closeFile()
        error.fileHandleForReading.closeFile()
      }
      XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
      if signaled {
        try waitForReadyFile(at: ready)
        XCTAssertTrue(process.isRunning)
        process.terminate()
      }
      probe.permit()
      XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(try process.terminationStatus(), signaled ? SIGTERM : 37, "Native signaled status must retain the signal number")
      try assertNativeChildJoined(XCTUnwrap(probe.pid))
    }
  }

  func testTerminationStatusIsUnavailableWhileNativeChildIsOwnedThenReturnsActualStatus() throws {
    let probe = HeldNativeReapProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { probe.wait(pid: $0, flags: $1) }
    let output = Pipe()
    let error = Pipe()
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 41"], output: output, error: error, environment: [:],
      options: options)
    defer {
      probe.permit()
      process.kill()
      process.waitUntilExit()
      output.fileHandleForReading.closeFile()
      error.fileHandleForReading.closeFile()
    }
    XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
    XCTAssertTrue(process.isRunning)
    XCTAssertThrowsError(try process.terminationStatus(), "Owned status must remain unavailable before native reap") { error in
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected invalid unavailable status, got \(error)") }
      XCTAssertEqual(message, "Child termination status is unavailable for sh")
    }
    probe.permit()
    XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(try process.terminationStatus(), 41)
    try assertNativeChildJoined(XCTUnwrap(probe.pid))
  }

  private func assertNativeChildJoined(_ pid: pid_t) {
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD, "Native child must be joined")
    XCTAssertEqual(Darwin.kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testNativeReapDuringHeldReaderJoinPreservesFirstErrorOnBothLaunchRoutes() async throws {
    try await proveFinalCleanupAssessment(reapDuringReaderJoin: true)
  }

  func testNativeReapStillPendingAtFinalAssessmentReportsOwnedCleanupOnBothLaunchRoutes() async throws {
    try await proveFinalCleanupAssessment(reapDuringReaderJoin: false)
  }

  private func proveFinalCleanupAssessment(reapDuringReaderJoin: Bool) async throws {
    let directory = try makeTemporaryDirectory(prefix: "FinalCleanupAssessment")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owned = try OwnedDirectory.open(path: directory.path)
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let before = openDescriptors()
      let probe = HeldNativeReapProbe()
      let readerEntered = DispatchSemaphore(value: 0)
      let releaseReaders = DispatchSemaphore(value: 0)
      let shutdownEntered = DispatchSemaphore(value: 0)
      let captureReturned = DispatchSemaphore(value: 0)
      let readerExits = ReaderExitProbe()
      let expected = NSError(domain: "FirstOperationalFailure", code: 73)
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
      capture.shutdownWait = { seconds in
        XCTAssertEqual(seconds, 0)
        shutdownEntered.signal()
      }
      let task = Task.detached {
        defer { captureReturned.signal() }
        return Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 0"], timeout: 0, workingDirectoryDescriptor: descriptor,
            afterLaunch: {
              XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
              throw expected
            },
            onReaderExit: {
              readerEntered.signal()
              XCTAssertEqual(releaseReaders.wait(timeout: .now() + 5), .success)
              readerExits.record()
            })
        }
      }
      XCTAssertEqual(shutdownEntered.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
      // Native child waits use DispatchTime; keep reaping withheld beyond their bounded reserve while readers stay held.
      XCTAssertEqual(captureReturned.wait(timeout: .now() + SubprocessCapture.readerCleanupReserve * 3), .timedOut)
      if reapDuringReaderJoin {
        probe.permit()
        XCTAssertEqual(probe.reaped.wait(timeout: .now() + 3), .success)
        if let pid = probe.pid {
          XCTAssertEqual(Darwin.kill(pid, 0), -1, "Native reaping must finish while readers are still held")
          XCTAssertEqual(errno, ESRCH)
        } else {
          XCTFail("Native reaping did not record its owned PID")
        }
        XCTAssertEqual(captureReturned.wait(timeout: .now()), .timedOut)
      } else {
        XCTAssertEqual(probe.reaped.wait(timeout: .now()), .timedOut)
      }
      releaseReaders.signal()
      releaseReaders.signal()
      let result = await task.value
      switch result {
      case .success: XCTFail("Operational failure returned output")
      case .failure(let error):
        let wrapped = error as NSError
        if reapDuringReaderJoin {
          XCTAssertEqual(wrapped.domain, expected.domain, "Completed ownership must not report cleanup-pending")
          XCTAssertEqual(wrapped.code, expected.code)
        } else {
          XCTAssertEqual(wrapped.domain, "SessionLogbook.SubprocessCleanup")
          XCTAssertEqual(wrapped.code, 1)
          XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain, expected.domain)
          XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, expected.code)
          XCTAssertEqual(probe.reaped.wait(timeout: .now()), .timedOut, "Ownership must still be pending at the final check")
        }
      }
      XCTAssertEqual(readerExits.completionCount, 2)
      if !reapDuringReaderJoin {
        probe.permit()
        XCTAssertEqual(probe.reaped.wait(timeout: .now() + 3), .success)
      }
      let pid = try XCTUnwrap(probe.pid)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD, "The native child must have been joined")
      XCTAssertEqual(Darwin.kill(pid, 0), -1)
      XCTAssertEqual(errno, ESRCH)
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty, "Capture must close every owned pipe after reader joining")
    }
  }

  func testNativeReapCompletesBeforeEnteredCompetingSignalCanReachNativeSignal() throws {
    let reapEntered = DispatchSemaphore(value: 0)
    let releaseReap = DispatchSemaphore(value: 0)
    let signalEntered = DispatchSemaphore(value: 0)
    let signalFinished = DispatchSemaphore(value: 0)
    let nativeSignalEntered = DispatchSemaphore(value: 0)
    let workers = DispatchGroup()
    let nativeSignalCalls = ReaderExitProbe()
    let child = CancellationCheckpointChildProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { pid, _ in
      reapEntered.signal()
      XCTAssertEqual(releaseReap.wait(timeout: .now() + 3), .success, "Emergency reap release must not be needed")
      return child.wait(pid: pid, flags: 0)
    }
    options.signalEntered = { signalEntered.signal() }
    options.sendSignal = { _, _ in
      nativeSignalEntered.signal()
      nativeSignalCalls.record()
      return 0
    }
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 0"], output: Pipe(), error: Pipe(), environment: [:],
      options: options)
    let shared = ConcurrentProcessReference(process)
    defer {
      releaseReap.signal()
      process.kill()
      XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(workers.wait(timeout: .now() + 3), .success)
    }
    XCTAssertEqual(reapEntered.wait(timeout: .now() + 2), .success)
    workers.enter()
    DispatchQueue.global().async {
      shared.process.terminate()
      signalFinished.signal()
      workers.leave()
    }
    XCTAssertEqual(signalEntered.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(nativeSignalEntered.wait(timeout: .now() + 0.25), .timedOut, "Entered signal must contend behind actual reap")
    XCTAssertEqual(signalFinished.wait(timeout: .now()), .timedOut, "Signal must not return before actual reap is released")
    releaseReap.signal()
    XCTAssertEqual(signalFinished.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(process.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(try process.terminationStatus(), 0)
    XCTAssertEqual(nativeSignalCalls.completionCount, 0, "Reaped child must reject the entered signal after lock contention")
    let pid = try XCTUnwrap(child.pid)
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD)
    print("NATIVE_CHILD serialized-reap joined pid=\(pid)")
  }

  func testAfterLaunchErrorWaitsForHeldReaderExitsOnBothRoutes() throws { try assertErrorWaitsForHeldReaderExits(afterLaunchError: true) }

  func testOutputLimitWaitsForHeldReaderExitsOnBothRoutes() throws { try assertErrorWaitsForHeldReaderExits(afterLaunchError: false) }

  private func assertErrorWaitsForHeldReaderExits(afterLaunchError: Bool) throws {
    let fixture = try NativeOwnershipFixture(prefix: "HeldErrorReaders")
    defer { fixture.clean() }
    for descriptor in [nil, fixture.owned.descriptor] as [Int32?] {
      let ready = fixture.directory.appendingPathComponent("ready-\(descriptor == nil ? "inherited" : "descriptor")")
      let child = CancellationCheckpointChildProbe()
      let exits = ReaderExitProbe()
      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let returned = DispatchSemaphore(value: 0)
      let errors = SubprocessFailures()
      let workers = DispatchGroup()
      let readers = DispatchGroup()
      let disarm = DispatchSemaphore(value: 0)
      let emergency = DispatchGroup()
      emergency.enter()
      DispatchQueue.global().async {
        defer { emergency.leave() }
        if disarm.wait(timeout: .now() + 5) == .timedOut {
          XCTFail("Emergency held-reader release must not be needed")
          release.signal()
          release.signal()
          child.emergencyKillIfOwned()
        }
      }
      defer {
        release.signal()
        release.signal()
        disarm.signal()
        emergency.wait()
        workers.wait()
        readers.wait()
      }
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.waitForChild = child.wait
      let configured = capture
      let expected = NSError(domain: "HeldAfterLaunch", code: 42)
      workers.enter()
      DispatchQueue.global().async {
        defer {
          returned.signal();
          workers.leave()
        }
        do {
          _ = try configured.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; echo $$ > \"$1\"; printf overflow; while :; do :; done", "fixture", ready.path], timeout: 10,
            maximumOutputBytes: afterLaunchError ? 1_024 : 2, workingDirectoryDescriptor: descriptor, environment: [:],
            afterLaunch: {
              let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(3))
              while !FileManager.default.fileExists(atPath: ready.path) && fixtureRuntime.monotonicNow() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
              }
              XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
              if afterLaunchError { throw expected }
            },
            onReaderExit: {
              readers.enter()
              defer { readers.leave() }
              entered.signal()
              XCTAssertEqual(release.wait(timeout: .now() + 6), .success)
              exits.record()
            })
          XCTFail("Expected the selected capture error")
        } catch {
          XCTAssertEqual(exits.completionCount, 2, "Capture must join held reader exits before accepting its error")
          errors.record(error)
        }
      }
      XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(child.nativeCompletion.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(returned.wait(timeout: .now() + 0.25), .timedOut, "Capture error must remain held until reader exits complete")
      release.signal()
      release.signal()
      workers.wait()
      readers.wait()
      disarm.signal()
      emergency.wait()
      let error = try XCTUnwrap(errors.first)
      if afterLaunchError {
        XCTAssertEqual((error as NSError).domain, expected.domain)
        XCTAssertEqual((error as NSError).code, expected.code)
      } else {
        guard case SubprocessError.outputLimit = error else { return XCTFail("Expected outputLimit, got \(error)") }
      }
      let pid = try XCTUnwrap(child.pid)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD)
      print("NATIVE_CHILD held-error-readers joined pid=\(pid) readers=\(exits.completionCount)")
    }
  }

  func testOwnedChildInterruptedWaitRetainsOwnershipUntilNativeReap() throws {
    let fixture = try NativeOwnershipFixture(prefix: "InterruptedWait")
    defer { fixture.clean() }
    let probe = ChildWaitProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .interrupted) }
    options.sendSignal = { probe.signal(pid: $0, number: $1) }
    let output = Pipe()
    let error = Pipe()
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], output: output, error: error, environment: [:],
      options: options)
    defer {
      probe.cleanNativeChild(after: process)
      output.fileHandleForReading.closeFile()
      error.fileHandleForReading.closeFile()
    }
    XCTAssertEqual(probe.firstWait.wait(timeout: .now() + 2), .success)
    XCTAssertTrue(process.isRunning)
    process.terminate()
    XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
    XCTAssertFalse(process.isRunning)
    XCTAssertEqual(probe.signals, [SIGTERM])
    let pid = try XCTUnwrap(probe.pid)
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testOwnedChildNonInterruptedWaitErrorKillsJoinsAndPreservesFirstCause() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NonInterruptedWait")
    defer { fixture.clean() }
    let probe = ChildWaitProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .failed(EIO)) }
    options.sendSignal = { probe.signal(pid: $0, number: $1) }
    let output = Pipe()
    let error = Pipe()
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], output: output, error: error, environment: [:],
      options: options)
    defer {
      probe.cleanNativeChild(after: process)
      output.fileHandleForReading.closeFile()
      error.fileHandleForReading.closeFile()
    }
    XCTAssertEqual(probe.firstWait.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(probe.signals, [SIGKILL])
    XCTAssertThrowsError(try process.terminationStatus()) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(wrapped.code, Int(EIO))
      XCTAssertTrue(wrapped.localizedDescription.contains("Reap child for sh"))
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(EIO))
    }
    let pid = try XCTUnwrap(probe.pid)
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testDirectProcessPreservesOriginalWaitErrorAfterNativeKillReportsSignalError() throws {
    let fixture = try NativeOwnershipFixture(prefix: "DirectFirstWaitError")
    defer { fixture.clean() }
    let probe = ChildWaitProbe()
    let failures = ProcessFailureProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .failed(EIO)) }
    options.sendSignal = { pid, signal in
      XCTAssertEqual(probe.signal(pid: pid, number: signal), 0, "Injected EACCES must still perform the actual native kill")
      return EACCES
    }
    options.failureRecorded = failures.record
    let output = Pipe()
    let error = Pipe()
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], directoryDescriptor: fixture.owned.descriptor,
      output: output, error: error, environment: [:], options: options)
    let readers = DispatchGroup()
    for handle in [output.fileHandleForReading, error.fileHandleForReading] {
      readers.enter()
      DispatchQueue.global().async {
        _ = handle.readDataToEndOfFile()
        readers.leave()
      }
    }
    defer {
      probe.cleanNativeChild(after: process)
      readers.wait()
      output.fileHandleForReading.closeFile()
      error.fileHandleForReading.closeFile()
    }
    XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(probe.signals, [SIGKILL])
    XCTAssertEqual(failures.errors.count, 2)
    let first = try XCTUnwrap(failures.errors.first)
    assertNativePOSIXRefusal(first, code: EIO, operation: "Reap child for sh")
    if let later = failures.errors.last { assertNativePOSIXRefusal(later, code: EACCES, operation: "Signal child for sh") }
    XCTAssertThrowsError(try process.terminationStatus()) { error in
      assertNativePOSIXRefusal(error, code: EIO, operation: "Reap child for sh")
      XCTAssertTrue((error as NSError) === first, "Direct terminationStatus must throw the original contextual EIO object")
    }
    var status: Int32 = 0
    XCTAssertEqual(
      Darwin.waitpid(try XCTUnwrap(probe.pid), &status, WNOHANG), -1,
      "Direct EIO completion must follow actual native join before fixture cleanup")
    XCTAssertEqual(errno, ECHILD)
    readers.wait()
  }

  func testNativeWaitAdapterMapsRunningInterruptedErrorsAndExitStatusesExactly() {
    for (result, status, errorNumber, expected) in [
      (pid_t(0), Int32(0), Int32(0), "running"), (-1, 0, EINTR, "interrupted"), (-1, 0, EIO, "failed:\(EIO)"),
      (77, 37 << 8, 0, "exited:37"), (77, SIGTERM, 0, "exited:\(SIGTERM)"), (77, SIGTERM | 0x80, 0, "exited:\(SIGTERM)"),
    ] {
      let actual = DescriptorProcessOptions.nativeWait(pid: 77, flags: WNOHANG) { pid, nativeStatus, flags in
        XCTAssertEqual(pid, 77)
        XCTAssertEqual(flags, WNOHANG)
        nativeStatus.pointee = status
        errno = errorNumber
        return result
      }
      let mapped: String
      switch actual {
      case .running: mapped = "running"
      case .interrupted: mapped = "interrupted"
      case .failed(let code): mapped = "failed:\(code)"
      case .exited(let code): mapped = "exited:\(code)"
      }
      XCTAssertEqual(mapped, expected, "Native wait adapter must preserve exact syscall mapping")
    }
  }

  func testChildWaitProbeNeverReachesNativeSignalAfterActualReapOrECHILD() throws {
    for independentlyReaped in [false, true] {
      let calls = ReaderExitProbe()
      let probe = ChildWaitProbe(sendNativeSignal: { _, _ in
        calls.record()
        return ESRCH
      })
      var options = DescriptorProcessOptions()
      options.waitForChild = { pid, flags in
        if !independentlyReaped { return probe.wait(pid: pid, flags: flags, firstResult: .running) }
        let result = DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
        if case .exited(let status) = result {
          XCTAssertEqual(status, 0)
          _ = probe.wait(pid: pid, flags: flags, firstResult: .running)
          guard case .failed(ECHILD) = probe.wait(pid: pid, flags: flags, firstResult: .running) else {
            XCTFail("Independent actual reap must precede native ECHILD in the probe")
            return result
          }
        }
        return result
      }
      let output = Pipe()
      let error = Pipe()
      defer {
        for pipe in [output, error] {
          pipe.fileHandleForReading.closeFile()
          pipe.fileHandleForWriting.closeFile()
        }
      }
      let process = try DescriptorProcess(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 0"], output: output, error: error, options: options)
      defer {
        if process.isRunning { process.kill() }
        XCTAssertEqual(process.wait(timeout: .now() + 3), .success, "Checked native child must join before pipe cleanup")
      }
      XCTAssertEqual(process.wait(timeout: .now() + 3), .success)
      XCTAssertEqual(try process.terminationStatus(), 0)
      let child = try XCTUnwrap(probe.pid)
      XCTAssertEqual(probe.signal(pid: child, number: SIGTERM), ESRCH)
      XCTAssertEqual(calls.completionCount, 0, "Released PID must never reach the controlled native signal boundary")
      XCTAssertTrue(probe.signals.isEmpty)
    }
  }

  func testDescriptorStateNeverSignalsAfterCompletionAndPreservesWaitErrors() throws {
    let signals = ReaderExitProbe()
    let waits = ReaderExitProbe()
    var options = DescriptorProcessOptions()
    options.waitForChild = { _, _ in
      waits.record()
      return waits.completionCount == 1 ? .exited(7) : .running
    }
    options.sendSignal = { _, _ in
      signals.record();
      return 0
    }
    let completed = DescriptorProcessState(command: "fixture", options: options)
    XCTAssertTrue(completed.reapIfExited(pid: 77))
    completed.signal(SIGTERM, pid: 77)
    XCTAssertTrue(completed.reapIfExited(pid: 77))
    XCTAssertEqual(waits.completionCount, 1, "Completed reap must not call the wait seam again")
    XCTAssertEqual(try completed.terminationStatus(), 7)
    XCTAssertEqual(signals.completionCount, 0)

    options.waitForChild = { _, _ in .interrupted }
    let interrupted = DescriptorProcessState(command: "fixture", options: options)
    XCTAssertFalse(interrupted.reapIfExited(pid: 77))
    XCTAssertTrue(interrupted.isRunning)
    options.waitForChild = { _, _ in .failed(ECHILD) }
    let missing = DescriptorProcessState(command: "fixture", options: options)
    XCTAssertTrue(missing.reapIfExited(pid: 77))
    missing.signal(SIGKILL, pid: 77)
    XCTAssertEqual(signals.completionCount, 0)
    XCTAssertThrowsError(try missing.terminationStatus()) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(wrapped.code, Int(ECHILD))
      XCTAssertTrue(wrapped.localizedDescription.contains("Reap child for fixture"))
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(ECHILD))
    }
  }

  private func assertAllocationFailure(failure: Int, released: Int, operation: String) throws {
    let fixture = try NativeOwnershipFixture(prefix: "AllocationFailure")
    let directory = fixture.directory
    defer { fixture.clean() }
    let sentinel = directory.appendingPathComponent("launched")
    let script = "printf launched > '\(sentinel.path)'"
    let probe = AllocationProbe(failingAttempt: failure)
    defer { probe.cleanUnreleasedPointers() }
    let launched = DispatchSemaphore(value: 0)
    let readers = DispatchSemaphore(value: 0)
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.duplicateString = { probe.duplicate($0) }
    capture.processOptions.releaseString = { probe.release($0) }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 1, environment: ["A": "a", "B": "b", "C": "c"],
        afterLaunch: { launched.signal() }, onReaderExit: { readers.signal() })
    ) { error in assertNativePOSIXRefusal(error, code: ENOMEM, operation: "\(operation) for sh") }
    XCTAssertEqual(probe.attemptCount, failure)
    XCTAssertEqual(probe.allocationCount, released)
    XCTAssertEqual(probe.releasedCount, released)
    XCTAssertTrue(probe.everyPointerReleasedOnce, "Every partial vector pointer must be released exactly once before emergency cleanup")
    XCTAssertEqual(launched.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(readers.wait(timeout: .now()), .timedOut)
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
  }

  func testFirstArgumentAllocationFailureReleasesNoneBeforeLaunch() throws {
    try assertAllocationFailure(failure: 1, released: 0, operation: "Allocate arguments")
  }

  func testLaterArgumentAllocationFailureReleasesEarlierStringBeforeLaunch() throws {
    try assertAllocationFailure(failure: 3, released: 2, operation: "Allocate arguments")
  }

  func testFirstEnvironmentAllocationFailureReleasesArgumentsBeforeLaunch() throws {
    try assertAllocationFailure(failure: 4, released: 3, operation: "Allocate environment")
  }

  func testLaterEnvironmentAllocationFailureReleasesEarlierStringsBeforeLaunch() throws {
    try assertAllocationFailure(failure: 6, released: 5, operation: "Allocate environment")
  }

  private func assertEmbeddedNUL(inArgument: Bool) throws {
    let fixture = try NativeOwnershipFixture(prefix: "VectorNUL")
    let directory = fixture.directory
    defer { fixture.clean() }
    let sentinel = directory.appendingPathComponent("launched")
    let script = "printf launched > '\(sentinel.path)'"
    let arguments = ["-c", inArgument ? script + "\u{0}ignored" : script]
    var environment = ["A": "a", "B": "b", "C": "c"]
    if !inArgument {
      let lastKey = try XCTUnwrap(Array(environment.keys).last)
      environment[lastKey] = "value\u{0}ignored"
    }
    let operation = inArgument ? "Allocate arguments" : "Allocate environment"
    let probe = AllocationProbe(failingAttempt: .max)
    defer { probe.cleanUnreleasedPointers() }
    let launched = DispatchSemaphore(value: 0)
    let readers = DispatchSemaphore(value: 0)
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.duplicateString = probe.duplicate
    capture.processOptions.releaseString = probe.release
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments, timeout: 1, environment: environment,
        afterLaunch: { launched.signal() }, onReaderExit: { readers.signal() })
    ) { error in
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected invalid vector, got \(error)") }
      XCTAssertEqual(message, "\(operation) for sh: a value contains NUL")
    }
    let count = inArgument ? 2 : 5
    XCTAssertEqual(probe.attemptCount, count)
    XCTAssertEqual(probe.allocationCount, count)
    XCTAssertEqual(probe.releasedCount, count)
    XCTAssertTrue(probe.everyPointerReleasedOnce, "NUL refusal must release every partial pointer before emergency cleanup")
    XCTAssertEqual(launched.wait(timeout: .now()), .timedOut)
    XCTAssertEqual(readers.wait(timeout: .now()), .timedOut)
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
  }

  func testEmbeddedNULArgumentNeverLaunchesTruncatedCommand() throws { try assertEmbeddedNUL(inArgument: true) }

  func testEmbeddedNULEnvironmentNeverLaunchesTruncatedCommand() throws { try assertEmbeddedNUL(inArgument: false) }
  func testStagedInputTimeoutKillsOwnedChildAndClosesPipes() throws {
    let directory = try makeTemporaryDirectory(prefix: "StagedInputTimeout")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("ignore-term.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let owned = try OwnedDirectory.open(path: directory.path)
    let before = openDescriptors()
    let readerExits = ReaderExitProbe()
    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: executable, arguments: [ready.path], timeout: 0.02, workingDirectoryDescriptor: owned.descriptor,
        standardInput: Data(repeating: 0x41, count: 1_048_576), afterLaunch: { try self.waitForReadyFile(at: ready) },
        onReaderExit: readerExits.record)
    ) { error in guard case SubprocessError.timedOut = error else { return XCTFail("Expected timeout, got \(error)") } }
    let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
    XCTAssertEqual(readerExits.completionCount, 2)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testStderrAloneExceedingOutputLimitReportsOutputLimit() {
    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/echo oversized-stderr >&2"], maximumOutputBytes: 4)
    ) { error in guard case SubprocessError.outputLimit = error else { return XCTFail("Expected output limit, got \(error)") } }
  }
  func testInputCaptureTimeoutAndOutputLimitCloseOwnedPipes() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessInput")
    defer { try? FileManager.default.removeItem(at: directory) }
    let hanging = directory.appendingPathComponent("hang.sh")
    try Data("#!/bin/sh\nwhile :; do :; done\n".utf8).write(to: hanging)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hanging.path)
    let owned = try OwnedDirectory.open(path: directory.path)
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      try assertPipeDescriptorsClose {
        var sawUnlinkedInput = false
        XCTAssertThrowsError(
          try SubprocessCapture(runtime: fixtureRuntime).run(
            executable: hanging, arguments: [], timeout: 0.02, workingDirectoryDescriptor: descriptor,
            standardInput: Data(repeating: 0x41, count: 1_048_576),
            afterLaunch: {
              sawUnlinkedInput = self.openDescriptors().contains { fileDescriptor in
                var information = stat()
                return fstat(fileDescriptor, &information) == 0 && information.st_mode & S_IFMT == S_IFREG && information.st_nlink == 0
                  && information.st_size == 1_048_576
              }
            })
        ) { error in guard case SubprocessError.timedOut = error else { return XCTFail("Expected timeout, got \(error)") } }
        XCTAssertTrue(sawUnlinkedInput)
      }
    }
    try assertPipeDescriptorsClose {
      XCTAssertThrowsError(
        try SubprocessCapture(runtime: fixtureRuntime).run(
          executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 1, maximumOutputBytes: 2,
          standardInput: Data("request".utf8), afterLaunch: nil)
      ) { error in guard case SubprocessError.outputLimit = error else { return XCTFail("Expected output limit, got \(error)") } }
    }
  }

  func testSuppliedInputAndEnvironmentWorkOnBothLaunchRoutesAndFailuresCloseDescriptors() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessInputRoutes")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owned = try OwnedDirectory.open(path: directory.path)
    let input = Data("owned input".utf8)
    let environment = ["PATH": "/usr/bin:/bin", "SL_INPUT_TEST": "runtime-owned"]
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
      environment: environment)
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      try assertPipeDescriptorsClose {
        let result = try SubprocessCapture(runtime: runtime).run(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf '%s:%s' \"$PATH\" \"$SL_INPUT_TEST\""], timeout: 2,
          workingDirectoryDescriptor: descriptor, afterLaunch: nil)
        XCTAssertEqual(String(decoding: result.standardOutput, as: UTF8.self), "/usr/bin:/bin:runtime-owned")
      }
      try assertPipeDescriptorsClose {
        let result = try SubprocessCapture(runtime: runtime).run(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf '%s:' \"$SL_INPUT_TEST\"; cat"], timeout: 2,
          workingDirectoryDescriptor: descriptor, standardInput: input, environment: ["SL_INPUT_TEST": "provided"], afterLaunch: nil)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(String(decoding: result.standardOutput, as: UTF8.self), "provided:owned input")
      }
      try assertPipeDescriptorsClose {
        XCTAssertThrowsError(
          try SubprocessCapture(runtime: runtime).run(
            executable: URL(fileURLWithPath: "/nonexistent/session-logbook-test"), arguments: [], timeout: 1,
            workingDirectoryDescriptor: descriptor, standardInput: input, afterLaunch: nil)
        ) { error in
          let launchError = error as NSError
          XCTAssertEqual(launchError.domain, NSPOSIXErrorDomain)
          XCTAssertEqual(launchError.code, Int(ENOENT))
          XCTAssertTrue(launchError.localizedDescription.contains("Launch session-logbook-test"))
          let cause = launchError.userInfo[NSUnderlyingErrorKey] as? NSError
          XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain)
          XCTAssertEqual(cause?.code, Int(ENOENT))
        }
      }
      try assertPipeDescriptorsClose {
        XCTAssertThrowsError(
          try SubprocessCapture(runtime: fixtureRuntime).run(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 1, workingDirectoryDescriptor: descriptor,
            standardInput: Data(repeating: 0, count: 8 * 1_024 * 1_024 + 1), afterLaunch: nil)
        ) { error in guard case LogbookError.invalid = error else { return XCTFail("Expected input limit, got \(error)") } }
      }
    }
  }

  func testCancellationJoinsInheritedAndDescriptorChildrenAndReaders() async throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessCancellation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("hang.sh")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let owned = try OwnedDirectory.open(path: directory.path)
    _ = try SubprocessCapture(runtime: fixtureRuntime).run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["warm"])
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let ready = directory.appendingPathComponent("\(descriptor == nil ? "inherited" : "descriptor").pid")
      let readerExits = ReaderExitProbe()
      let before = openDescriptors()
      let task = Task.detached {
        try SubprocessCapture(runtime: fixtureRuntime).run(
          executable: executable, arguments: [ready.path], timeout: 10, workingDirectoryDescriptor: descriptor, afterLaunch: nil,
          onReaderExit: readerExits.record)
      }
      let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(3))
      while !FileManager.default.fileExists(atPath: ready.path) && fixtureRuntime.monotonicNow() < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
      task.cancel()
      do {
        _ = try await task.value
        XCTFail("Cancelled child returned success")
      } catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
      let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
      XCTAssertEqual(kill(pid, 0), -1)
      XCTAssertEqual(errno, ESRCH)
      XCTAssertEqual(readerExits.completionCount, 2)
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
    }
  }

  func testLateReaderWaitCancellationWinsOverSuccessfulReaders() async throws {
    let instant = ContinuousClock().now
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let readerExits = ReaderExitProbe()
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.timeSource = { instant }
    capture.readerWait = { _ in
      entered.signal()
      _ = release.wait(timeout: .now() + 3)
    }
    let task = Task.detached {
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["done"], timeout: 2, afterLaunch: nil, onReaderExit: readerExits.record)
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
    task.cancel()
    release.signal()
    do {
      _ = try await task.value
      XCTFail("Late cancellation returned success")
    } catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
    XCTAssertEqual(readerExits.completionCount, 2)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testReaderWaitCancellationUsesOwnedCleanupBeforeReadersFinish() async throws {
    let entered = DispatchSemaphore(value: 0)
    let readerEntered = DispatchSemaphore(value: 0)
    let releaseWait = DispatchSemaphore(value: 0)
    let releaseReaders = DispatchSemaphore(value: 0)
    let cleanup = DispatchSemaphore(value: 0)
    let readerExits = ReaderExitProbe()
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.readerWait = { _ in
      entered.signal()
      _ = releaseWait.wait(timeout: .now() + 3)
    }
    capture.readPipe = { descriptor, pointer, count in
      readerEntered.signal()
      _ = releaseReaders.wait(timeout: .now() + 3)
      return Darwin.read(descriptor, pointer, count)
    }
    capture.shutdownWait = { _ in cleanup.signal() }
    let task = Task.detached {
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["done"], timeout: 2, afterLaunch: nil, onReaderExit: readerExits.record)
    }
    defer {
      releaseWait.signal()
      releaseReaders.signal()
      releaseReaders.signal()
      task.cancel()
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
    task.cancel()
    releaseWait.signal()
    XCTAssertEqual(cleanup.wait(timeout: .now() + 1), .success, "Cancellation must enter owned cleanup while both readers are held")
    XCTAssertEqual(readerExits.completionCount, 0, "Owned cleanup must precede either reader exit")
    releaseReaders.signal()
    releaseReaders.signal()
    do {
      _ = try await task.value
      XCTFail("Late cancellation returned success")
    } catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
    XCTAssertEqual(readerExits.completionCount, 2)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testCancellationAfterOperationalCleanupEntryWinsAfterBothReadersJoin() async throws {
    let directory = try makeTemporaryDirectory(prefix: "OperationalCleanupCancellation")
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      if owned.matchesCurrentPath {
        XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      } else {
        XCTFail("Operational cleanup fixture identity changed before removal")
      }
    }
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      for cancelled in [false, true] {
        let before = openDescriptors()
        let probe = HeldNativeReapProbe()
        probe.permit()
        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReaders = DispatchSemaphore(value: 0)
        let cleanupEntered = DispatchSemaphore(value: 0)
        let readerExits = ReaderExitProbe()
        let expected = NSError(
          domain: "OperationalCleanupCancellation", code: 73, userInfo: [NSLocalizedDescriptionKey: "First operational failure"])
        var capture = SubprocessCapture(runtime: fixtureRuntime)
        capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
        capture.shutdownWait = { _ in cleanupEntered.signal() }
        let task = Task.detached {
          Result {
            try capture.run(
              executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 0"], timeout: 3, workingDirectoryDescriptor: descriptor,
              afterLaunch: {
                XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
                XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
                XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
                XCTAssertEqual(readerExits.completionCount, 0)
                XCTAssertFalse(Task.isCancelled, "The operational failure must initiate cleanup before cancellation")
                throw expected
              },
              onReaderExit: {
                readerEntered.signal()
                XCTAssertEqual(releaseReaders.wait(timeout: .now() + 10), .success)
                readerExits.record()
              })
          }
        }
        XCTAssertEqual(cleanupEntered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(readerExits.completionCount, 0, "Both reader exits must remain held at operational cleanup entry")
        if cancelled { task.cancel() }
        releaseReaders.signal()
        releaseReaders.signal()
        let result = await task.value
        switch result {
        case .success: XCTFail("Operational cleanup returned output")
        case .failure(let error):
          if cancelled {
            XCTAssertTrue(error is CancellationError, "Cancellation after operational cleanup entry must win, got \(error)")
          } else {
            let wrapped = error as NSError
            XCTAssertEqual(wrapped.domain, expected.domain)
            XCTAssertEqual(wrapped.code, expected.code)
            XCTAssertEqual(wrapped.localizedDescription, expected.localizedDescription, "Uncancelled cleanup must preserve the first error")
          }
        }
        XCTAssertEqual(readerExits.completionCount, 2)
        XCTAssertEqual(probe.reaped.wait(timeout: .now() + 3), .success)
        assertNativeChildJoined(try XCTUnwrap(probe.pid))
        XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
      }
    }
  }

  func testPostReapFirstReaderFailureStartsCleanupBeforeGraceExpiresAndJoinsBothReaders() async throws {
    let directory = try makeTemporaryDirectory(prefix: "PostReapReaderFailure")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owned = try OwnedDirectory.open(path: directory.path)
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let before = openDescriptors()
      let probe = HeldNativeReapProbe()
      probe.permit()
      let releaseFailure = DispatchSemaphore(value: 0)
      let secondReaderEntered = DispatchSemaphore(value: 0)
      let releaseSecondReader = DispatchSemaphore(value: 0)
      let firstReaderExited = DispatchSemaphore(value: 0)
      let cleanupEntered = DispatchSemaphore(value: 0)
      let expiredJoinEntered = DispatchSemaphore(value: 0)
      let readerExits = ReaderExitProbe()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
      capture.readPipe = { descriptor, pointer, count in
        let result = Darwin.read(descriptor, pointer, count)
        guard result > 0, let pointer else { return result }
        let bytes = Data(bytes: pointer, count: result)
        if bytes == Data("stdout".utf8) {
          XCTAssertEqual(releaseFailure.wait(timeout: .now() + 5), .success)
          errno = EIO
          return -1
        }
        XCTAssertEqual(bytes, Data("stderr".utf8))
        secondReaderEntered.signal()
        XCTAssertEqual(releaseSecondReader.wait(timeout: .now() + 5), .success)
        return result
      }
      capture.readerWait = { _ in
        XCTAssertEqual(probe.reaped.wait(timeout: .now()), .success, "The failure must be released only after native child reaping")
        XCTAssertEqual(secondReaderEntered.wait(timeout: .now() + 3), .success)
        releaseFailure.signal()
        XCTAssertEqual(firstReaderExited.wait(timeout: .now() + 3), .success)
      }
      capture.shutdownWait = { _ in
        cleanupEntered.signal()
        XCTAssertEqual(
          expiredJoinEntered.wait(timeout: .now()), .timedOut, "First reader failure must initiate cleanup before grace expires")
        XCTAssertEqual(readerExits.completionCount, 1, "Cleanup must start while the second reader is still held")
        releaseSecondReader.signal()
      }
      capture.beforeExpiredReaderJoin = {
        expiredJoinEntered.signal()
        releaseSecondReader.signal()
      }
      let task = Task.detached {
        Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2"], timeout: 2,
            workingDirectoryDescriptor: descriptor, afterLaunch: nil,
            onReaderExit: {
              readerExits.record()
              firstReaderExited.signal()
            })
        }
      }
      defer {
        releaseFailure.signal()
        releaseSecondReader.signal()
      }
      let result = await task.value
      switch result {
      case .success: XCTFail("Post-reap reader failure returned output")
      case .failure(let error): assertNativePOSIXRefusal(error, code: EIO, operation: "Read stdout for sh")
      }
      XCTAssertEqual(cleanupEntered.wait(timeout: .now()), .success, "Post-reap first reader failure must initiate owned cleanup")
      XCTAssertEqual(
        expiredJoinEntered.wait(timeout: .now()), .timedOut, "Post-reap first reader failure must not reach expired reader grace")
      XCTAssertEqual(readerExits.completionCount, 2)
      let pid = try XCTUnwrap(probe.pid)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
      XCTAssertEqual(errno, ECHILD, "The native child must have been joined")
      XCTAssertEqual(Darwin.kill(pid, 0), -1)
      XCTAssertEqual(errno, ESRCH)
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
    }
  }

  func testCancellationImmediatelyBeforeReturnCannotYieldOutput() async throws {
    let readerExits = ReaderExitProbe()
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.beforeReturn = { withUnsafeCurrentTask { $0?.cancel() } }
    let task = Task.detached {
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["done"], timeout: 2, afterLaunch: nil, onReaderExit: readerExits.record)
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled return yielded output")
    } catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
    XCTAssertEqual(readerExits.completionCount, 2)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testCancellationAfterPipeReadGraceWinsWhileReadersJoin() async throws {
    let enteredGrace = DispatchSemaphore(value: 0)
    let enteredFinalJoin = DispatchSemaphore(value: 0)
    let enteredRead = DispatchSemaphore(value: 0)
    let releaseReaders = DispatchSemaphore(value: 0)
    let readerExits = ReaderExitProbe()
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.readerWait = { _ in enteredGrace.signal() }
    capture.beforeExpiredReaderJoin = { enteredFinalJoin.signal() }
    capture.readPipe = { descriptor, pointer, count in
      enteredRead.signal()
      _ = releaseReaders.wait(timeout: .now() + 3)
      errno = EIO
      return -1
    }
    let task = Task.detached {
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["done"], timeout: 1, afterLaunch: nil, onReaderExit: readerExits.record)
    }
    defer {
      releaseReaders.signal()
      releaseReaders.signal()
      task.cancel()
    }
    XCTAssertEqual(enteredGrace.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(enteredRead.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(enteredRead.wait(timeout: .now() + 3), .success)
    XCTAssertEqual(enteredFinalJoin.wait(timeout: .now() + 3), .success)
    task.cancel()
    releaseReaders.signal()
    releaseReaders.signal()
    do {
      _ = try await task.value
      XCTFail("Cancellation during reader join returned output")
    } catch is CancellationError {} catch { XCTFail("Expected cancellation after pipe-read grace, got \(error)") }
    XCTAssertEqual(readerExits.completionCount, 2)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testInputStagingFaultsPreserveOperationAndCloseOwnedFile() throws {
    let failures: [(name: String, operation: String, code: Int)] = [
      ("create", "Create", Int(EACCES)), ("unlink", "Unlink", Int(EACCES)), ("cloexec", "Set close-on-exec on", Int(EIO)),
      ("write", "Write", Int(EIO)), ("rewind", "Rewind", Int(EIO)),
    ]
    for failure in failures {
      let probe = InputStagingProbe()
      defer {
        probe.closeRetainedHandle()
        if let path = probe.path { _ = Darwin.unlink(path) }
      }
      let before = openDescriptors()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.inputStaging.createFile = { template in
        if failure.name == "create" {
          errno = EACCES
          return -1
        }
        return probe.create(template)
      }
      capture.inputStaging.handleCreated = { probe.retain($0) }
      capture.inputStaging.unlinkFile = { probe.unlink($0, failFirst: failure.name == "unlink") }
      capture.inputStaging.setCloseOnExec = { descriptor in
        if failure.name == "cloexec" {
          errno = EIO
          return -1
        }
        return Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      }
      capture.inputStaging.write = { handle, data in
        if failure.name == "write" { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        try handle.write(contentsOf: data)
      }
      capture.inputStaging.rewind = { handle in
        if failure.name == "rewind" { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        try handle.seek(toOffset: 0)
      }
      XCTAssertThrowsError(
        try capture.run(
          executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 2, standardInput: Data("input".utf8), afterLaunch: nil)
      ) { error in
        let wrapped = error as NSError
        XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain, failure.name)
        XCTAssertEqual(wrapped.code, failure.code, failure.name)
        XCTAssertTrue(
          wrapped.localizedDescription.hasPrefix("\(failure.operation) input staging file for cat:"), wrapped.localizedDescription)
        let cause = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain, failure.name)
        XCTAssertEqual(cause?.code, failure.code, failure.name)
      }
      if let path = probe.path { XCTAssertFalse(FileManager.default.fileExists(atPath: path), failure.name) }
      if let descriptor = probe.descriptor {
        XCTAssertEqual(fcntl(descriptor, F_GETFD), -1, failure.name)
        XCTAssertEqual(errno, EBADF, failure.name)
      }
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty, failure.name)
    }
    let positive = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 2, standardInput: Data("input".utf8), afterLaunch: nil)
    XCTAssertEqual(positive.standardOutput, Data("input".utf8))
  }

  func testInputStagingCancellationRemainsCancellationError() throws {
    let probe = InputStagingProbe()
    defer {
      probe.closeRetainedHandle()
      if let path = probe.path { _ = Darwin.unlink(path) }
    }
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.inputStaging.createFile = { probe.create($0) }
    capture.inputStaging.handleCreated = { probe.retain($0) }
    capture.inputStaging.write = { _, _ in throw CancellationError() }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 2, standardInput: Data("input".utf8), afterLaunch: nil)
    ) { error in XCTAssertTrue(error is CancellationError, "\(error)") }
    if let path = probe.path { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
    let descriptor = try XCTUnwrap(probe.descriptor)
    XCTAssertEqual(fcntl(descriptor, F_GETFD), -1)
    XCTAssertEqual(errno, EBADF)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testSuccessfulInputStagingExplicitlyClosesRetainedHandle() throws {
    let probe = InputStagingProbe()
    defer {
      probe.closeRetainedHandle()
      if let path = probe.path { _ = Darwin.unlink(path) }
    }
    let before = openDescriptors()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.inputStaging.createFile = { probe.create($0) }
    capture.inputStaging.handleCreated = { probe.retain($0) }
    let output = try capture.run(
      executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 2, standardInput: Data("input".utf8), afterLaunch: nil)
    XCTAssertEqual(output.standardOutput, Data("input".utf8))
    if let path = probe.path { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
    let descriptor = try XCTUnwrap(probe.descriptor)
    XCTAssertEqual(fcntl(descriptor, F_GETFD), -1)
    XCTAssertEqual(errno, EBADF)
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testSuccessfulRewindCancellationPreventsInheritedLaunchAndClosesRetainedHandle() async throws {
    try await assertSuccessfulRewindCancellation(descriptorRelative: false)
  }

  func testSuccessfulRewindCancellationPreventsDescriptorLaunchAndClosesRetainedHandle() async throws {
    try await assertSuccessfulRewindCancellation(descriptorRelative: true)
  }

  private func assertSuccessfulRewindCancellation(descriptorRelative: Bool) async throws {
    let directory = try makeTemporaryDirectory(prefix: "SuccessfulRewindCancellation")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owned = try OwnedDirectory.open(path: directory.path)
    let descriptor: Int32? = descriptorRelative ? owned.descriptor : nil
    for cancelAfterRewind in [false, true] {
      let probe = InputStagingProbe()
      defer {
        probe.closeRetainedHandle()
        if let path = probe.path { _ = Darwin.unlink(path) }
      }
      let before = openDescriptors()
      let readerExits = ReaderExitProbe()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.inputStaging.createFile = { probe.create($0) }
      capture.inputStaging.handleCreated = { probe.retain($0) }
      capture.inputStaging.rewind = { handle in
        try handle.seek(toOffset: 0)
        XCTAssertEqual(try handle.offset(), 0)
        probe.recordRewind()
        if cancelAfterRewind {
          withUnsafeCurrentTask { task in
            XCTAssertNotNil(task)
            task?.cancel()
          }
          XCTAssertTrue(Task.isCancelled)
        }
      }
      let task = Task.detached {
        Result {
          try capture.run(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 3, workingDirectoryDescriptor: descriptor,
            standardInput: Data("successful staging".utf8), afterLaunch: { probe.recordLaunch() }, onReaderExit: readerExits.record)
        }
      }
      let result = await task.value
      if cancelAfterRewind {
        switch result {
        case .success: XCTFail("Cancellation after successful rewind returned output")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(probe.launchCount, 0, "The final staging checkpoint must prevent launch")
        XCTAssertEqual(readerExits.completionCount, 0)
      } else {
        let output = try result.get()
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.standardOutput, Data("successful staging".utf8))
        XCTAssertEqual(output.standardError, Data())
        XCTAssertEqual(probe.launchCount, 1)
        XCTAssertEqual(readerExits.completionCount, 2)
      }
      XCTAssertEqual(probe.rewindCount, 1)
      let path = try XCTUnwrap(probe.path)
      XCTAssertFalse(FileManager.default.fileExists(atPath: path))
      let stagingDescriptor = try XCTUnwrap(probe.descriptor)
      XCTAssertEqual(fcntl(stagingDescriptor, F_GETFD), -1, "The retained handle must be explicitly closed before deferred test cleanup")
      XCTAssertEqual(errno, EBADF)
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
    }
  }
  func testPipeDescriptorsCloseAfterRepeatedSuccess() throws {
    try assertPipeDescriptorsClose {
      let output = try? SubprocessCapture(runtime: fixtureRuntime).run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["ready"])
      XCTAssertEqual(output?.status, 0)
    }
  }

  func testPipeDescriptorsCloseAfterOutputLimit() throws {
    try assertPipeDescriptorsClose {
      XCTAssertThrowsError(
        try SubprocessCapture(runtime: fixtureRuntime).run(
          executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["long output"], maximumOutputBytes: 3)
      ) { error in guard case SubprocessError.outputLimit = error else { return XCTFail("Expected output limit, got \(error)") } }
    }
  }

  func testPipeDescriptorsCloseAfterLaunchFailure() throws {
    try assertPipeDescriptorsClose {
      XCTAssertThrowsError(
        try SubprocessCapture(runtime: fixtureRuntime).run(
          executable: URL(fileURLWithPath: "/nonexistent/session-logbook-test"), arguments: [])
      ) { error in
        let launchError = error as NSError
        XCTAssertEqual(launchError.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(launchError.code, Int(ENOENT))
        XCTAssertTrue(launchError.localizedDescription.contains("Launch session-logbook-test"))
        let cause = launchError.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(cause?.code, Int(ENOENT))
      }
    }
  }

  func testPipeDescriptorsCloseAfterTimeout() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessDescriptorTimeout")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("hang.sh")
    try Data("#!/bin/sh\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

    try assertPipeDescriptorsClose {
      XCTAssertThrowsError(try SubprocessCapture(runtime: fixtureRuntime).run(executable: executable, arguments: [], timeout: 0.02)) {
        error in guard case SubprocessError.timedOut = error else { return XCTFail("Expected timeout, got \(error)") }
      }
    }
  }

  private func assertPipeDescriptorsClose(_ run: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
    try run()
    let before = openDescriptors()
    for _ in 0..<8 { try run() }
    let retained = openDescriptors().subtracting(before)
    XCTAssertTrue(retained.isEmpty, "Retained descriptors: \(retained.sorted())", file: file, line: line)
  }

  private func openDescriptors() -> Set<Int32> { Set((0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 || errno != EBADF }) }

  func testConcurrentPipeDrainingCapturesLargeStdoutAndStderr() throws {
    let output = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", "/usr/bin/head -c 262144 /dev/zero; /usr/bin/head -c 262144 /dev/zero >&2"])
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(output.standardOutput.count, 262_144)
    XCTAssertEqual(output.standardError.count, 262_144)
  }

  func testHangingFixtureReportsTimeout() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessTimeout")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("hang.sh")
    try Data("#!/bin/sh\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

    XCTAssertThrowsError(try SubprocessCapture(runtime: fixtureRuntime).run(executable: executable, arguments: [], timeout: 0.1)) { error in
      guard case SubprocessError.timedOut = error else { return XCTFail("Expected timeout, got \(error)") }
    }
  }

  func testTimeoutKillsAProcessThatIgnoresTermination() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessKill")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("ignore-term.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: executable, arguments: [ready.path], timeout: 0.1, afterLaunch: { try self.waitForReadyFile(at: ready) })
    ) { error in guard case SubprocessError.timedOut = error else { return XCTFail("Expected timeout, got \(error)") } }
    let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testEarlyAfterLaunchFailureSendsGracefulTerminationAndJoinsReaders() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessGracefulTerm")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("record-term.sh")
    let marker = directory.appendingPathComponent("term-received")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap 'echo received > \"$1\"; exit 0' TERM\necho $$ > \"$2\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let expected = NSError(domain: "SubprocessGracefulTerm", code: 42)
    let readerExits = ReaderExitProbe()

    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: executable, arguments: [marker.path, ready.path], timeout: 10,
        afterLaunch: {
          try self.waitForReadyFile(at: ready)
          throw expected
        }, onReaderExit: readerExits.record)
    ) { error in
      XCTAssertEqual((error as NSError).domain, expected.domain)
      XCTAssertEqual((error as NSError).code, expected.code)
    }
    XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "received")
    let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
    XCTAssertEqual(readerExits.completionCount, 2)
  }

  func testThrowingAfterLaunchPreservesOriginalError() throws {
    let directory = try makeTemporaryDirectory(prefix: "SubprocessAfterLaunch")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("ignore-term.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let expected = NSError(domain: "SubprocessAfterLaunch", code: 42, userInfo: [NSLocalizedDescriptionKey: "Readiness failed"])
    let start = fixtureRuntime.monotonicNow()

    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: executable, arguments: [ready.path], timeout: 10,
        afterLaunch: {
          try self.waitForReadyFile(at: ready);
          throw expected
        })
    ) { error in
      XCTAssertEqual((error as NSError).domain, expected.domain)
      XCTAssertEqual((error as NSError).code, expected.code)
    }
    XCTAssertLessThan(start.duration(to: fixtureRuntime.monotonicNow()), .seconds(4))
    let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testFixtureOwnedInheritedPipeWriterOutlivesCaptureAndIsNativelyJoined() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeInheritedPipeWriter")
    let writer = NativeInheritedPipeWriter()
    defer {
      do {
        try writer.join();
        fixture.clean()
      } catch { XCTFail("Fixture-owned inherited writer cleanup failed: \(error)") }
    }
    let readerExits = ReaderExitProbe()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.pipeHandlesCreated = { _, _, output, error in writer.start(output: output, error: error) }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["ready"], timeout: 5, afterLaunch: nil, onReaderExit: readerExits.record)
    ) { error in guard case SubprocessError.pipeRead = error else { return XCTFail("Expected pipe-read failure, got \(error)") } }
    XCTAssertEqual(readerExits.completionCount, 2)
  }

  func testInheritedWriterJoinClaimsExclusiveOwnershipWithoutHoldingItsLockAcrossWait() async throws {
    let writer = NativeInheritedPipeWriter()
    let output = Pipe()
    let error = Pipe()
    defer {
      try? output.fileHandleForReading.close()
      try? output.fileHandleForWriting.close()
      try? error.fileHandleForReading.close()
      try? error.fileHandleForWriting.close()
    }
    writer.start(output: output.fileHandleForWriting, error: error.fileHandleForWriting)
    let pid = try XCTUnwrap(writer.ownedPID)
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let join = Task.detached {
      Result {
        try writer.join {
          entered.signal()
          XCTAssertEqual(resume.wait(timeout: .now() + 5), .success, "Controlled join must be explicitly released")
        }
      }
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
    // This lock acquisition must be usable while the owning join waits outside the lock.
    XCTAssertEqual(writer.ownedPID, pid)
    XCTAssertThrowsError(try writer.join()) { error in
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected exclusive join refusal, got \(error)") }
      XCTAssertEqual(message, "Inherited writer join is already owned")
    }
    resume.signal()
    let joined = await join.value
    XCTAssertNoThrow(try joined.get())
    XCTAssertNil(writer.ownedPID, "Successful native reap immediately retires PID ownership")
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD)
    XCTAssertThrowsError(try writer.join()) { error in
      guard case LogbookError.invalid(let message) = error else { return XCTFail("Expected retired ownership refusal, got \(error)") }
      XCTAssertEqual(message, "Inherited writer was not created")
    }
  }

  private func waitForReadyFile(at url: URL) throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(10))
    while !FileManager.default.fileExists(atPath: url.path) {
      guard clock.now < deadline else {
        throw NSError(domain: "SubprocessCaptureTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixture never became ready"])
      }
      Thread.sleep(forTimeInterval: 0.01)
    }
  }

  func testOutputLimitReportsAnError() {
    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["long output"], maximumOutputBytes: 3)
    ) { error in guard case SubprocessError.outputLimit = error else { return XCTFail("Expected output limit, got \(error)") } }
  }

  func testOutputOverflowStopsHangingOwnedChildBeforeDeadline() throws {
    let directory = try makeTemporaryDirectory(prefix: "OverflowHangingChild")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("overflow.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nprintf 'overflow'\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    var ownedPID: pid_t?
    let readerExits = ReaderExitProbe()
    let start = fixtureRuntime.monotonicNow()
    XCTAssertThrowsError(
      try SubprocessCapture(runtime: fixtureRuntime).run(
        executable: executable, arguments: [ready.path], timeout: 5, maximumOutputBytes: 2,
        afterLaunch: {
          try self.waitForReadyFile(at: ready)
          ownedPID = try XCTUnwrap(pid_t(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        }, onReaderExit: readerExits.record)
    ) { error in guard case SubprocessError.outputLimit = error else { return XCTFail("Expected output limit, got \(error)") } }
    XCTAssertLessThan(start.duration(to: fixtureRuntime.monotonicNow()), .seconds(2))
    XCTAssertEqual(readerExits.completionCount, 2)
    let pid = try XCTUnwrap(ownedPID)
    XCTAssertEqual(Darwin.kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testFailedTerminationAndKillKeepFirstErrorAndPOSIXCleanupCausesUntilNativeReap() throws {
    let directory = try makeTemporaryDirectory(prefix: "PendingChildCleanup")
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("hang.sh")
    let ready = directory.appendingPathComponent("ready")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$1\"\nwhile :; do :; done\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let expected = NSError(domain: "FirstCaptureFailure", code: 17)
    let readerExits = ReaderExitProbe()
    let probe = HeldNativeReapProbe()
    let killAttempted = DispatchSemaphore(value: 0)
    var joined = false
    defer {
      probe.permit()
      if !joined, let pid = probe.pid {
        _ = Darwin.kill(pid, SIGKILL)
        let deadline = ContinuousClock().now.advanced(by: .seconds(3))
        while Darwin.kill(pid, 0) == 0 && ContinuousClock().now < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(Darwin.kill(pid, 0), -1, "Emergency cleanup must finish native reaping")
        XCTAssertEqual(errno, ESRCH)
      }
    }
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
    capture.processOptions.sendSignal = { _, signal in
      if signal == SIGTERM { return EACCES }
      if signal == SIGKILL {
        killAttempted.signal()
        return EPERM
      }
      return EINVAL
    }
    XCTAssertThrowsError(
      try capture.run(
        executable: executable, arguments: [ready.path], timeout: 3,
        afterLaunch: {
          try self.waitForReadyFile(at: ready)
          XCTAssertEqual(probe.entered.wait(timeout: .now() + 3), .success)
          throw expected
        }, onReaderExit: readerExits.record)
    ) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, "SessionLogbook.SubprocessCleanup")
      XCTAssertEqual(wrapped.code, 1)
      let causes = wrapped.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] ?? []
      XCTAssertEqual(causes.first?.domain, expected.domain)
      XCTAssertEqual(causes.first?.code, expected.code)
      XCTAssertTrue(
        causes.contains { $0.domain == NSPOSIXErrorDomain && $0.code == Int(EACCES) && $0.localizedDescription.contains("Signal child") })
      XCTAssertTrue(
        causes.contains { $0.domain == NSPOSIXErrorDomain && $0.code == Int(EPERM) && $0.localizedDescription.contains("Signal child") })
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain, expected.domain)
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, expected.code)
      XCTAssertEqual(probe.reaped.wait(timeout: .now()), .timedOut, "Native reap must remain withheld through the pending assertion")
      if let pid = probe.pid { XCTAssertEqual(Darwin.kill(pid, 0), 0, "The failed signals must leave the owned child alive") }
    }
    XCTAssertEqual(killAttempted.wait(timeout: .now()), .success)
    XCTAssertEqual(readerExits.completionCount, 2)
    let pid = try XCTUnwrap(probe.pid)
    probe.permit()
    XCTAssertEqual(Darwin.kill(pid, SIGKILL), 0)
    // Signal failures select native fallback reaping, so completion is proven with native PID and waitpid checks.
    let deadline = ContinuousClock().now.advanced(by: .seconds(3))
    while Darwin.kill(pid, 0) == 0 && ContinuousClock().now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    XCTAssertEqual(Darwin.kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
    var status: Int32 = 0
    XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
    XCTAssertEqual(errno, ECHILD, "The native child must have been joined after releasing pending ownership")
    joined = errno == ECHILD
  }

  func testPendingCleanupDeduplicatesRepeatedFailuresAndKeepsDistinctCausesUntilNativeReap() throws {
    let directory = try makeTemporaryDirectory(prefix: "RepeatedCleanupFailures")
    let owned = try OwnedDirectory.open(path: directory.path)
    defer {
      if owned.matchesCurrentPath {
        XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
      } else {
        XCTFail("Repeated failure fixture identity changed before removal")
      }
    }
    let ready = directory.appendingPathComponent("ready")
    let probe = ChildWaitProbe()
    let failures = ProcessFailureProbe()
    let failureObserved = DispatchSemaphore(value: 0)
    let readerExits = ReaderExitProbe()
    let before = openDescriptors()
    var joined = false
    defer {
      if !joined, let pid = probe.pid {
        _ = Darwin.kill(pid, SIGKILL)
        let deadline = ContinuousClock().now.advanced(by: .seconds(3))
        while Darwin.kill(pid, 0) == 0 && ContinuousClock().now < deadline { Thread.sleep(forTimeInterval: 0.01) }
        assertNativeChildJoined(pid)
      }
    }
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .failed(EIO)) }
    capture.processOptions.failureRecorded = {
      failures.record($0)
      failureObserved.signal()
    }
    capture.processOptions.sendSignal = { _, signal in
      if signal == SIGTERM { return EACCES }
      if signal == SIGKILL { return failures.errors.contains { $0.code == Int(EACCES) } ? EPERM : EACCES }
      return EINVAL
    }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' TERM; printf ready > \"$1\"; while :; do :; done", "fixture", ready.path], timeout: 3,
        workingDirectoryDescriptor: owned.descriptor,
        afterLaunch: {
          try self.waitForReadyFile(at: ready)
          XCTAssertEqual(failureObserved.wait(timeout: .now() + 3), .success)
          XCTAssertEqual(failureObserved.wait(timeout: .now() + 3), .success)
        }, onReaderExit: readerExits.record)
    ) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, "SessionLogbook.SubprocessCleanup")
      XCTAssertEqual(wrapped.code, 1)
      let first = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
      XCTAssertNotNil(first)
      if let first { assertNativePOSIXRefusal(first, code: EIO, operation: "Reap child for sh") }
      let observations = failures.errors
      XCTAssertEqual(observations.count, 4)
      let repeated = observations.filter { $0.code == Int(EACCES) }
      XCTAssertEqual(repeated.count, 2, "The existing signal seam must observe the same cleanup cause twice")
      for error in repeated { assertNativePOSIXRefusal(error, code: EACCES, operation: "Signal child for sh") }
      let causes = wrapped.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] ?? []
      XCTAssertEqual(causes.count, 3, "Pending cleanup must retain exactly one of each distinct failure")
      for (code, operation) in [(EIO, "Reap"), (EACCES, "Signal"), (EPERM, "Signal")] {
        let expected = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(code)), operation: "\(operation) child for sh")
        let matches = causes.filter {
          $0.domain == expected.domain && $0.code == expected.code && $0.localizedDescription == expected.localizedDescription
        }
        XCTAssertEqual(matches.count, 1, "Pending cleanup multiplicity must be one for \(operation) \(code)")
        if let cause = matches.first { assertNativePOSIXRefusal(cause, code: code, operation: "\(operation) child for sh") }
      }
      if let pid = probe.pid {
        var status: Int32 = 0
        XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), 0, "The direct child must still be owned while cleanup is pending")
        XCTAssertEqual(Darwin.kill(pid, 0), 0, "Failed signals must leave the owned child alive")
      } else {
        XCTFail("Pending ownership must retain its native PID")
      }
    }
    XCTAssertEqual(readerExits.completionCount, 2)
    let pid = try XCTUnwrap(probe.pid)
    XCTAssertEqual(Darwin.kill(pid, SIGKILL), 0)
    let deadline = ContinuousClock().now.advanced(by: .seconds(3))
    while Darwin.kill(pid, 0) == 0 && ContinuousClock().now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    assertNativeChildJoined(pid)
    joined = true
    XCTAssertTrue(openDescriptors().subtracting(before).isEmpty)
  }

  func testNativeWaitFailureKeepsItsCauseWhileOwnedChildIsKilledAndReaped() throws {
    let probe = ChildWaitProbe()
    let failures = ProcessFailureProbe()
    let readerExits = ReaderExitProbe()
    var capture = SubprocessCapture(runtime: fixtureRuntime)
    capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1, firstResult: .failed(EIO)) }
    capture.processOptions.sendSignal = { pid, signal in
      if signal == SIGKILL {
        _ = Darwin.kill(pid, SIGKILL)
        return EACCES
      }
      return 0
    }
    capture.processOptions.failureRecorded = { failures.record($0) }
    XCTAssertThrowsError(
      try capture.run(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "while :; do :; done"], timeout: 2, afterLaunch: nil,
        onReaderExit: readerExits.record)
    ) { error in
      let wrapped = error as NSError
      XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain)
      XCTAssertEqual(wrapped.code, Int(EIO))
      XCTAssertTrue(wrapped.localizedDescription.contains("Reap child for sh"))
      XCTAssertEqual((wrapped.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(EIO))
    }
    XCTAssertEqual(probe.firstWait.wait(timeout: .now()), .success)
    XCTAssertTrue(failures.errors.contains { $0.code == Int(EIO) && $0.localizedDescription.contains("Reap child") })
    XCTAssertTrue(failures.errors.contains { $0.code == Int(EACCES) && $0.localizedDescription.contains("Signal child") })
    XCTAssertEqual(readerExits.completionCount, 2)
    let pid = try XCTUnwrap(probe.pid)
    XCTAssertEqual(Darwin.kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testStdoutOnlyPollFailurePreservesExactPOSIXCauseAndJoinsReaders() throws {
    try assertFatalPipeFailure(stream: "stdout", operation: "Poll")
  }

  func testStderrOnlyPollFailurePreservesExactPOSIXCauseAndJoinsReaders() throws {
    try assertFatalPipeFailure(stream: "stderr", operation: "Poll")
  }

  func testStdoutOnlyReadFailurePreservesExactPOSIXCauseAndJoinsReaders() throws {
    try assertFatalPipeFailure(stream: "stdout", operation: "Read")
  }

  func testStderrOnlyReadFailurePreservesExactPOSIXCauseAndJoinsReaders() throws {
    try assertFatalPipeFailure(stream: "stderr", operation: "Read")
  }

  private func assertFatalPipeFailure(stream: String, operation: String, file: StaticString = #filePath, line: UInt = #line) throws {
    let directory = try makeTemporaryDirectory(prefix: "FatalPipeAttribution")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owned = try OwnedDirectory.open(path: directory.path)
    for descriptor in [nil, owned.descriptor] as [Int32?] {
      let before = openDescriptors()
      let probe = FatalPipeFailureProbe(stream: stream, operation: operation)
      let readerExits = ReaderExitProbe()
      var capture = SubprocessCapture(runtime: fixtureRuntime)
      capture.pollPipe = probe.poll
      capture.readPipe = probe.read
      capture.processOptions.waitForChild = { probe.wait(pid: $0, flags: $1) }
      XCTAssertThrowsError(
        try capture.run(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf stdout; printf stderr >&2; while :; do :; done"],
          timeout: 5, workingDirectoryDescriptor: descriptor, afterLaunch: nil, onReaderExit: readerExits.record)
      ) { error in assertNativePOSIXRefusal(error, code: EIO, operation: "\(operation) \(stream) for sh", file: file, line: line) }
      XCTAssertEqual(probe.failureCount, 1, file: file, line: line)
      XCTAssertTrue(probe.unaffectedNativeOperations, file: file, line: line)
      XCTAssertEqual(readerExits.completionCount, 2, file: file, line: line)
      let pid = try XCTUnwrap(probe.pid, file: file, line: line)
      var status: Int32 = 0
      XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1, file: file, line: line)
      XCTAssertEqual(errno, ECHILD, file: file, line: line)
      XCTAssertEqual(Darwin.kill(pid, 0), -1, file: file, line: line)
      XCTAssertEqual(errno, ESRCH, file: file, line: line)
      XCTAssertTrue(openDescriptors().subtracting(before).isEmpty, file: file, line: line)
    }
  }
}
