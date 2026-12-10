import Darwin
import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

// The lock owns the virtual instant, wait records and read count shared by injected callbacks.
private final class RuntimeProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var instant: ContinuousClock.Instant
  private var waits: [Int32] = []
  private var reads = 0
  private var markedReadCount = 0
  init(instant: ContinuousClock.Instant) { self.instant = instant }
  func now() -> ContinuousClock.Instant {
    lock.withLock {
      reads += 1;
      return instant
    }
  }
  func wait(_ milliseconds: Int32) { lock.withLock { waits.append(milliseconds) } }
  func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
  var recordedWaits: [Int32] { lock.withLock { waits } }
  var readCount: Int { lock.withLock { reads } }
  func markReads() { lock.withLock { markedReadCount = reads } }
  var readsSinceMark: Int { lock.withLock { reads - markedReadCount } }
}

@MainActor final class DependencyInjectionTests: XCTestCase {
  func testReplacingWallClockPreservesEveryOtherDependency() async throws {
    let instant = ContinuousClock().now
    let probe = RuntimeProbe(instant: instant)
    let (durations, continuation) = AsyncStream<Duration>.makeStream()
    defer { continuation.finish() }
    let original = LogbookRuntime(
      now: { Date(timeIntervalSince1970: 10) }, monotonicNow: probe.now, wait: probe.wait, sleep: { continuation.yield($0) },
      environment: ["fixture": "only"])
    let changed = original.replacingNow { Date(timeIntervalSince1970: 20) }
    XCTAssertEqual(original.now(), Date(timeIntervalSince1970: 10))
    XCTAssertEqual(changed.now(), Date(timeIntervalSince1970: 20))
    XCTAssertEqual(changed.monotonicNow(), instant)
    XCTAssertEqual(probe.readCount, 1)
    changed.wait(19)
    XCTAssertEqual(probe.recordedWaits, [19])
    try await changed.sleep(.milliseconds(43))
    continuation.finish()
    var iterator = durations.makeAsyncIterator()
    let duration = await iterator.next()
    XCTAssertEqual(duration, .milliseconds(43))
    XCTAssertEqual(changed.environment, ["fixture": "only"])
  }

  func testSubprocessReaderGraceMeasuresInjectedClockAfterChildJoin() throws {
    let probe = RuntimeProbe(instant: ContinuousClock().now)
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: probe.now, wait: probe.wait, sleep: fixtureRuntime.sleep,
      environment: fixtureRuntime.environment)
    let readerEntered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    var capture = SubprocessCapture(runtime: runtime)
    capture.readPipe = { descriptor, buffer, count in
      let result = Darwin.read(descriptor, buffer, count)
      if result > 0 {
        readerEntered.signal()
        _ = release.wait(timeout: .now() + 5)
      }
      return result
    }
    capture.readerWait = { _ in
      XCTAssertEqual(readerEntered.wait(timeout: .now() + 3), .success)
      probe.advance(by: .seconds(3))
      probe.markReads()
    }
    capture.beforeExpiredReaderJoin = {
      XCTAssertGreaterThan(probe.readsSinceMark, 0, "Reader grace must consult the injected clock, not DispatchTime")
      release.signal()
    }
    XCTAssertThrowsError(try capture.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["held"], timeout: 10)) { error in
      guard case SubprocessError.pipeRead = error else { return XCTFail("Expected expired reader grace, got \(error)") }
    }
  }

  func testModelRefreshWaitUsesInjectedSleeperAndPropagatesCancellation() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (durations, continuation) = AsyncStream<Duration>.makeStream()
    defer { continuation.finish() }
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait,
      sleep: { duration in
        continuation.yield(duration);
        throw CancellationError()
      }, environment: [:])
    let model = LogbookModel(
      runtime: runtime, store: store, discovery: FixtureEmptyDiscovery(), harnessActivityDiscovery: FixtureEmptyHarnessDiscovery())
    do {
      try await model.waitForRefresh();
      XCTFail("Sleeper cancellation must be forwarded")
    } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    continuation.finish()
    var iterator = durations.makeAsyncIterator()
    let duration = await iterator.next()
    XCTAssertEqual(duration, .seconds(2))
  }
}
