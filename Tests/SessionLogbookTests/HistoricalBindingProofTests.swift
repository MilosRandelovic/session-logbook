import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class HistoricalBindingProofTests: XCTestCase {
  func testOversizedHEADRefusesBeforeOpeningOwnedFile() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let opens = NativeHEADControlCount()
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    discovery.headInformation = { directory in
      try Data(repeating: 0x61, count: 16 * 1_024 + 1).write(to: directory.url.appendingPathComponent("HEAD"))
      return try directory.information(named: "HEAD")
    }
    discovery.openedHeadInformation = { descriptor, information in
      opens.increment()
      return Darwin.fstat(descriptor, information)
    }
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(opens.value, 0, "Refusal-only bound must precede the opened-file inspection")
  }

  func testRepeatedStaleReportedHEADIdentityCannotMatchActualOpenedInode() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    // Synthetic reported identity; bytes and opened fstat remain native.
    discovery.headInformation = { directory in
      var information = try XCTUnwrap(directory.information(named: "HEAD"))
      information.st_ino ^= 1
      return information
    }
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
  }

  func testHEADTruncationAndGrowthAfterFstatRefuseBeforeRepeatedBranchQuery() throws {
    for grow in [false, true] {
      let fixture = try UnicodeGitFixture()
      defer { fixture.remove() }
      XCTAssertNotNil(
        try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
          at: fixture.repository.path, inside: fixture.workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      let queries = NativeHEADControlCount()
      var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
      let nativeCapture = discovery.capture
      discovery.capture = { query in
        if query.arguments.first == "symbolic-ref" { queries.increment() }
        return try nativeCapture(query)
      }
      discovery.openedHeadInformation = { descriptor, information in
        let result = Darwin.fstat(descriptor, information)
        XCTAssertEqual(result, 0, "The real opened HEAD must be sampled before the native file changes")
        let bytes = grow ? Data("ref: refs/heads/main\nextra".utf8) : Data("ref:".utf8)
        do { try bytes.write(to: fixture.repository.appendingPathComponent(".git/HEAD")) } catch { XCTFail("\(error)") }
        return result
      }
      XCTAssertNil(
        try discovery.activityCheckout(
          at: fixture.repository.path, inside: fixture.workspace.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      XCTAssertEqual(queries.value, 1, "Changed bounded-read length must refuse before another branch query")
    }
  }

  func testChangedHEADBytesWithFixedReportedMetadataAndUnchangedFinalBranchAreWithheld() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let samples = NativeHEADControlCount()
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    // Only date fields are synthetic; both samples read the actual owned file.
    discovery.headInformation = { directory in
      samples.increment()
      if samples.value == 1 { try Data("ref: refs/heads/main\r".utf8).write(to: directory.url.appendingPathComponent("HEAD")) }
      return try fixedMetadata(directory.information(named: "HEAD"), seconds: 100)
    }
    let nativeCapture = discovery.capture
    let queries = NativeHEADControlCount()
    discovery.capture = { query in
      if query.arguments.first == "symbolic-ref" {
        queries.increment()
        if queries.value == 2 { try Data("ref: refs/heads/main\n".utf8).write(to: fixture.repository.appendingPathComponent(".git/HEAD")) }
      }
      return try nativeCapture(query)
    }
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(samples.value, 2)
    XCTAssertEqual(try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "HEAD"], at: fixture.repository), Data("refs/heads/main\n".utf8))
  }

  func testChangedMarkerWithUnchangedAdministrationHEADAndBranchIsWithheld() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let marker = fixture.repository.appendingPathComponent(".git")
    let administration = fixture.directory.appendingPathComponent("administration")
    try FileManager.default.moveItem(at: marker, to: administration)
    let markerBytes = Data("gitdir: \(administration.path)\n".utf8)
    try markerBytes.write(to: marker)
    XCTAssertNotNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let original = try Data(contentsOf: administration.appendingPathComponent("HEAD"))
    let queries = NativeHEADControlCount()
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    let nativeCapture = discovery.capture
    discovery.capture = { query in
      if query.arguments.first == "symbolic-ref" {
        queries.increment()
        if queries.value == 2 {
          try FileManager.default.moveItem(at: marker, to: fixture.repository.appendingPathComponent("old-marker"))
          try markerBytes.write(to: marker)
        }
      }
      return try nativeCapture(query)
    }
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(try Data(contentsOf: administration.appendingPathComponent("HEAD")), original)
    XCTAssertEqual(try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "HEAD"], at: fixture.repository), Data("refs/heads/main\n".utf8))
  }

  func testOpenedHEADInformationPreservesExactNativeFstatFailureBesideSuccess() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let control = try XCTUnwrap(
      GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(control.branch, "main")
    XCTAssertEqual(control.path, URL(fileURLWithPath: fixture.repository.path).standardizedFileURL.path)
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    discovery.openedHeadInformation = { descriptor, _ in
      var native = stat()
      XCTAssertEqual(Darwin.fstat(descriptor, &native), 0, "Fault boundary must receive the real open HEAD descriptor")
      XCTAssertEqual(native.st_mode & S_IFMT, S_IFREG)
      errno = EIO
      return -1
    }
    XCTAssertThrowsError(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    ) { assertNativePOSIXRefusal($0, code: EIO, operation: "Inspect opened Git HEAD") }
  }

  func testPreScanRegularMarkerRetargetCannotReuseOlderHEADForTranscript() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    let marker = fixture.repository.appendingPathComponent(".git")
    let first = fixture.directory.appendingPathComponent("administration-first")
    let second = fixture.directory.appendingPathComponent("administration-second")
    try FileManager.default.moveItem(at: marker, to: first)
    try FileManager.default.copyItem(at: first, to: second)
    let secondHead = try Data(contentsOf: second.appendingPathComponent("HEAD"))
    try Data("gitdir: \(first.path)\n".utf8).write(to: marker)
    let codex = fixture.directory.appendingPathComponent("codex")
    let claude = fixture.directory.appendingPathComponent("claude")
    for root in [codex, claude] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
    let transcript = codex.appendingPathComponent("old-activity.jsonl")
    let metadata: [String: Any] = ["type": "session_meta", "payload": ["id": "owner", "cwd": fixture.repository.path]]
    try JSONSerialization.data(withJSONObject: metadata).write(to: transcript)
    let activity = Date(timeIntervalSince1970: 200)
    try FileManager.default.setAttributes([.modificationDate: activity], ofItemAtPath: transcript.path)
    var discovery = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    discovery.checkoutDiscovery.headInformation = { try fixedMetadata($0.information(named: "HEAD"), seconds: 100) }
    discovery.checkoutDiscovery.markerInformation = { directory in
      let content = try Data(contentsOf: directory.url.appendingPathComponent(".git"))
      return try fixedMetadata(directory.information(named: ".git"), seconds: content == Data("gitdir: \(first.path)\n".utf8) ? 100 : 300)
    }
    let (store, storeDirectory) = try makeTemporaryStore(now: { Date(timeIntervalSince1970: 50) })
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let workspace = try store.addWorkspace(path: fixture.workspace.path)
    let owner = try registerWork(in: store, sessionID: "owner", repositoryPath: fixture.repository.path, branch: "main")
    let valid = discovery.scan(in: [workspace], since: .distantPast)
    XCTAssertEqual(
      valid.items.map(\.sessionID), ["owner"], "Direct old binding must pass with native Git and owned HEAD bytes: \(valid.diagnostics)")
    XCTAssertEqual(valid.items.first?.verifiedCheckout?.headChangedAt, Date(timeIntervalSince1970: 100))
    XCTAssertEqual(
      ActivityReconciler().merge(
        items: [owner], discoveries: [], harnessActivity: valid.items, workspaces: [workspace], evaluatedAt: fixture.evaluatedAt
      ).first?.observedActivityAt, activity)
    try Data("gitdir: \(second.path)\n".utf8).write(to: marker)
    let changed = discovery.scan(in: [workspace], since: .distantPast)
    XCTAssertTrue(changed.items.isEmpty, "A completed pre-scan marker change must not credit the older transcript")
    XCTAssertEqual(
      try Data(contentsOf: second.appendingPathComponent("HEAD")), secondHead, "The selected administrative HEAD itself is unchanged")
    let proof = try XCTUnwrap(
      discovery.checkoutDiscovery.activityCheckout(
        at: fixture.repository.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(proof.branch, "main")
    XCTAssertEqual(
      proof.headChangedAt, Date(timeIntervalSince1970: 300), "Historical lower bound includes the actual working checkout binding")
    XCTAssertNil(
      ActivityReconciler().merge(
        items: [owner], discoveries: [], harnessActivity: changed.items, workspaces: [workspace], evaluatedAt: fixture.evaluatedAt
      ).first?.observedActivityAt)
    XCTAssertEqual(try store.item(id: owner.id), owner, "Read-only inference never rewrites the ownership lease")
  }

  func testIndirectSymbolicRefRetargetWithUnchangedHEADIsNotHistoricalProof() throws {
    let fixture = try UnicodeGitFixture()
    defer { fixture.remove() }
    var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    discovery.headInformation = { try fixedMetadata($0.information(named: "HEAD"), seconds: 100) }
    discovery.markerInformation = { try fixedMetadata($0.information(named: ".git"), seconds: 100) }
    XCTAssertEqual(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))?.branch, "main")
    try UnicodeGitFixture.git(["branch", "new"], at: fixture.repository)
    try UnicodeGitFixture.git(["symbolic-ref", "refs/heads/alias", "refs/heads/main"], at: fixture.repository)
    try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/alias"], at: fixture.repository)
    let administration = try OwnedDirectory.open(path: fixture.repository.appendingPathComponent(".git").path)
    let before = try XCTUnwrap(administration.information(named: "HEAD"))
    let head = try Data(contentsOf: administration.url.appendingPathComponent("HEAD"))
    try UnicodeGitFixture.git(["symbolic-ref", "refs/heads/alias", "refs/heads/new"], at: fixture.repository)
    let after = try XCTUnwrap(administration.information(named: "HEAD"))
    XCTAssertEqual(
      [
        before.st_ino, UInt64(before.st_mtimespec.tv_sec), UInt64(before.st_mtimespec.tv_nsec), UInt64(before.st_ctimespec.tv_sec),
        UInt64(before.st_ctimespec.tv_nsec),
      ],
      [
        after.st_ino, UInt64(after.st_mtimespec.tv_sec), UInt64(after.st_mtimespec.tv_nsec), UInt64(after.st_ctimespec.tv_sec),
        UInt64(after.st_ctimespec.tv_nsec),
      ], "Only the intermediate symbolic reference changes")
    XCTAssertEqual(try Data(contentsOf: administration.url.appendingPathComponent("HEAD")), head)
    XCTAssertEqual(
      try discovery.checkout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))?.branch, "new",
      "Current hook proof retains ordinary recursive Git branch semantics")
    XCTAssertNil(
      try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
      "HEAD evidence cannot date an indirect chain's changed target")
  }
}

// The lock protects native callback counts observed by the test.
private final class NativeHEADControlCount: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

private func fixedMetadata(_ information: stat?, seconds: Int) -> stat? {
  guard var information else { return nil }
  information.st_mtimespec = timespec(tv_sec: seconds, tv_nsec: 0)
  information.st_ctimespec = information.st_mtimespec
  return information
}
