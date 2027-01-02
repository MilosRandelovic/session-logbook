import Foundation

@testable import LogbookCore

// Native fixture deadlines bound real child processes and SQLite waits; calendar decisions use a fixed date.
let fixtureRuntime = LogbookRuntime(
  now: { Date(timeIntervalSince1970: 2_000_000_000) }, monotonicNow: { ContinuousClock().now },
  wait: { Thread.sleep(forTimeInterval: max(0, Double($0)) / 1_000) }, sleep: { try await fixtureSleep($0) },
  environment: [
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
  ])

/// For what waits a moment before it reads or shows something. Such a moment is soon over, and what stays for a while stays.
let briefRuntime = LogbookRuntime(
  now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait,
  sleep: { if $0 < .seconds(1) { try await Task.sleep(for: .milliseconds(5)) } else { try await fixtureSleep($0) } },
  environment: fixtureRuntime.environment)

func fixtureSleep(_ duration: Duration) async throws {
  let (stream, continuation) = AsyncStream<Void>.makeStream()
  defer { continuation.finish() }
  for await _ in stream {}
  try Task.checkCancellation()
}

struct FixtureEmptyDiscovery: WorkDiscovering {
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: []) }
}

struct FixtureEmptyHarnessDiscovery: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

// The lock protects the native instant sampled by subprocess callbacks.
final class TestInstantProvider: @unchecked Sendable {
  private let lock = NSLock()
  private var instant: ContinuousClock.Instant
  init(_ instant: ContinuousClock.Instant) { self.instant = instant }
  func callAsFunction() -> ContinuousClock.Instant { lock.withLock { instant } }
  func set(_ instant: ContinuousClock.Instant) { lock.withLock { self.instant = instant } }
}

// The lock protects call records shared by the hosted task and its test; AsyncStream owns suspension/cancellation.
final class ControlledRefreshSleeper: @unchecked Sendable {
  private let lock = NSLock()
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation
  private var recordedDurations: [Duration] = []
  private var completed = 0
  var durations: [Duration] { lock.withLock { recordedDurations } }
  var completions: Int { lock.withLock { completed } }
  init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
  func sleep(_ duration: Duration) async throws {
    lock.withLock { recordedDurations.append(duration) }
    defer { lock.withLock { completed += 1 } }
    var iterator = stream.makeAsyncIterator()
    _ = await iterator.next()
    try Task.checkCancellation()
  }
  func resume() { continuation.yield(()) }
  func finish() { continuation.finish() }
}
