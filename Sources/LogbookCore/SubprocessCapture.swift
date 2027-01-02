import Darwin
import Foundation

public enum SubprocessError: LocalizedError, Sendable {
  case timedOut(String)
  case outputLimit(String)
  case pipeRead(String)

  public var errorDescription: String? {
    switch self {
    case .timedOut(let command): "Timed out waiting for \(command)"
    case .outputLimit(let command): "Output from \(command) exceeded the capture limit"
    case .pipeRead(let command): "Could not read output from \(command)"
    }
  }
}

public struct SubprocessOutput: Sendable {
  public let status: Int32
  public let standardOutput: Data
  public let standardError: Data
}

// NSLock protects every mutable accumulator read and write across the owner, readers and reaper,
// preserving the first operational failure independently of later cleanup failures.
final class SubprocessFailures: @unchecked Sendable {
  private let lock = NSLock()
  private var errors: [Error] = []

  func record(_ error: Error) {
    lock.withLock {
      let incoming = error as NSError
      guard
        !errors.contains(where: {
          let recorded = $0 as NSError
          return recorded.domain == incoming.domain && recorded.code == incoming.code
            && recorded.localizedDescription == incoming.localizedDescription
        })
      else { return }
      errors.append(error)
    }
  }
  var first: Error? { lock.withLock { errors.first } }

  func cleanupPending(command: String) -> NSError {
    lock.withLock {
      var information: [String: Any] = [
        NSLocalizedDescriptionKey: "Cleanup of child for \(command) is still pending; owned reaping continues"
      ]
      if let first = errors.first { information[NSUnderlyingErrorKey] = first as NSError }
      information[NSMultipleUnderlyingErrorsKey] = errors.map { $0 as NSError }
      return NSError(domain: "Logbook.SubprocessCleanup", code: 1, userInfo: information)
    }
  }
}

// The two pipe readers write only through this lock while the owning call waits for both to finish.
final class PipeBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var data = Data()
  private let maximumBytes: Int
  private let failures: SubprocessFailures
  private let command: String

  init(maximumBytes: Int, failures: SubprocessFailures, command: String) {
    self.maximumBytes = maximumBytes
    self.failures = failures
    self.command = command
  }

  func append(_ chunk: Data) {
    lock.lock()
    defer { lock.unlock() }
    let remaining = max(0, maximumBytes - data.count)
    data.append(chunk.prefix(remaining))
    if chunk.count > remaining { failures.record(SubprocessError.outputLimit(command)) }
  }

  var result: Data { lock.withLock { data } }
}

// The lock protects the cancellation flag across the reader and its owner.
private final class ReaderCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }
}

struct InputStagingOperations: Sendable {
  var createFile: @Sendable (_ template: UnsafeMutablePointer<CChar>) -> Int32 = { Darwin.mkstemp($0) }
  var unlinkFile: @Sendable (_ path: UnsafePointer<CChar>) -> Int32 = { Darwin.unlink($0) }
  var setCloseOnExec: @Sendable (_ descriptor: Int32) -> Int32 = { Darwin.fcntl($0, F_SETFD, FD_CLOEXEC) }
  var write: @Sendable (_ handle: FileHandle, _ data: Data) throws -> Void = { try $0.write(contentsOf: $1) }
  var rewind: @Sendable (_ handle: FileHandle) throws -> Void = { try $0.seek(toOffset: 0) }
  var handleCreated: (@Sendable (_ handle: FileHandle) -> Void)?
}

