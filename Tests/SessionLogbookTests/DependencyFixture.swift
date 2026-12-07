import Foundation

@testable import LogbookCore

// Native fixture deadlines bound real child processes and SQLite waits; calendar decisions use a fixed date.
let fixtureRuntime = LogbookRuntime(
  now: { Date(timeIntervalSince1970: 2_000_000_000) }, monotonicNow: { ContinuousClock().now },
  wait: { Thread.sleep(forTimeInterval: max(0, Double($0)) / 1_000) }, sleep: { try await fixtureSleep($0, entered: {}) },
  environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"])

func fixtureSleep(
  _ duration: Duration, entered: @Sendable () -> Void,
  releaseObserved: (@Sendable (_ finish: @escaping @Sendable () -> Void) -> Void)? = nil
) async throws {
  let (stream, continuation) = AsyncStream<Void>.makeStream()
  defer { continuation.finish() }
  releaseObserved?({ continuation.finish() })
  entered()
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
