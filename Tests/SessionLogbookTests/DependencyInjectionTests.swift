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

// The lock protects completion and the test-only release callback shared with owned tasks.
private final class FixtureTaskObservation: @unchecked Sendable {
  private let lock = NSLock()
  private var complete = false
  private var finish: (@Sendable () -> Void)?
  var isComplete: Bool { lock.withLock { complete } }
  func completed() { lock.withLock { complete = true } }
  func setRelease(_ finish: @escaping @Sendable () -> Void) { lock.withLock { self.finish = finish } }
  func release() { lock.withLock { finish }?() }
}

@MainActor final class DependencyInjectionTests: XCTestCase {
  func testNativeInstantProviderRetainsAndReplacesSamples() {
    let first = ContinuousClock().now
    let provider = TestInstantProvider(first)
    XCTAssertEqual(provider(), first)
    let second = first.advanced(by: .seconds(1))
    provider.set(second)
    XCTAssertEqual(provider(), second)
  }

  func testControlledSleeperRecordsResumptionFinishAndCancellation() async throws {
    let sleeper = ControlledRefreshSleeper()
    try await controlledSleeper(sleeper) { sleeper in try await waitUntil { sleeper.durations.count == 1 } }
  }

  func testControlledSleeperSettlesOwnedWaiterBeforeReadinessErrorOrCancellationEscapes() async throws {
    for cancel in [false, true] {
      let sleeper = ControlledRefreshSleeper()
      let observation = FixtureTaskObservation()
      let owner = Task {
        defer { observation.completed() }
        try await controlledSleeper(sleeper) { sleeper in
          try await waitUntil { sleeper.durations.count == 1 }
          if cancel {
            withUnsafeCurrentTask { $0?.cancel() }
            try await waitUntil { false }
          }
          throw LogbookError.invalid("Injected readiness failure")
        }
      }
      await observeCompletion(observation, "Readiness-error owner must complete after settling its waiter") {
        sleeper.finish();
        owner.cancel()
      }
      let result = await owner.result
      owner.cancel()
      if case .failure(let error) = result {
        if cancel {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error.localizedDescription, "Injected readiness failure")
        }
      } else {
        XCTFail("Readiness failure must escape after cleanup")
      }
      XCTAssertEqual(sleeper.durations.count, 1)
      XCTAssertEqual(sleeper.completions, 1, "The owned waiter must complete before the readiness error escapes")
    }
  }

  private func controlledSleeper(
    _ sleeper: ControlledRefreshSleeper, beforeFirstSleep: @escaping @Sendable () async throws -> Void = {},
    ready: @MainActor (_ sleeper: ControlledRefreshSleeper) async throws -> Void
  ) async throws {
    let finishingSleeper = ControlledRefreshSleeper()
    var owned: [Task<Void, Error>] = []
    var observations: [FixtureTaskObservation] = []
    var pendingError: Error?
    do {
      XCTAssertTrue(sleeper.durations.isEmpty)
      XCTAssertEqual(sleeper.completions, 0)
      let firstObservation = FixtureTaskObservation()
      let first = Task {
        defer { firstObservation.completed() };
        try await beforeFirstSleep()
        try Task.checkCancellation()
        try await sleeper.sleep(.seconds(7))
      }
      owned.append(first)
      observations.append(firstObservation)
      try await ready(sleeper)
      guard sleeper.durations.count == 1 else { throw LogbookError.invalid("First sleeper must enter before resumption") }
      XCTAssertEqual(sleeper.completions, 0)
      let snapshot = sleeper.durations
      sleeper.resume()
      await observeCompletion(firstObservation, "Resumed first sleeper must complete") {
        sleeper.finish();
        first.cancel()
      }
      try await first.value
      XCTAssertEqual(sleeper.completions, 1)
      let secondObservation = FixtureTaskObservation()
      let second = Task {
        defer { secondObservation.completed() };
        try await sleeper.sleep(.milliseconds(4))
      }
      owned.append(second)
      observations.append(secondObservation)
      try await waitUntil { sleeper.durations.count == 2 }
      second.cancel()
      await observeCompletion(secondObservation, "Cancelled second sleeper must complete") { sleeper.finish() }
      do {
        try await second.value;
        XCTFail("Cancellation must escape")
      } catch is CancellationError {}
      XCTAssertEqual(snapshot, [.seconds(7)])
      XCTAssertEqual(sleeper.durations, [.seconds(7), .milliseconds(4)])
      XCTAssertEqual(sleeper.completions, 2)
      let finishObservation = FixtureTaskObservation()
      let finishing = Task {
        defer { finishObservation.completed() };
        try await finishingSleeper.sleep(.seconds(3))
      }
      owned.append(finishing)
      observations.append(finishObservation)
      try await waitUntil { finishingSleeper.durations.count == 1 }
      XCTAssertEqual(finishingSleeper.completions, 0)
      finishingSleeper.finish()
      await observeCompletion(finishObservation, "Explicit finish must release an uncancelled waiter") { finishing.cancel() }
      XCTAssertEqual(finishingSleeper.completions, 1, "Explicit finish must release an uncancelled waiter")
      try await finishing.value
      let cancelledObservation = FixtureTaskObservation()
      let alreadyCancelled = Task {
        defer { cancelledObservation.completed() }
        withUnsafeCurrentTask { $0?.cancel() };
        try await sleeper.sleep(.seconds(5))
      }
      owned.append(alreadyCancelled)
      observations.append(cancelledObservation)
      await observeCompletion(cancelledObservation, "Pre-entry cancelled sleeper must complete") { sleeper.finish() }
      do {
        try await alreadyCancelled.value;
        XCTFail("Pre-entry cancellation must escape")
      } catch is CancellationError {}
      XCTAssertEqual(sleeper.completions, 3)
    } catch { pendingError = error }
    sleeper.finish()
    finishingSleeper.finish()
    for task in owned { task.cancel() }
    for (index, task) in owned.enumerated() {
      await observeCompletion(observations[index], "Sleeper cleanup must complete owned task \(index)") {
        sleeper.finish();
        finishingSleeper.finish();
        task.cancel()
      }
      _ = await task.result
    }
    XCTAssertEqual(sleeper.completions, sleeper.durations.count)
    XCTAssertEqual(finishingSleeper.completions, finishingSleeper.durations.count)
    if let pendingError { throw pendingError }
  }

  func testClockDoublesRecordAndAdvanceOnlyWhenRequested() {
    let first = Date(timeIntervalSince1970: 123)
    let second = first.addingTimeInterval(77)
    let date = TestDateProvider(first)
    let read = date.callAsFunction
    XCTAssertEqual(read(), first)
    date.set(second)
    XCTAssertEqual(read(), second)
    let origin = ContinuousClock().now
    let probe = RuntimeProbe(instant: origin)
    XCTAssertTrue(probe.recordedWaits.isEmpty)
    XCTAssertEqual(probe.readCount, 0)
    XCTAssertEqual(probe.now(), origin)
    XCTAssertEqual(probe.readCount, 1)
    probe.wait(13)
    let snapshot = probe.recordedWaits
    probe.wait(21)
    XCTAssertEqual(snapshot, [13])
    XCTAssertEqual(probe.recordedWaits, [13, 21])
    XCTAssertEqual(probe.now(), origin)
    probe.advance(by: .seconds(6))
    XCTAssertEqual(probe.now(), origin.advanced(by: .seconds(6)))
    XCTAssertEqual(probe.readCount, 3)
    probe.markReads()
    XCTAssertEqual(probe.readsSinceMark, 0)
    _ = probe.now()
    XCTAssertEqual(probe.readsSinceMark, 1)
  }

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

  @discardableResult private func observeCompletion(
    _ observation: FixtureTaskObservation, _ message: String, timeout: Duration = .seconds(3), file: StaticString = #filePath,
    line: UInt = #line,
    recordFailure: @escaping @MainActor (_ message: String, _ file: StaticString, _ line: UInt) -> Void = {
      XCTFail($0, file: $1, line: $2)
    }, release: @escaping @MainActor () -> Void
  ) async -> Bool {
    // A separate observer keeps cleanup's native bound usable even when its owner is cancelled.
    let observer = Task { @MainActor in
      try await waitUntil(timeout: timeout, file: file, line: line, recordFailure: recordFailure) { observation.isComplete }
    }
    _ = await observer.result
    let complete = observation.isComplete
    if !complete {
      recordFailure(message, file, line)
      release()
    }
    return complete
  }

  func testCompletionObservationAlreadyCompleteDoesNotRelease() async {
    let observation = FixtureTaskObservation()
    observation.completed()
    var diagnostics: [String] = []
    var released = false
    let complete = await observeCompletion(observation, "Already complete", recordFailure: { message, _, _ in diagnostics.append(message) })
    { released = true }
    XCTAssertTrue(complete)
    XCTAssertFalse(released)
    XCTAssertTrue(diagnostics.isEmpty)
  }

  func testCompletionObservationBoundsHeldWorkReportsAndReleasesDespiteOwnerCancellation() async {
    let sleeper = ControlledRefreshSleeper()
    let observation = FixtureTaskObservation()
    let entered = expectation(description: "Held worker entered")
    let finished = expectation(description: "Held worker joined after observer release")
    let observed = expectation(description: "Observer returns at its own bound")
    let worker = Task {
      defer {
        observation.completed();
        finished.fulfill()
      }
      entered.fulfill()
      try await sleeper.sleep(.seconds(7))
    }
    await fulfillment(of: [entered], timeout: 3)
    var diagnostics: [String] = []
    var released = false
    let owner = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      let complete = await observeCompletion(
        observation, "Held self-test worker must finish", timeout: .milliseconds(40),
        recordFailure: { message, _, _ in diagnostics.append(message) }
      ) {
        released = true
        sleeper.finish()
      }
      observed.fulfill()
      return complete
    }
    // XCTest's physical bound and emergency release do not depend on the observer under test.
    await fulfillment(of: [observed, finished], timeout: 3)
    XCTAssertTrue(released, "The observer must release held work at its bound")
    XCTAssertEqual(diagnostics, ["Timed out waiting for condition", "Held self-test worker must finish"])
    sleeper.finish()
    worker.cancel()
    owner.cancel()
    let complete = await owner.value
    _ = await worker.result
    XCTAssertFalse(complete, "The observer must report that work missed its bound")
    XCTAssertTrue(observation.isComplete)
    XCTAssertEqual(sleeper.completions, 1)
  }

  func testFixtureTaskObservationForwardsReleaseCallback() {
    let observation = FixtureTaskObservation()
    let released = FixtureTaskObservation()
    observation.setRelease { released.completed() }
    XCTAssertFalse(released.isComplete)
    observation.release()
    XCTAssertTrue(released.isComplete)
    XCTAssertFalse(observation.isComplete)
  }

  func testFixtureSleepReleaseObservedFinishesUncancelledWaiter() async {
    let entered = expectation(description: "Releasable fixture sleeper entered")
    let finished = expectation(description: "Release finishes uncancelled fixture sleeper")
    let observation = FixtureTaskObservation()
    let worker = Task.detached {
      defer {
        observation.completed();
        finished.fulfill()
      }
      do {
        try await fixtureSleep(.seconds(7), entered: { entered.fulfill() }, releaseObserved: observation.setRelease)
        return !Task.isCancelled
      } catch { return false }
    }
    await fulfillment(of: [entered], timeout: 3)
    XCTAssertFalse(observation.isComplete)
    observation.release()
    await fulfillment(of: [finished], timeout: 3)
    worker.cancel()
    let finishedWithoutCancellation = await worker.value
    XCTAssertTrue(finishedWithoutCancellation, "Explicit release must finish fixtureSleep without cancellation")
    XCTAssertTrue(observation.isComplete)
  }

  func testControlledSleeperRefusesReadinessBeforeFirstEntry() async {
    let sleeper = ControlledRefreshSleeper()
    let (entry, continuation) = AsyncStream<Void>.makeStream()
    defer { continuation.finish() }
    let finished = expectation(description: "Early readiness is refused and owned task joined")
    let owner = Task {
      defer { finished.fulfill() }
      do {
        try await controlledSleeper(sleeper, beforeFirstSleep: { for await _ in entry {} }) { sleeper in
          XCTAssertTrue(sleeper.durations.isEmpty, "Entry gate must hold the first sleeper")
        }
        return nil as String?
      } catch { return error.localizedDescription }
    }
    await fulfillment(of: [finished], timeout: 3)
    continuation.finish()
    sleeper.finish()
    owner.cancel()
    let error = await owner.value
    XCTAssertEqual(error, "First sleeper must enter before resumption")
    XCTAssertTrue(sleeper.durations.isEmpty)
    XCTAssertEqual(sleeper.completions, 0)
  }

  func testFixtureSleepCancelsBeforeAndAfterEntryWithoutReturningEarly() async throws {
    for cancelBeforeEntry in [true, false] {
      let entered = expectation(description: "sleeper entered")
      let observation = FixtureTaskObservation()
      let task = Task.detached {
        defer { observation.completed() }
        if cancelBeforeEntry { withUnsafeCurrentTask { $0?.cancel() } }
        do {
          try await fixtureSleep(.seconds(2), entered: { entered.fulfill() }, releaseObserved: observation.setRelease)
          return false
        } catch is CancellationError { return true } catch { return false }
      }
      await fulfillment(of: [entered], timeout: 3)
      if !cancelBeforeEntry {
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(observation.isComplete, "Uncancelled fixture sleeper must stay suspended after entry")
        task.cancel()
      }
      await observeCompletion(observation, "Fixture sleeper cancellation must complete") {
        observation.release();
        task.cancel()
      }
      let cancelled = await task.value
      XCTAssertTrue(cancelled, "Fixture sleeper must throw typed CancellationError")
    }
  }

  func testConnectionGateIsUnarmedUntilArmedAndOnlyEntersOnce() async {
    let probe = RuntimeProbe(instant: ContinuousClock().now)
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: probe.now, wait: probe.wait, sleep: fixtureRuntime.sleep, environment: [:])
    let gate = StoreConnectionGate(runtime: runtime, cancelOnRelease: false)
    for phase in 0..<3 {
      if phase > 0 { gate.arm() }
      if phase == 1 { gate.resume.signal() }
      let observation = FixtureTaskObservation()
      let worker = Task.detached {
        defer { observation.completed() };
        gate.pauseIfArmed()
      }
      await observeCompletion(observation, "Gate admission/one-shot phase \(phase) must complete") {
        gate.resume.signal();
        worker.cancel()
      }
      await worker.value
      XCTAssertEqual(gate.didEnter, phase > 0)
      XCTAssertFalse(gate.wasCancelled)
      XCTAssertEqual(probe.readCount, phase > 0 ? 1 : 0, "Only armed first admission may wait")
    }
  }

  func testConnectionGateCancellationModesAndHeldObservation() async throws {
    for cancelOnRelease in [false, true] {
      let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: cancelOnRelease)
      gate.arm()
      gate.resume.signal()
      let observation = FixtureTaskObservation()
      let worker = Task.detached {
        defer { observation.completed() }
        gate.pauseIfArmed()
        return Task.isCancelled
      }
      await observeCompletion(observation, "Released gate cancellation mode must complete") {
        gate.resume.signal();
        worker.cancel()
      }
      let cancelled = await worker.value
      XCTAssertEqual(cancelled, cancelOnRelease)
      XCTAssertEqual(gate.wasCancelled, cancelOnRelease)
    }
    let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
    gate.arm()
    let observation = FixtureTaskObservation()
    let worker = Task.detached {
      defer { observation.completed() };
      gate.pauseIfArmed()
    }
    var pendingError: Error?
    do {
      try await waitUntil { gate.didEnter }
      XCTAssertTrue(gate.didEnter, "Held cancellation gate must enter")
      worker.cancel()
      try await waitUntil { gate.wasCancelled }
      XCTAssertTrue(gate.wasCancelled, "Held gate must observe cancellation before release")
    } catch { pendingError = error }
    gate.resume.signal()
    worker.cancel()
    await observeCompletion(observation, "Held cancellation gate must complete after explicit release") { gate.resume.signal() }
    await worker.value
    XCTAssertTrue(gate.wasCancelled)
    if let pendingError { throw pendingError }
  }

  func testConnectionGateTimeoutUsesInjectedClock() async throws {
    let probe = RuntimeProbe(instant: ContinuousClock().now)
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: probe.now, wait: probe.wait, sleep: fixtureRuntime.sleep, environment: [:])
    let gate = StoreConnectionGate(runtime: runtime, cancelOnRelease: false)
    gate.arm()
    let observation = FixtureTaskObservation()
    let worker = Task.detached {
      defer { observation.completed() };
      gate.pauseIfArmed()
    }
    var pendingError: Error?
    do {
      try await waitUntil { probe.readCount > 3 || observation.isComplete }
      XCTAssertGreaterThan(probe.readCount, 3, "Virtual gate must make progress while held before expiry")
      XCTAssertFalse(observation.isComplete, "Virtual gate must remain held before its injected deadline")
      probe.advance(by: .seconds(6))
      await observeCompletion(observation, "Virtual gate must complete at injected expiry") {
        gate.resume.signal();
        worker.cancel()
      }
    } catch { pendingError = error }
    gate.resume.signal()
    await observeCompletion(observation, "Virtual gate cleanup must complete after explicit release") {
      worker.cancel();
      gate.resume.signal()
    }
    await worker.value
    XCTAssertTrue(gate.didEnter)
    XCTAssertFalse(gate.wasCancelled)
    if let pendingError { throw pendingError }
  }
}
