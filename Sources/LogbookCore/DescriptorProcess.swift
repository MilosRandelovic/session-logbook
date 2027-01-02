import Darwin
import Foundation

enum ChildWaitResult: Sendable {
  case running
  case interrupted
  case exited(Int32)
  case failed(Int32)
}

struct DescriptorProcessOptions: Sendable {
  var duplicateString: @Sendable (_ value: String) -> UnsafeMutablePointer<CChar>? = { strdup($0) }
  var releaseString: @Sendable (_ pointer: UnsafeMutablePointer<CChar>) -> Void = { free($0) }
  var waitForChild: @Sendable (_ pid: pid_t, _ flags: Int32) -> ChildWaitResult = { nativeWait(pid: $0, flags: $1) }
  var sendSignal: @Sendable (_ pid: pid_t, _ signal: Int32) -> Int32 = { Darwin.kill($0, $1) == 0 ? 0 : errno }
  /// Blocks until the child can be reaped, without reaping it. Returns 0, or the error number when the wait failed.
  var waitUntilReapable: @Sendable (_ pid: pid_t) -> Int32 = { nativeWaitUntilReapable(pid: $0) }
  /// How long the reaper sleeps between a look that did not reap the child and its next blocking wait or look, once a
  /// blocking wait has returned. A look is one non-blocking reap attempt under the completion lock.
  var reapRetryInterval: TimeInterval = 0.01
  /// Sleeps the reaper's thread for the retry interval, and what stops a group between two looks at it. Tests replace it to record the
  /// intervals without waiting.
  var reapRetrySleep: @Sendable (_ interval: TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
  var signalEntered: (@Sendable () -> Void)?
  var failureRecorded: (@Sendable (_ error: NSError) -> Void)?

  static func nativeWaitUntilReapable(pid: pid_t) -> Int32 {
    var information = siginfo_t()
    return waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) == 0 ? 0 : errno
  }

  static func nativeWait(
    pid: pid_t, flags: Int32,
    wait: (_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>, _ flags: Int32) -> pid_t = { Darwin.waitpid($0, $1, $2) }
  ) -> ChildWaitResult {
    var status: Int32 = 0
    let result = wait(pid, &status, flags)
    let errorNumber = result < 0 ? errno : 0
    if result == 0 { return .running }
    if result < 0 { return errorNumber == EINTR ? .interrupted : .failed(errorNumber) }
    return .exited(status & 0x7f == 0 ? (status >> 8) & 0xff : status & 0x7f)
  }
}

// The lock serializes signaling and reaping; completion ends PID ownership before another signal can run.
final class DescriptorProcessState: @unchecked Sendable {
  let stopped = DispatchGroup()
  private let lock = NSLock()
  private let command: String
  private let options: DescriptorProcessOptions
  private var completion: Result<Int32, Error>?
  private var pendingError: NSError?
  /// Set while the group is being stopped, which needs its number.
  private var isHeld = false

  init(command: String, options: DescriptorProcessOptions) {
    self.command = command
    self.options = options
    stopped.enter()
  }

  var isRunning: Bool { lock.withLock { completion == nil } }

  func terminationStatus() throws -> Int32 {
    try lock.withLock {
      guard let completion else { throw LogbookError.invalid("Child termination status is unavailable for \(command)") }
      return try completion.get()
    }
  }

  func signal(_ signal: Int32, pid: pid_t) {
    options.signalEntered?()
    lock.withLock {
      guard completion == nil else { return }
      let errorNumber = options.sendSignal(pid, signal)
      recordSignalFailure(errorNumber)
    }
  }

  func reapIfExited(pid: pid_t) -> Bool {
    lock.withLock {
      guard completion == nil else { return true }
      guard !isHeld else { return false }
      let result = pendingError == nil ? options.waitForChild(pid, WNOHANG) : DescriptorProcessOptions.nativeWait(pid: pid, flags: WNOHANG)
      switch result {
      case .running, .interrupted: return false
      case .exited(let status): completion = pendingError.map { .failure($0) } ?? .success(status)
      case .failed(let errorNumber):
        let error = contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Reap child for \(command)")
        recordFailure(error)
        if errorNumber == ECHILD {
          completion = .failure(pendingError ?? error)
        } else {
          // The child is still owned. Subsequent passes use native waitpid, not the failing injected operation.
          recordSignalFailure(options.sendSignal(pid, SIGKILL))
          return false
        }
      }
      stopped.leave()
      return true
    }
  }

  /// Stops everything in the group that the process leads. It has `grace` seconds to clear up, also when the leader itself ends at once.
  func stopGroup(leader: pid_t, grace: TimeInterval, timeSource: () -> ContinuousClock.Instant) {
    // As long as the leader isn’t reaped, no other group can get its number.
    let isOwned = lock.withLock {
      isHeld = completion == nil
      return isHeld
    }
    guard isOwned else { return }
    defer { lock.withLock { isHeld = false } }
    _ = options.sendSignal(-leader, SIGTERM)
    let end = timeSource().advanced(by: .seconds(grace))
    // Signals can’t be sent to a group of which only the ended leader is left.
    while options.sendSignal(-leader, 0) == 0, timeSource() < end { options.reapRetrySleep(0.02) }
    _ = options.sendSignal(-leader, SIGKILL)
  }

  private func recordSignalFailure(_ errorNumber: Int32) {
    guard errorNumber != 0, errorNumber != ESRCH else { return }
    recordFailure(contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Signal child for \(command)"))
  }

  private func recordFailure(_ error: NSError) {
    if pendingError == nil { pendingError = error }
    options.failureRecorded?(error)
  }
}

final class DescriptorProcess {
  private let pid: pid_t
  private let state: DescriptorProcessState

