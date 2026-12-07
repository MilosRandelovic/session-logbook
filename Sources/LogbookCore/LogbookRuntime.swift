import Foundation

public struct LogbookRuntime: Sendable {
  public let now: @Sendable () -> Date
  public let monotonicNow: @Sendable () -> ContinuousClock.Instant
  public let wait: @Sendable (_ milliseconds: Int32) -> Void
  public let sleep: @Sendable (_ duration: Duration) async throws -> Void
  public let environment: [String: String]

  public init(
    now: @escaping @Sendable () -> Date, monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant,
    wait: @escaping @Sendable (_ milliseconds: Int32) -> Void, sleep: @escaping @Sendable (_ duration: Duration) async throws -> Void,
    environment: [String: String]
  ) {
    self.now = now
    self.monotonicNow = monotonicNow
    self.wait = wait
    self.sleep = sleep
    self.environment = environment
  }

  public func replacingNow(_ now: @escaping @Sendable () -> Date) -> Self {
    Self(now: now, monotonicNow: monotonicNow, wait: wait, sleep: sleep, environment: environment)
  }
}
