import Darwin
import Foundation
import XCTest

@testable import LogbookCore

// The lock protects callback query numbering and retained proof samples.
private final class CheckoutProofSamples: @unchecked Sendable {
  private let lock = NSLock()
  private var queries: [OwnedDirectory] = []
  private var heads: [[Int64]] = []

  func record(_ directory: OwnedDirectory) -> Int {
    lock.withLock {
      queries.append(directory)
      return queries.count
    }
  }

  func recordHead(_ information: stat) { lock.withLock { heads.append(Self.headIdentity(information)) } }
  var queryDirectories: [OwnedDirectory] { lock.withLock { queries } }
  var headSamples: [[Int64]] { lock.withLock { heads } }

  static func headIdentity(_ information: stat) -> [Int64] {
    [
      Int64(information.st_dev), Int64(information.st_ino), Int64(information.st_mtimespec.tv_sec), Int64(information.st_mtimespec.tv_nsec),
      Int64(information.st_ctimespec.tv_sec), Int64(information.st_ctimespec.tv_nsec),
    ]
  }
}

final class CheckoutWorkspaceIdentityTests: XCTestCase {
  func testHistoricalCheckoutUsesInjectedVerificationDate() throws {
    let root = try makeTemporaryDirectory(prefix: "CheckoutVerificationClock")
    let creation = try NativeDirectoryCreationIdentity(at: root)
    defer { do { try creation.remove(at: root) } catch { XCTFail("Clock fixture cleanup failed: \(error)") } }
    let repository = root.appendingPathComponent("repo")
    try initializeRepository(at: repository, branch: "feature/clock")
    let clock = TestDateProvider(Date(timeIntervalSince1970: 123))
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime.replacingNow(clock.callAsFunction))
    let capture = discovery.capture
    discovery.capture = { query in
      let result = try capture(query)
      clock.set(clock().addingTimeInterval(1_000))
      return result
    }
    for date in [Date(timeIntervalSince1970: 123), Date(timeIntervalSince1970: 456)] {
      clock.set(date)
      let checkout = try XCTUnwrap(
        discovery.activityCheckout(
          at: repository.path, inside: root.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      XCTAssertEqual(checkout.verifiedAt, date)
      XCTAssertEqual(checkout.branch, "feature/clock")
    }
  }

  func testCurrentCheckoutRejectsOnlySelectedRootReplacementAtLastQuery() throws { try verifySelectedRootReplacement(historical: false) }

  func testHistoricalCheckoutRejectsOnlySelectedRootReplacementAtLastQuery() throws { try verifySelectedRootReplacement(historical: true) }

  private func verifySelectedRootReplacement(historical: Bool) throws {
    let temporary = try makeTemporaryDirectory(prefix: "CheckoutWorkspaceIdentity")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let base = URL(fileURLWithPath: canonicalPath(temporary))
    let root = base.appendingPathComponent("workspace")
    let moved = base.appendingPathComponent("moved-workspace")
    let repository = root.appendingPathComponent("repo")
    let nested = repository.appendingPathComponent("nested")
    let working = nested.appendingPathComponent("working")
    let administration = repository.appendingPathComponent(".git")
    try initializeRepository(at: repository, branch: "feature/work")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    let selected = try OwnedDirectory.open(path: root.path)
    let checkout = try OwnedDirectory.open(path: repository.path)
    let admin = try OwnedDirectory.open(path: administration.path)
    let ancestors = try [nested, working].map { try OwnedDirectory.open(path: $0.path) }
    let head = try XCTUnwrap(admin.information(named: "HEAD"))
    let query: (_ arguments: [String]) throws -> Data = { arguments in
      let result = try captureFixtureGit(arguments, directory: checkout)
      XCTAssertEqual(result.status, 0)
      return result.standardOutput
    }
    let branch = try query(["symbolic-ref", "--quiet", "--short", "HEAD"])
    let commit = try query(["rev-parse", "HEAD"])
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    let control = try XCTUnwrap(
      historical
        ? discovery.activityCheckout(
          at: working.path, inside: root.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
        : discovery.checkout(
          at: working.path, inside: root.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(canonicalWorkspacePath(control.path), canonicalPath(repository))
    XCTAssertEqual(control.branch, "feature/work")
    if historical {
      XCTAssertNotNil(control.headChangedAt)
      XCTAssertNotNil(control.verifiedAt)
    }
    let samples = CheckoutProofSamples()
    let capture = discovery.capture
    discovery.capture = { request in
      let output = try capture(request)
      if samples.record(request.ownedDirectory) == (historical ? 5 : 2) {
        XCTAssertEqual(request.arguments, historical ? ["rev-parse", "--absolute-git-dir"] : ["symbolic-ref", "--quiet", "HEAD"])
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: moved.appendingPathComponent("repo"), to: repository)
      }
      return output
    }
    discovery.headInformation = { directory in
      XCTAssertTrue(directory.hasSameIdentity(as: admin))
      let information = try XCTUnwrap(directory.information(named: "HEAD"))
      samples.recordHead(information)
      return information
    }
    let result =
      try historical
      ? discovery.activityCheckout(
        at: working.path, inside: root.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      : discovery.checkout(
        at: working.path, inside: root.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertNil(result, "Changed selected-root identity must withhold an otherwise stable checkout")
    XCTAssertEqual(samples.queryDirectories.count, historical ? 5 : 2)
    XCTAssertTrue(samples.queryDirectories.allSatisfy { $0.hasSameIdentity(as: checkout) && $0.matchesCurrentPath })
    XCTAssertFalse(selected.matchesCurrentPath)
    XCTAssertFalse(selected.hasSameIdentity(as: try OwnedDirectory.open(path: root.path)))
    XCTAssertTrue(checkout.matchesCurrentPath)
    XCTAssertTrue(admin.matchesCurrentPath)
    XCTAssertTrue(ancestors.allSatisfy(\.matchesCurrentPath))
    XCTAssertTrue(checkout.hasSameIdentity(as: try OwnedDirectory.open(path: repository.path)))
    XCTAssertTrue(admin.hasSameIdentity(as: try OwnedDirectory.open(path: administration.path)))
    XCTAssertEqual(try query(["symbolic-ref", "--quiet", "--short", "HEAD"]), branch)
    XCTAssertEqual(try query(["rev-parse", "HEAD"]), commit)
    XCTAssertEqual(try query(["rev-parse", "--absolute-git-dir"]), Data("\(administration.path)\n".utf8))
    XCTAssertEqual(
      CheckoutProofSamples.headIdentity(try XCTUnwrap(admin.information(named: "HEAD"))), CheckoutProofSamples.headIdentity(head))
    XCTAssertEqual(samples.headSamples, historical ? Array(repeating: CheckoutProofSamples.headIdentity(head), count: 2) : [])
  }
}