  init(
    executable: URL, arguments: [String], directoryDescriptor: Int32? = nil, output: Pipe, error: Pipe, standardInput: FileHandle? = nil,
    environment: [String: String]? = nil, isGroup: Bool = false, options: DescriptorProcessOptions = DescriptorProcessOptions()
  ) throws {
    let command = executable.lastPathComponent
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    try Self.check(posix_spawn_file_actions_init(&actions), operation: "Initialize launch file actions for \(command)")
    defer { posix_spawn_file_actions_destroy(&actions) }
    try Self.check(posix_spawnattr_init(&attributes), operation: "Initialize launch attributes for \(command)")
    defer { posix_spawnattr_destroy(&attributes) }
    if let directoryDescriptor {
      if #available(macOS 26, *) {
        try Self.check(
          posix_spawn_file_actions_addfchdir(&actions, directoryDescriptor), operation: "Set owned working directory for \(command)")
      } else {
        try Self.check(
          posix_spawn_file_actions_addfchdir_np(&actions, directoryDescriptor), operation: "Set owned working directory for \(command)")
      }
    }
    let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | (isGroup ? POSIX_SPAWN_SETPGROUP : 0)
    try Self.check(posix_spawnattr_setflags(&attributes, Int16(flags)), operation: "Set launch flags for \(command)")
    if let standardInput {
      try Self.check(
        posix_spawn_file_actions_adddup2(&actions, standardInput.fileDescriptor, STDIN_FILENO), operation: "Set staged input for \(command)"
      )
    } else {
      try Self.check(
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), operation: "Set empty input for \(command)")
    }
    try Self.check(
      posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO),
      operation: "Set output capture for \(command)")
    try Self.check(
      posix_spawn_file_actions_adddup2(&actions, error.fileHandleForWriting.fileDescriptor, STDERR_FILENO),
      operation: "Set error capture for \(command)")
    var argumentVector = try Self.allocate([executable.path] + arguments, options: options, operation: "Allocate arguments for \(command)")
    defer { for pointer in argumentVector.compactMap({ $0 }) { options.releaseString(pointer) } }
    var environmentVector = try Self.allocate(
      (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }, options: options,
      operation: "Allocate environment for \(command)")
    defer { for pointer in environmentVector.compactMap({ $0 }) { options.releaseString(pointer) } }
    var launched: pid_t = 0
    let result = argumentVector.withUnsafeMutableBufferPointer { arguments in
      environmentVector.withUnsafeMutableBufferPointer { environment in
        guard let argumentsAddress = arguments.baseAddress, let environmentAddress = environment.baseAddress else { return EINVAL }
        return posix_spawn(&launched, executable.path, &actions, &attributes, argumentsAddress, environmentAddress)
      }
    }
    try Self.check(result, operation: "Launch \(command)")
    pid = launched
    state = DescriptorProcessState(command: command, options: options)
    output.fileHandleForWriting.closeFile()
    error.fileHandleForWriting.closeFile()
    let state = state
    let pid = pid
    // A look is one non-blocking reap attempt under the completion lock, which still owns the PID. After the first look the
    // reaper blocks in the kernel until the child can be reaped, which leaves the child unreaped, and then looks again, so
    // while that wait works it does not poll a running child. A look that does not reap an exited child is repeated after one
    // retry interval. After a failed blocking wait the reaper looks at once, then sleeps one retry interval before it waits
    // again.
    let retryInterval = options.reapRetryInterval
    let waitUntilReapable = options.waitUntilReapable
    let sleep = options.reapRetrySleep
    DispatchQueue.global(qos: .utility).async {
      var waited = false
      var exited = false
      while !state.reapIfExited(pid: pid) {
        if waited { sleep(retryInterval) }
        guard !exited else { continue }
        var result = waitUntilReapable(pid)
        while result == EINTR { result = waitUntilReapable(pid) }
        waited = true
        exited = result == 0
      }
    }
  }

  var isRunning: Bool { state.isRunning }
  func terminationStatus() throws -> Int32 { try state.terminationStatus() }
  func wait(timeout: DispatchTime) -> DispatchTimeoutResult { state.stopped.wait(timeout: timeout) }
  func waitUntilExit() { state.stopped.wait() }
  func terminate() { state.signal(SIGTERM, pid: pid) }
  func kill() { state.signal(SIGKILL, pid: pid) }
  /// Only for one that was started as the leader of a group.
  func stopGroup(grace: TimeInterval, timeSource: () -> ContinuousClock.Instant) {
    state.stopGroup(leader: pid, grace: grace, timeSource: timeSource)
  }

  static func allocate(_ strings: [String], options: DescriptorProcessOptions, operation: String) throws -> [UnsafeMutablePointer<CChar>?] {
    var pointers: [UnsafeMutablePointer<CChar>?] = []
    do {
      for string in strings {
        guard !string.utf8.contains(0) else { throw LogbookError.invalid("\(operation): a value contains NUL") }
        guard let pointer = options.duplicateString(string) else {
          throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM)), operation: operation)
        }
        pointers.append(pointer)
      }
      return pointers + [nil]
    } catch {
      for pointer in pointers.compactMap({ $0 }) { options.releaseString(pointer) }
      throw error
    }
  }

  private static func check(_ status: Int32, operation: String) throws {
    if status != 0 { throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(status)), operation: operation) }
  }
}
