import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class PackageDiscoveryTests: XCTestCase {
  func testEqualLocalizedRepositoryAndBranchNamesPublishLiteralAscendingDiscoveryIDs() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let root = URL(fileURLWithPath: canonicalPath(fixture.url)).appendingPathComponent("workspace")
    let repositories = [root.appendingPathComponent("a/repo"), root.appendingPathComponent("z/repo")]
    for repository in repositories { try initializeRepository(at: repository, branch: "feature/same") }
    let workspace = WorkspaceRoot(id: "root", path: root.path, name: "root", addedAt: .distantPast)
    let baseline = folderDiscovery(runtime: fixtureRuntime).scan(in: [workspace])
    XCTAssertEqual(baseline.items.count, 2)
    XCTAssertTrue(baseline.diagnostics.isEmpty, "\(baseline.diagnostics)")
    let expectedIDs = repositories.map {
      DiscoveredWork(
        workspaceID: "root", repositoryPath: $0.path, repositoryName: "repo", branch: "feature/same", worktreePath: $0.path,
        lastCommitSubject: "Initial commit"
      ).id
    }.sorted()
    XCTAssertEqual(baseline.items.map(\.id), expectedIDs, "Equal localized names must publish literal ascending IDs")
    XCTAssertEqual(baseline.items[0].repositoryName.localizedStandardCompare(baseline.items[1].repositoryName), .orderedSame)
    XCTAssertEqual(baseline.items[0].branch.localizedStandardCompare(baseline.items[1].branch), .orderedSame)
    XCTAssertTrue(GitDiscovery.isOrderedBefore(baseline.items[0], baseline.items[1]))
    XCTAssertFalse(GitDiscovery.isOrderedBefore(baseline.items[1], baseline.items[0]))
    XCTAssertEqual(Array(baseline.items.reversed()).sorted(by: GitDiscovery.isOrderedBefore).map(\.id), expectedIDs)
    for repository in repositories {
      let row = try XCTUnwrap(baseline.items.first { $0.repositoryPath == repository.path })
      XCTAssertEqual(row.workspaceID, "root")
      XCTAssertEqual(row.repositoryName, "repo")
      XCTAssertEqual(row.branch, "feature/same")
      XCTAssertEqual(row.worktreePath, repository.path)
      XCTAssertEqual(row.lastCommitSubject, "Initial commit")
      XCTAssertNotNil(row.lastCommitAt)
      XCTAssertFalse(row.isDirty)
      XCTAssertNil(row.workingTreeActivityAt)
      XCTAssertFalse(row.isOutsideWorkspace)
    }
    var benign = folderDiscovery(runtime: fixtureRuntime)
    benign.finderMetadata.read = { _, _ in (-1, ENOATTR) }
    let control = benign.scan(in: [workspace])
    XCTAssertEqual(control.items, baseline.items)
    XCTAssertEqual(control.diagnostics, baseline.diagnostics)
  }

  func testFinderUnexpectedErrorPreservesNativeCauseAndOmitsOnlyTargetsInGitAndHarnessScans() throws {
    try assertFinderMetadataResult(length: -1, errorNumber: EIO)
  }

  func testFinderShortLengthOmitsOnlyTargetsInGitAndHarnessScans() throws { try assertFinderMetadataResult(length: 31, errorNumber: 0) }

  func testFinderAbsentAndUnsupportedMetadataRemainBenignInGitAndHarnessScans() throws {
    for errorNumber in [ENOATTR, ENOTSUP] { try assertFinderMetadataResult(length: -1, errorNumber: errorNumber) }
  }

  private func assertFinderMetadataResult(length: Int, errorNumber: Int32) throws {
    let base = try makeTemporaryDirectory(prefix: "FinderMetadataFailure")
    let ownedFixture = try OwnedDirectory.open(path: base.path)
    defer { removeOwnedDirectoryFixture(ownedFixture) }
    let root = URL(fileURLWithPath: canonicalPath(base))
    let workspaceURL = root.appendingPathComponent("workspace")
    let codex = root.appendingPathComponent("codex")
    let claude = root.appendingPathComponent("claude")
    let targetRepository = workspaceURL.appendingPathComponent("a-target/repo")
    let validRepository = workspaceURL.appendingPathComponent("z-valid/repo")
    for repository in [targetRepository, validRepository] { try initializeRepository(at: repository, branch: "feature/work") }
    for store in [codex, claude] {
      for name in ["a-target", "z-valid"] {
        let directory = store.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record =
          store == codex
          ? "{\"payload\":{\"id\":\"\(name)-codex\",\"cwd\":\"\(validRepository.path)\"}}\n"
          : "{\"sessionId\":\"\(name)-claude\",\"cwd\":\"\(validRepository.path)\",\"gitBranch\":\"feature/work\"}\n"
        try Data(record.utf8).write(to: directory.appendingPathComponent("session.jsonl"))
      }
    }
    let targets = try [workspaceURL, codex, claude].map { try OwnedDirectory.open(path: $0.appendingPathComponent("a-target").path) }
    let workspace = WorkspaceRoot(id: "root", path: workspaceURL.path, name: "root", addedAt: .distantPast)
    let gitControl = folderDiscovery(runtime: fixtureRuntime).scan(in: [workspace])
    let harnessControl = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude).scan(
      in: [workspace], since: .distantPast)
    XCTAssertEqual(Set(gitControl.items.map(\.repositoryPath)), Set([targetRepository.path, validRepository.path]))
    XCTAssertEqual(
      Set(harnessControl.items.map(\.sessionID)), Set(["a-target-codex", "z-valid-codex", "a-target-claude", "z-valid-claude"]))
    XCTAssertTrue(gitControl.diagnostics.isEmpty, "\(gitControl.diagnostics)")
    XCTAssertTrue(harnessControl.diagnostics.isEmpty, "\(harnessControl.diagnostics)")
    let live = FinderMetadataOperations()
    let observations = FinderReadObservations()
    var operations = live
    operations.read = { descriptor, buffer in
      var information = stat()
      XCTAssertEqual(fstat(descriptor, &information), 0)
      let target = targets.first { directory in
        var owned = stat()
        return fstat(directory.descriptor, &owned) == 0 && owned.st_dev == information.st_dev && owned.st_ino == information.st_ino
      }
      if let target {
        observations.record(target.url.path)
        return (length, errorNumber)
      }
      observations.record("live")
      return live.read(descriptor, buffer)
    }
    let benign = length < 0 && (errorNumber == ENOATTR || errorNumber == ENOTSUP)
    for target in targets {
      if benign {
        XCTAssertFalse(try target.isPackageOrBundle(operations: operations))
      } else if length < 0 {
        XCTAssertThrowsError(try target.isPackageOrBundle(operations: operations)) {
          assertNativePOSIXRefusal($0, code: errorNumber, operation: "Inspect package metadata for \(target.url.path)")
        }
      } else {
        XCTAssertThrowsError(try target.isPackageOrBundle(operations: operations)) { error in
          guard case LogbookError.invalid(let message) = error else { return XCTFail("Wrong short Finder metadata error: \(error)") }
          XCTAssertEqual(message, "Unreadable Finder metadata for \(target.url.path)")
          XCTAssertNil((error as NSError).userInfo[NSUnderlyingErrorKey])
        }
      }
    }
    var git = folderDiscovery(runtime: fixtureRuntime)
    git.finderMetadata = operations
    let gitScan = git.scan(in: [workspace])
    var harness = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude)
    harness.finderMetadata = operations
    let harnessScan = harness.scan(in: [workspace], since: .distantPast)
    XCTAssertGreaterThan(observations.count("live"), 0, "Non-target descriptors must keep live native Finder reads")
    for target in targets {
      XCTAssertEqual(observations.count(target.url.path), 2, "Owned target must be sampled directly and by its scan")
    }
    for activity in harnessScan.items {
      let expected = try XCTUnwrap(harnessControl.items.first { $0.id == activity.id })
      XCTAssertEqual(activity.harness, expected.harness)
      XCTAssertEqual(activity.workingDirectory, expected.workingDirectory)
      XCTAssertEqual(activity.branch, expected.branch)
      XCTAssertEqual(activity.activityAt, expected.activityAt)
      XCTAssertEqual(activity.verifiedCheckout?.path, expected.verifiedCheckout?.path)
      XCTAssertEqual(activity.verifiedCheckout?.branch, expected.verifiedCheckout?.branch)
      XCTAssertEqual(activity.verifiedCheckout?.headChangedAt, expected.verifiedCheckout?.headChangedAt)
      XCTAssertNotNil(activity.verifiedCheckout?.verifiedAt)
    }
    if benign {
      XCTAssertEqual(gitScan.items, gitControl.items)
      XCTAssertEqual(harnessScan.items.map(\.sessionID), harnessControl.items.map(\.sessionID))
      XCTAssertTrue(gitScan.diagnostics.isEmpty)
      XCTAssertTrue(harnessScan.diagnostics.isEmpty)
    } else {
      XCTAssertEqual(gitScan.items, gitControl.items.filter { $0.repositoryPath == validRepository.path })
      XCTAssertEqual(Set(harnessScan.items.map(\.sessionID)), Set(["z-valid-codex", "z-valid-claude"]))
      let description: (_ path: String) -> String = { path in
        length < 0
          ? contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Inspect package metadata for \(path)")
            .localizedDescription : LogbookError.invalid("Unreadable Finder metadata for \(path)").localizedDescription
      }
      XCTAssertEqual(gitScan.diagnostics, ["Could not inspect \(targets[0].url.path): \(description(targets[0].url.path))"])
      XCTAssertEqual(
        harnessScan.diagnostics,
        [
          "Could not inspect harness sessions at a-target: \(description(targets[1].url.path))",
          "Could not inspect harness sessions at a-target: \(description(targets[2].url.path))",
        ])
    }
  }

  func testNativePackagesWithholdRepositoriesAndBothHarnessTranscriptsWhileUnknownExtensionSiblingSurvives() throws {
    let base = try makeTemporaryDirectory(prefix: "NativePackageDiscovery")
    defer { try? FileManager.default.removeItem(at: base) }
    let workspaceURL = base.appendingPathComponent("workspace")
    let codex = base.appendingPathComponent("codex")
    let claude = base.appendingPathComponent("claude")
    let ordinaryName = "ordinary.logbook-unknown"
    let ordinaryRepository = workspaceURL.appendingPathComponent(ordinaryName).appendingPathComponent("repo")
    for root in [workspaceURL, codex, claude] {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      for name in ["document.rtfd", "marked-folder", ordinaryName] {
        let container = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let owned = try OwnedDirectory.open(path: container.path)
        if name == "marked-folder" || name == ordinaryName {
          var finderInformation = [UInt8](repeating: 0, count: 32)
          finderInformation[8] = name == "marked-folder" ? 0x20 : 0x04
          let status = finderInformation.withUnsafeBytes {
            fsetxattr(owned.descriptor, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0)
          }
          XCTAssertEqual(status, 0)
          var retained = [UInt8](repeating: 0, count: 32)
          let length = retained.withUnsafeMutableBytes {
            fgetxattr(owned.descriptor, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0)
          }
          XCTAssertEqual(length, 32)
          XCTAssertEqual(retained, finderInformation, "FinderInfo must survive on the fixture filesystem")
        }
        let isPackage = name != ordinaryName
        XCTAssertEqual(try container.resourceValues(forKeys: [.isPackageKey]).isPackage, isPackage, container.path)
        XCTAssertEqual(try owned.isPackageOrBundle(), isPackage, container.path)
        if root == workspaceURL {
          try initializeRepository(at: container.appendingPathComponent("repo"), branch: "feature/work")
        } else {
          let sessionID = "\(root.lastPathComponent)-\(name)"
          let record =
            root == codex
            ? "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(sessionID)\",\"cwd\":\"\(ordinaryRepository.path)\"}}\n"
            : "{\"type\":\"user\",\"sessionId\":\"\(sessionID)\",\"cwd\":\"\(ordinaryRepository.path)\",\"gitBranch\":\"feature/work\"}\n"
          try Data(record.utf8).write(to: container.appendingPathComponent("session.jsonl"))
        }
      }
    }
    let workspace = WorkspaceRoot(id: "root", path: workspaceURL.path, name: "root", addedAt: fixtureRuntime.now())
    let gitScan = folderDiscovery(runtime: fixtureRuntime).scan(in: [workspace])
    XCTAssertEqual(gitScan.items.map(\.repositoryPath), [canonicalPath(ordinaryRepository)])
    XCTAssertEqual(gitScan.items.map(\.branch), ["feature/work"])
    XCTAssertTrue(gitScan.diagnostics.isEmpty, "\(gitScan.diagnostics)")
    let harnessScan = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude).scan(
      in: [workspace], since: .distantPast)
    XCTAssertEqual(Set(harnessScan.items.map(\.sessionID)), Set(["codex-\(ordinaryName)", "claude-\(ordinaryName)"]))
    XCTAssertEqual(Set(harnessScan.items.map(\.workingDirectory)), Set([canonicalPath(ordinaryRepository)]))
    XCTAssertTrue(harnessScan.diagnostics.isEmpty, "\(harnessScan.diagnostics)")
  }
}

// The lock protects descriptor read observations shared with Sendable metadata callbacks.
private final class FinderReadObservations: @unchecked Sendable {
  private let lock = NSLock()
  private var counts: [String: Int] = [:]
  func record(_ path: String) { lock.withLock { counts[path, default: 0] += 1 } }
  func count(_ path: String) -> Int { lock.withLock { counts[path, default: 0] } }
}
