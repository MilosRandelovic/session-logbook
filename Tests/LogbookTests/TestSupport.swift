import Darwin
import Foundation
import XCTest

@testable import LogbookCore

// The lock guards the mutable date shared between the test and injected clock closure.
final class TestDateProvider: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Date

  init(_ value: Date) { self.value = value }

  func callAsFunction() -> Date { lock.withLock { value } }

  func set(_ value: Date) { lock.withLock { self.value = value } }
}

func makeTemporaryDirectory(prefix: String = "LogbookTests") throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return directory
}

func canonicalPath(_ url: URL) -> String {
  let standardized = url.standardizedFileURL.path
  guard let resolved = realpath(standardized, nil) else { return standardized }
  defer { free(resolved) }
  return String(cString: resolved)
}

func assertNativePOSIXRefusal(_ error: Error, code: Int32, operation: String, file: StaticString = #filePath, line: UInt = #line) {
  let wrapped = error as NSError
  let native = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
  XCTAssertEqual(wrapped.domain, NSPOSIXErrorDomain, file: file, line: line)
  XCTAssertEqual(wrapped.code, Int(code), file: file, line: line)
  XCTAssertEqual(wrapped.localizedDescription, "\(operation): \(native.localizedDescription)", file: file, line: line)
  let cause = wrapped.userInfo[NSUnderlyingErrorKey] as? NSError
  XCTAssertEqual(cause?.domain, NSPOSIXErrorDomain, file: file, line: line)
  XCTAssertEqual(cause?.code, Int(code), file: file, line: line)
  XCTAssertEqual(cause?.localizedDescription, native.localizedDescription, file: file, line: line)
}

func verifiedCheckout(path: String, branch: String, activityAt: Date) -> GitCheckout {
  GitCheckout(path: path, branch: branch, headChangedAt: activityAt.addingTimeInterval(-1), verifiedAt: activityAt.addingTimeInterval(1))
}

func makeTemporaryStore(now: @escaping @Sendable () -> Date) throws -> (LogbookStore, URL) {
  let directory = try makeTemporaryDirectory()
  return (
    LogbookStore(runtime: fixtureRuntime.replacingNow(now), databaseURL: directory.appendingPathComponent("logbook.sqlite3")), directory
  )
}

@discardableResult func registerWork(
  in store: LogbookStore, sessionID: String = "session-1", harness: String = "codex", theme: String = "Theme",
  repositoryPath: String = "/work/Repo", branch: String = "feature/work", summary: String = "Implement work", worktreePath: String? = nil,
  pullRequestURL: String? = nil, pullRequestState: PullRequestState? = nil, checkStatus: CheckStatus = .unknown
) throws -> WorkItem {
  try store.register(
    WorkRegistration(
      sessionID: sessionID, harness: harness, theme: theme, repositoryPath: repositoryPath, branch: branch, summary: summary,
      worktreePath: worktreePath, pullRequestURL: pullRequestURL, pullRequestState: pullRequestState, checkStatus: checkStatus))
}

struct FixtureGitOptions {
  var inherited = fixtureRuntime.environment
  var commitDate: String? = nil
  var timeout: TimeInterval = 10
  var maximumOutputBytes = 64 * 1_024
  var errorDomain = "LogbookTests.Git"
}

func captureFixtureGit(_ arguments: [String], directory: OwnedDirectory, options: FixtureGitOptions = FixtureGitOptions()) throws
  -> SubprocessOutput
{
  var environment = GitDiscoveryEnvironment.restricted(inherited: options.inherited)
  if let date = options.commitDate {
    environment["GIT_AUTHOR_DATE"] = date
    environment["GIT_COMMITTER_DATE"] = date
  }
  return try SubprocessCapture(runtime: fixtureRuntime).run(
    executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", "."] + arguments, timeout: options.timeout,
    maximumOutputBytes: options.maximumOutputBytes, workingDirectoryDescriptor: directory.descriptor, environment: environment,
    afterLaunch: nil)
}

@discardableResult func fixtureGit(_ arguments: [String], at directory: URL, options: FixtureGitOptions = FixtureGitOptions()) throws
  -> Data
{
  let owned = try OwnedDirectory.open(path: directory.path)
  let output = try captureFixtureGit(arguments, directory: owned, options: options)
  guard output.status == 0 else {
    throw NSError(
      domain: options.errorDomain, code: Int(output.status),
      userInfo: [NSLocalizedDescriptionKey: "\(arguments): \(String(decoding: output.standardError, as: UTF8.self))"])
  }
  return output.standardOutput
}

func runGit(_ arguments: [String], at directory: URL) throws { try fixtureGit(arguments, at: directory, options: FixtureGitOptions()) }

func initializeRepository(at url: URL, branch: String = "main") throws {
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  try runGit(["init", "-b", branch], at: url)
  try runGit(["config", "user.name", "Logbook Tests"], at: url)
  try runGit(["config", "user.email", "tests@logbook.local"], at: url)
  try Data("initial\n".utf8).write(to: url.appendingPathComponent("README.md"))
  try runGit(["add", "README.md"], at: url)
  try runGit(["commit", "-m", "Initial commit"], at: url)
}

// The lock protects all reads and writes of the stored values shared with worker callbacks.
final class LockedValues<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Value] = []
  func append(_ value: Value) { lock.withLock { stored.append(value) } }
  func removeAll() { lock.withLock { stored.removeAll() } }
  var values: [Value] { lock.withLock { stored } }
}

@discardableResult func runSQLite(databaseURL: URL, sql: String) throws -> String {
  let process = Process()
  let output = Pipe()
  let error = Pipe()
  let input = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  process.arguments = [databaseURL.path]
  process.standardInput = input
  process.standardOutput = output
  process.standardError = error
  try process.run()
  input.fileHandleForWriting.write(Data((sql + "\n").utf8))
  try input.fileHandleForWriting.close()
  process.waitUntilExit()
  if process.terminationStatus != 0 {
    let message = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "SQLite failed"
    throw NSError(domain: "LogbookTests.SQLite", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
  }
  return String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

/// A task that what runs inside it can cancel from outside, the way the app cancels a scan that has tasks of its own.
final class CancellableTask: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelCurrent: (@Sendable () -> Void)?

  func run<Value: Sendable>(_ operation: @escaping @Sendable () async -> Value) async -> Value {
    let task = lock.withLock {
      let task = Task.detached(operation: operation)
      cancelCurrent = { task.cancel() }
      return task
    }
    return await task.value
  }

  func cancel() { lock.withLock { cancelCurrent }?() }
}

@MainActor func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
  let waiting: @MainActor () async -> Bool = { condition() }
  try await waitUntil(file: file, line: line, waiting)
}

@MainActor func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: @MainActor () async -> Bool) async throws {
  let clock = ContinuousClock()
  let deadline = clock.now.advanced(by: .seconds(30))
  while await !condition() {
    if clock.now >= deadline {
      // The recorded failure carries the caller's line; the throw ends the test, so later waits do not each take their full limit.
      XCTFail("Timed out waiting for condition", file: file, line: line)
      throw SubprocessError.timedOut("condition")
    }
    try await Task.sleep(for: .milliseconds(20))
  }
}
