import Foundation
import XCTest
import os

@testable import LogbookCore

final class DescriptorProcessReaperTests: XCTestCase {
  // The lock protects the call count shared by the reaper's wait callback and the test.
  private final class WaitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let interruptedCalls: Int

    init(interruptedCalls: Int) { self.interruptedCalls = interruptedCalls }

    var count: Int { lock.withLock { calls } }

    func wait(pid: pid_t, flags: Int32) -> ChildWaitResult {
      let call = lock.withLock {
        calls += 1
        return calls
      }
      return call <= interruptedCalls ? .interrupted : DescriptorProcessOptions.nativeWait(pid: pid, flags: flags)
    }
  }

  private func launch(_ executable: String, _ arguments: [String] = [], options: DescriptorProcessOptions) throws -> DescriptorProcess {
    try DescriptorProcess(
      executable: URL(fileURLWithPath: executable), arguments: arguments, output: Pipe(), error: Pipe(), environment: [:], options: options)
  }

  // The lock protects the recorded calls shared by the reaper's callbacks and the test.
  private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var waitResults: [Int32]
    private var waitCalls = 0
    private var recordedSleeps: [TimeInterval] = []

    /// Results the blocking wait returns before it ends the child and falls through to the native wait.
    init(waitResults: [Int32] = []) { self.waitResults = waitResults }

    var waits: Int { lock.withLock { waitCalls } }
    var sleeps: [TimeInterval] { lock.withLock { recordedSleeps } }

    /// The child outlives every injected result and every look before them, however late the reaper runs: it is killed only
    /// here, just before the native wait.
    func waitUntilReapable(pid: pid_t) -> Int32 {
      let injected: Int32? = lock.withLock {
        waitCalls += 1
        return waitResults.isEmpty ? nil : waitResults.removeFirst()
      }
      if let injected { return injected }
      _ = Darwin.kill(pid, SIGKILL)
      return DescriptorProcessOptions.nativeWaitUntilReapable(pid: pid)
    }

    func sleep(_ interval: TimeInterval) { lock.withLock { recordedSleeps.append(interval) } }
  }

  private func options(_ counter: WaitCounter, _ recorder: Recorder) -> DescriptorProcessOptions {
    var options = DescriptorProcessOptions()
    options.waitForChild = counter.wait
    options.waitUntilReapable = recorder.waitUntilReapable
    options.reapRetrySleep = recorder.sleep
    options.reapRetryInterval = 0.2
    return options
  }

  private func launchLongLived(_ options: DescriptorProcessOptions) throws -> DescriptorProcess {
    try launch("/bin/sleep", ["300"], options: options)
  }

  func testChildIsReapedAfterOneBlockingWaitAndTwoLooks() throws {
    let counter = WaitCounter(interruptedCalls: 0)
    let recorder = Recorder()
    let process = try launchLongLived(options(counter, recorder))
    defer { process.kill() }
    XCTAssertEqual(process.wait(timeout: .now() + 20), .success)
    XCTAssertNoThrow(try process.terminationStatus())
    XCTAssertEqual(recorder.waits, 1, "The reaper waits in the kernel once, not on a timer")
    XCTAssertEqual(counter.count, 2, "One look at launch and one when the child can be reaped")
    XCTAssertEqual(recorder.sleeps, [])
  }

  func testRunningChildIsLookedAtOnceByTheDefaultBlockingWait() throws {
    let counter = WaitCounter(interruptedCalls: 0)
    var options = DescriptorProcessOptions()
    options.waitForChild = counter.wait
    let process = try launchLongLived(options)
    defer { process.kill() }
    let deadline = Date().addingTimeInterval(10)
    while counter.count < 1, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    // A default wait that returned without blocking would have the reaper look again every retry interval.
    Thread.sleep(forTimeInterval: 0.5)
    XCTAssertEqual(counter.count, 1, "The reaper looked again at a running child")
    process.kill()
    XCTAssertEqual(process.wait(timeout: .now() + 10), .success)
    XCTAssertEqual(counter.count, 2, "The reaper looks a second time only once the child can be reaped")
  }

  func testInterruptedBlockingWaitIsRepeatedWithoutAnotherLook() throws {
    let counter = WaitCounter(interruptedCalls: 0)
    let recorder = Recorder(waitResults: [EINTR, EINTR])
    let process = try launchLongLived(options(counter, recorder))
    defer { process.kill() }
    XCTAssertEqual(process.wait(timeout: .now() + 20), .success)
    XCTAssertEqual(recorder.waits, 3)
    XCTAssertEqual(counter.count, 2)
    XCTAssertEqual(recorder.sleeps, [])
  }

  func testFailedBlockingWaitIsRetriedAfterALookAndTheRetryInterval() throws {
    let counter = WaitCounter(interruptedCalls: 0)
    let recorder = Recorder(waitResults: [EINVAL, EINVAL])
    let process = try launchLongLived(options(counter, recorder))
    defer { process.kill() }
    XCTAssertEqual(process.wait(timeout: .now() + 20), .success)
    XCTAssertEqual(recorder.waits, 3)
    XCTAssertEqual(
      recorder.sleeps, [0.2, 0.2], "After each failed wait the reaper looks once, then sleeps one retry interval before it waits again")
    XCTAssertEqual(counter.count, 4)
  }

  func testBlockingWaitThatFindsNoChildEndsOwnershipWithoutSpinning() throws {
    // The first look reports the child running without touching it. The look after the failed wait ends the real child, reaps
    // it and then reports it gone, as a wait on a child someone else reaped would.
    let looks = OSAllocatedUnfairLock(initialState: 0)
    let recorder = Recorder(waitResults: [ECHILD])
    var options = options(WaitCounter(interruptedCalls: 0), recorder)
    options.waitForChild = { pid, _ in
      let look = looks.withLock { count in
        count += 1
        return count
      }
      guard look > 1 else { return .running }
      _ = Darwin.kill(pid, SIGKILL)
      _ = DescriptorProcessOptions.nativeWait(pid: pid, flags: 0)
      return .failed(ECHILD)
    }
    let process = try launchLongLived(options)
    XCTAssertEqual(process.wait(timeout: .now() + 20), .success)
    XCTAssertThrowsError(try process.terminationStatus()) { error in
      let failure = error as NSError
      let causes = [failure] + ((failure.userInfo[NSUnderlyingErrorKey] as? NSError).map { [$0] } ?? [])
      XCTAssertTrue(causes.contains { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ECHILD) }, "\(failure)")
    }
    XCTAssertEqual(looks.withLock { $0 }, 2)
    XCTAssertEqual(recorder.waits, 1)
    XCTAssertEqual(recorder.sleeps, [], "The look that ends ownership follows the failed wait at once")
  }

  func testLookThatFailsAfterExitIsRepeatedAfterEachRetryInterval() throws {
    // The look at launch, the look after the child exits and one more all come back interrupted.
    let counter = WaitCounter(interruptedCalls: 3)
    let recorder = Recorder()
    let process = try launchLongLived(options(counter, recorder))
    defer { process.kill() }
    XCTAssertEqual(process.wait(timeout: .now() + 20), .success)
    XCTAssertEqual(counter.count, 4)
    XCTAssertEqual(recorder.waits, 1)
    XCTAssertEqual(recorder.sleeps, [0.2, 0.2])
  }

  func testTheLeaderOfAGroupKeepsItsNumberUntilTheGroupIsStopped() throws {
    let counter = WaitCounter(interruptedCalls: 0)
    let recorder = Recorder()
    // The lock protects how many looks there had been at each signal, shared by the signal callback and the test.
    let looks = OSAllocatedUnfairLock(initialState: [Int32: Int]())
    var options = DescriptorProcessOptions()
    options.waitForChild = counter.wait
    options.reapRetrySleep = { interval in
      recorder.sleep(interval)
      Thread.sleep(forTimeInterval: 0.01)
    }
    options.sendSignal = { pid, signal in
      // Something in the group goes on until the reaper has found the ended leader and left it alone.
      guard signal != 0 else { return recorder.sleeps.isEmpty ? 0 : ESRCH }
      looks.withLock { $0[signal] = counter.count }
      return Darwin.kill(pid, signal) == 0 ? 0 : errno
    }
    let process = try DescriptorProcess(
      executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["300"], output: Pipe(), error: Pipe(), environment: [:], isGroup: true,
      options: options)
    defer { process.kill() }
    let deadline = Date().addingTimeInterval(10)
    while counter.count < 1, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    process.stopGroup(grace: 5) { ContinuousClock().now }
    XCTAssertEqual(looks.withLock { $0 }, [SIGTERM: 1, SIGKILL: 1], "A reaped leader’s number can belong to another group")
    XCTAssertEqual(process.wait(timeout: .now() + 10), .success)
    XCTAssertEqual(try process.terminationStatus(), SIGTERM)
  }

  func testDefaultRetryIsTenMillisecondsOfRealSleep() {
    // Callers bound how long they wait for a reap, so the retry after a failed look must come soon, and it must not spin.
    let options = DescriptorProcessOptions()
    XCTAssertEqual(options.reapRetryInterval, 0.01)
    let started = ContinuousClock().now
    options.reapRetrySleep(0.05)
    XCTAssertGreaterThanOrEqual(ContinuousClock().now - started, .milliseconds(50))
  }
}