public struct SubprocessCapture: Sendable {
  private static let maximumInputBytes = 8 * 1_024 * 1_024
  static let readerCleanupReserve: TimeInterval = 0.15
  /// How long a group has to clear up when it is stopped, such as Git to remove its locks.
  static let groupGrace: TimeInterval = 3
  var timeSource: @Sendable () -> ContinuousClock.Instant
  private let defaultEnvironment: [String: String]
  var shutdownWait: (@Sendable (_ seconds: TimeInterval) -> Void)?
  var readerWait: (@Sendable (_ seconds: TimeInterval) -> Void)?
  var beforeExpiredReaderJoin: (@Sendable () -> Void)?
  var beforeReturn: (@Sendable () -> Void)?
  var afterChildJoin: (@Sendable () -> Void)?
  var afterReadersJoin: (@Sendable () -> Void)?
  var pipeHandlesCreated:
    (@Sendable (_ standardOutput: FileHandle, _ standardError: FileHandle, _ outputWriter: FileHandle, _ errorWriter: FileHandle) -> Void)?
  var inputStaging = InputStagingOperations()
  var processOptions = DescriptorProcessOptions()
  var readPipe: @Sendable (_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int = { Darwin.read($0, $1, $2) }
  var pollPipe: @Sendable (_ descriptor: UnsafeMutablePointer<pollfd>, _ count: nfds_t, _ timeout: Int32) -> Int32 = {
    Darwin.poll($0, $1, $2)
  }
  public init(runtime: LogbookRuntime, environment: [String: String]? = nil) {
    self.timeSource = runtime.monotonicNow
    self.defaultEnvironment = environment ?? runtime.environment
  }

  public func run(
    executable: URL, arguments: [String], timeout: TimeInterval = 20, maximumOutputBytes: Int = 8 * 1_024 * 1_024,
    workingDirectoryDescriptor: Int32? = nil
  ) throws -> SubprocessOutput {
    try run(
      executable: executable, arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes,
      workingDirectoryDescriptor: workingDirectoryDescriptor, afterLaunch: nil)
  }

  /// Runs a command and its group, and hands over what it prints while it runs, its errors in between.
  func follow(
    executable: URL, arguments: [String], timeout: TimeInterval, workingDirectoryDescriptor: Int32, afterLaunch: (() throws -> Void)?,
    _ received: @escaping @Sendable (_ output: Data) -> Void
  ) throws -> Int32 {
    try run(
      executable: executable, arguments: arguments, timeout: timeout, workingDirectoryDescriptor: workingDirectoryDescriptor, isGroup: true,
      received: received, afterLaunch: afterLaunch
    ).status
  }

  // Tests can wait for a fixture to announce that its signal handler is installed before the timeout starts.
  /// `isGroup` is for what starts other programs, such as hooks. They are stopped together with it, after a moment to clear up, and one that
  /// it leaves running in the background when it ends doesn’t keep this from returning.
  ///
  /// With `received` the output is handed over and not returned, and the errors come in between. It can then be of any size.
  func run(
    executable: URL, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int = 8 * 1_024 * 1_024,
    workingDirectoryDescriptor: Int32? = nil, standardInput: Data? = nil, environment: [String: String]? = nil, isGroup: Bool = false,
    received: (@Sendable (_ output: Data) -> Void)? = nil, afterLaunch: (() throws -> Void)?, onReaderExit: (@Sendable () -> Void)? = nil
  ) throws -> SubprocessOutput {
    try Task.checkCancellation()
    let output = Pipe()
    let error = received == nil ? Pipe() : output
    defer {
      output.fileHandleForReading.closeFile()
      output.fileHandleForWriting.closeFile()
      error.fileHandleForReading.closeFile()
      error.fileHandleForWriting.closeFile()
    }
    pipeHandlesCreated?(output.fileHandleForReading, error.fileHandleForReading, output.fileHandleForWriting, error.fileHandleForWriting)
    let command = executable.lastPathComponent
    let input = try makeStandardInput(standardInput, command: command)
    defer { try? input?.close() }
    let failures = SubprocessFailures()
    var options = processOptions
    let failureRecorded = options.failureRecorded
    options.failureRecorded = { error in
      failures.record(error)
      failureRecorded?(error)
    }
    let process = try DescriptorProcess(
      executable: executable, arguments: arguments, directoryDescriptor: workingDirectoryDescriptor, output: output, error: error,
      standardInput: input, environment: environment ?? defaultEnvironment, isGroup: isGroup, options: options)

    let readers = DispatchGroup()
    let cancellation = ReaderCancellation()
    let standardOutput = PipeBuffer(maximumBytes: maximumOutputBytes, failures: failures, command: command)
    let standardError = PipeBuffer(maximumBytes: maximumOutputBytes, failures: failures, command: command)
    for (handle, buffer, stream) in [
      (output.fileHandleForReading, standardOutput, "stdout"), (error.fileHandleForReading, standardError, "stderr"),
    ].prefix(received == nil ? 2 : 1) {
      readers.enter()
      DispatchQueue.global(qos: .utility).async {
        defer {
          onReaderExit?()
          readers.leave()
        }
        let descriptor = handle.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 64 * 1_024)
        while !cancellation.isCancelled {
          var readiness = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
          let result = pollPipe(&readiness, 1, 100)
          let pollError = result < 0 ? errno : 0
          if result == 0 || (result < 0 && pollError == EINTR) { continue }
          guard result > 0 else {
            failures.record(
              contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(pollError)), operation: "Poll \(stream) for \(command)"))
            break
          }
          let count = bytes.withUnsafeMutableBytes { readPipe(descriptor, $0.baseAddress, $0.count) }
          let readError = count < 0 ? errno : 0
          if count > 0 {
            if let received { received(Data(bytes.prefix(count))) } else { buffer.append(Data(bytes.prefix(count))) }
          } else if count == 0 {
            break
          } else if readError != EINTR && readError != EAGAIN {
            failures.record(
              contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(readError)), operation: "Read \(stream) for \(command)"))
            break
          }
        }
      }
    }

    var deadline = timeSource().advanced(by: .seconds(timeout))
    func remaining() -> TimeInterval {
      let value = timeSource().duration(to: deadline).components
      return max(0, Double(value.seconds) + Double(value.attoseconds) / 1e18)
    }
    func stopAndJoinReaders() -> NSError? {
      if isGroup {
        // Its output is read until then, because a program that can’t print waits.
        process.stopGroup(grace: Self.groupGrace, timeSource: timeSource)
        cancellation.cancel()
        _ = process.wait(timeout: .now() + Self.groupGrace)
      } else {
        cancellation.cancel()
        if process.isRunning { process.terminate() }
        let grace = min(1, remaining())
        shutdownWait?(grace)
        if process.wait(timeout: .now() + grace) == .timedOut, process.isRunning { process.kill() }
        _ = process.wait(timeout: .now() + Self.readerCleanupReserve)
      }
      readers.wait()
      return process.wait(timeout: .now()) == .success ? nil : failures.cleanupPending(command: command)
    }
    func stopAndThrow(_ error: Error) throws -> Never {
      failures.record(error)
      let cleanupError = stopAndJoinReaders()
      try Task.checkCancellation()
      throw cleanupError ?? failures.first ?? error
    }

    do { try afterLaunch?() } catch { try stopAndThrow(error) }
    deadline = timeSource().advanced(by: .seconds(timeout))
    while process.wait(timeout: .now() + min(0.05, remaining())) != .success {
      if Task.isCancelled { try stopAndThrow(CancellationError()) }
      if let error = failures.first { try stopAndThrow(error) }
      if timeSource() >= deadline { try stopAndThrow(SubprocessError.timedOut(command)) }
    }
    afterChildJoin?()
    if Task.isCancelled { try stopAndThrow(CancellationError()) }
    let readerGrace = min(2, remaining())
    let readerDeadline = timeSource().advanced(by: .seconds(readerGrace))
    readerWait?(readerGrace)
    while readers.wait(timeout: .now() + 0.05) != .success {
      if Task.isCancelled { try stopAndThrow(CancellationError()) }
      if let error = failures.first { try stopAndThrow(error) }
      if timeSource() >= readerDeadline {
        cancellation.cancel()
        beforeExpiredReaderJoin?()
        readers.wait()
        try Task.checkCancellation()
        if let error = failures.first { throw error }
        if isGroup { break }
        throw SubprocessError.pipeRead(command)
      }
    }
    afterReadersJoin?()
    try Task.checkCancellation()
    if let error = failures.first { throw error }
    let status = try process.terminationStatus()
    let capturedOutput = standardOutput.result
    let capturedError = standardError.result
    beforeReturn?()
    try Task.checkCancellation()
    return SubprocessOutput(status: status, standardOutput: capturedOutput, standardError: capturedError)
  }

  private func makeStandardInput(_ data: Data?, command: String) throws -> FileHandle? {
    guard let data else { return nil }
    guard data.count <= Self.maximumInputBytes else { throw LogbookError.invalid("Subprocess input exceeded the capture limit") }
    var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("LogbookInput-XXXXXX").path.utf8CString)
    let descriptor = inputStaging.createFile(&template)
    guard descriptor >= 0 else {
      throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), operation: "Create input staging file for \(command)")
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    inputStaging.handleCreated?(handle)
    var isLinked = true
    var operation = "Unlink input staging file for \(command)"
    do {
      guard inputStaging.unlinkFile(template) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      isLinked = false
      operation = "Set close-on-exec on input staging file for \(command)"
      guard inputStaging.setCloseOnExec(descriptor) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      operation = "Write input staging file for \(command)"
      try inputStaging.write(handle, data)
      operation = "Rewind input staging file for \(command)"
      try inputStaging.rewind(handle)
      try Task.checkCancellation()
      return handle
    } catch {
      try? handle.close()
      if isLinked { _ = inputStaging.unlinkFile(template) }
      if error is CancellationError { throw error }
      throw contextualError(error, operation: operation)
    }
  }
}
