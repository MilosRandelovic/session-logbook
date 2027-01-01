import Foundation
import XCTest

@testable import LogbookCore

final class GitReferenceIdentityTests: XCTestCase {
  func testReferenceNamespaceRetainsDecoratedLiteralBytesAndRejectsOtherNamespaces() throws {
    let name = "\u{0301}heads/é\u{2028}topic"
    for namespace in ["refs/heads/", "refs/remotes/origin/"] {
      let parsed = try XCTUnwrap(GitOutput.referenceName(namespace + name, under: namespace))
      XCTAssertEqual(Data(parsed.utf8), Data(name.utf8), "Namespace parsing must retain decorated literal bytes")
      for reference in ["refs/tags/" + name, "refs/heads-other/" + name, "refs/remotes/upstream/" + name, name] {
        XCTAssertNil(GitOutput.referenceName(reference, under: namespace), "Foreign namespace must be refused independently")
      }
    }
  }

  func testReferenceNamespaceRejectsEmptyNameAfterValidPrefix() {
    for namespace in ["refs/heads/", "refs/remotes/origin/"] {
      XCTAssertNil(GitOutput.referenceName(namespace, under: namespace), "Empty literal reference name must be refused")
      XCTAssertEqual(GitOutput.referenceName(namespace + "control", under: namespace), "control")
    }
  }

  func testNativeBranchTagAmbiguityRetainsScanInventoryAndCheckoutAttribution() throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiteralScanInventory")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let branch = "heads/\u{0301}é\u{2028}topic"
    try initializeNativeRepository(at: repository, branch: branch)
    try nativeGit(["tag", branch], at: repository)
    try nativeGit(["branch", "inventory-control", "refs/heads/" + branch], at: repository)
    try Data("dirty\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
    let dirtyDate = evaluatedAt.addingTimeInterval(-30)
    try FileManager.default.setAttributes([.modificationDate: dirtyDate], ofItemAtPath: repository.appendingPathComponent("README.md").path)
    let root = WorkspaceRoot(id: "selected", path: fixture.directory.path, name: "selected", addedAt: .distantPast)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { evaluatedAt }
    let scan = discovery.scanFolders(in: [root])
    XCTAssertEqual(
      Set(scan.items.map { Data($0.branch.utf8) }), Set([Data(branch.utf8), Data("inventory-control".utf8)]),
      "Native inventory must retain literal branch identities despite tag decoys")
    let item = scan.items.first { Data($0.branch.utf8) == Data(branch.utf8) }
    XCTAssertEqual(item?.worktreePath, canonicalPath(repository), "Native inventory checkout must retain literal branch attribution")
    XCTAssertEqual(item?.isDirty, true)
    XCTAssertEqual(item?.workingTreeActivityAt, dirtyDate)
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }

  func testNativeBranchTagAmbiguitySuppressesOnlyLiteralMergedBranch() throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiteralMergedReference")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let merged = "heads/\u{0301}é\u{2028}merged"
    try initializeNativeRepository(at: repository, branch: "main")
    try nativeGit(["branch", merged], at: repository)
    try nativeGit(["tag", merged], at: repository)
    try nativeGit(["switch", "-c", "open-control"], at: repository)
    try nativeGit(["commit", "--allow-empty", "-m", "Open control"], at: repository)
    try nativeGit(["switch", "main"], at: repository)
    let root = WorkspaceRoot(id: "selected", path: fixture.directory.path, name: "selected", addedAt: .distantPast)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertFalse(
      scan.items.contains { Data($0.branch.utf8) == Data(merged.utf8) },
      "Native merged reference must suppress the literal merged branch despite tag decoys")
    XCTAssertEqual(scan.items.map(\.branch), ["open-control"])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }

  func testNativeOriginDefaultReferenceRetainsLiteralBranchDespiteBranchAndTagDecoys() throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiteralDefaultReference")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let branch = "trunk/\u{0301}é\u{2028}default"
    let decoy = "origin/" + branch
    try initializeNativeRepository(at: repository, branch: branch)
    try nativeGit(["branch", decoy], at: repository)
    try nativeGit(["tag", decoy], at: repository)
    try nativeGit(["update-ref", "refs/remotes/origin/" + branch, "refs/heads/" + branch], at: repository)
    try nativeGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/" + branch], at: repository)
    try nativeGit(["switch", "-c", "open-control"], at: repository)
    try nativeGit(["commit", "--allow-empty", "-m", "Open control"], at: repository)
    try nativeGit(["switch", branch], at: repository)
    let root = WorkspaceRoot(id: "selected", path: fixture.directory.path, name: "selected", addedAt: .distantPast)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertFalse(
      scan.items.contains { Data($0.branch.utf8) == Data(branch.utf8) },
      "Native origin default must suppress the literal clean default despite branch and tag decoys")
    XCTAssertEqual(scan.items.map(\.branch), ["open-control"])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }

  func testNativeBranchTagAmbiguityRetainsLiteralCurrentCheckout() throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiteralCurrentCheckout")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let branch = "heads/\u{0301}é\u{2028}current"
    try initializeNativeRepository(at: repository, branch: branch)
    try nativeGit(["tag", branch], at: repository)
    let checkout = try GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
      at: repository.path, inside: fixture.directory.path,
      budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertEqual(
      checkout.map { Data($0.branch.utf8) }, Data(branch.utf8),
      "Native current checkout must retain literal branch attribution despite tag decoys")
    XCTAssertEqual(checkout?.path, repository.path)
    XCTAssertNil(checkout?.headChangedAt)
    XCTAssertNil(checkout?.verifiedAt)
  }

  func testNativeBranchTagAmbiguityRetainsLiteralHistoricalCheckout() throws {
    let fixture = try NativeOwnershipFixture(prefix: "LiteralHistoricalCheckout")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let branch = "heads/\u{0301}é\u{2028}historical"
    try initializeNativeRepository(at: repository, branch: branch)
    try nativeGit(["tag", branch], at: repository)
    let checkout = try GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
      at: repository.path, inside: fixture.directory.path,
      budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertEqual(
      checkout.map { Data($0.branch.utf8) }, Data(branch.utf8),
      "Native historical checkout must retain literal branch attribution despite tag decoys")
    XCTAssertEqual(checkout?.path, repository.path)
    XCTAssertNotNil(checkout?.headChangedAt)
    XCTAssertNotNil(checkout?.verifiedAt)
    if let changedAt = checkout?.headChangedAt, let verifiedAt = checkout?.verifiedAt { XCTAssertLessThanOrEqual(changedAt, verifiedAt) }
  }

  func testNativeCurrentCheckoutRefusesNonHeadSymbolicHEAD() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NonHeadSymbolicHEAD")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let branch = "namespace-control"
    try initializeNativeRepository(at: repository, branch: branch)
    let discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
    let control = try discovery.checkout(
      at: repository.path, inside: fixture.directory.path,
      budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertEqual(control?.branch, branch, "A native head reference must establish the positive checkout control")
    try nativeGit(["tag", branch], at: repository)
    try nativeGit(["symbolic-ref", "HEAD", "refs/tags/" + branch], at: repository)
    let refused = try discovery.checkout(
      at: repository.path, inside: fixture.directory.path,
      budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertNil(refused, "Native current checkout must refuse a non-head symbolic HEAD")
  }

  private func initializeNativeRepository(at repository: URL, branch: String) throws {
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    try nativeGit(["init", "-b", branch], at: repository)
    try nativeGit(["config", "user.name", "Logbook Tests"], at: repository)
    try nativeGit(["config", "user.email", "tests@logbook.local"], at: repository)
    try Data("initial\n".utf8).write(to: repository.appendingPathComponent("README.md"))
    try nativeGit(["add", "README.md"], at: repository)
    try nativeGit(["commit", "-m", "Initial commit"], at: repository)
  }

  private func nativeGit(_ arguments: [String], at repository: URL) throws {
    try fixtureGit(arguments, at: repository, options: FixtureGitOptions(commitDate: "1700000000 +0000", timeout: 20))
  }
}

extension GitReferenceIdentityTests {
  func testSuccessfulForeignOriginHEADNamespaceReportsOmissionAndKeepsSafeFallback() throws {
    let fixture = try NativeOwnershipFixture(prefix: "ForeignOriginHEAD")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["switch", "-c", "open-control"], at: repository)
    try runGit(["commit", "--allow-empty", "-m", "Open control"], at: repository)
    try runGit(["switch", "main"], at: repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/heads/main"], at: repository)
    let root = WorkspaceRoot(id: "root", path: fixture.directory.path, name: "root", addedAt: .distantPast)
    let foreign = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertEqual(foreign.diagnostics, ["Default branch reference has an unexpected namespace in \(repository.path)"])
    XCTAssertEqual(foreign.items.map { Data($0.branch.utf8) }, [Data("open-control".utf8)])
    try runGit(["update-ref", "refs/remotes/origin/main", "refs/heads/main"], at: repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"], at: repository)
    let valid = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertEqual(valid.items.map { Data($0.branch.utf8) }, foreign.items.map { Data($0.branch.utf8) })
    XCTAssertTrue(valid.diagnostics.isEmpty, "\(valid.diagnostics)")
  }

  func testQualifiedDefaultMergeTargetSuppressesBranchBeyondSameNameTag() throws {
    let fixture = try NativeOwnershipFixture(prefix: "QualifiedMergeTarget")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["tag", "main"], at: repository)
    try runGit(["commit", "--allow-empty", "-m", "New main"], at: repository)
    try runGit(["branch", "merged-control", "refs/heads/main"], at: repository)
    try runGit(["switch", "-c", "open-control"], at: repository)
    try runGit(["commit", "--allow-empty", "-m", "Open control"], at: repository)
    try runGit(["switch", "main"], at: repository)
    let root = WorkspaceRoot(id: "root", path: fixture.directory.path, name: "root", addedAt: .distantPast)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root])
    XCTAssertEqual(scan.items.map { Data($0.branch.utf8) }, [Data("open-control".utf8)])
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }
}
