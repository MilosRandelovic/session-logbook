import Foundation
import XCTest

@testable import LogbookCore

// The lock protects observer entries shared by the detached scan and the awaiting test.
private final class ScanCheckpointEntries: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var values: [String] { lock.withLock { stored } }

  func enterAndCancel(_ value: String) {
    lock.withLock { stored.append(value) }
    withUnsafeCurrentTask { $0?.cancel() }
  }
}

final class ScanCheckpointTests: XCTestCase {
  func testBranchCheckpointStopsBeforeSecondObserver() async throws {
    let fixture = try fixture(branches: "refs/heads/first\t\t100\tFirst\nrefs/heads/second\t\t100\tSecond\n", inventory: "")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let entries = ScanCheckpointEntries()
    var discovery = fixture.discovery
    discovery.branchWillInspect = { entries.enterAndCancel($0) }
    let scanning = discovery
    _ = await Task.detached { await scanning.scan(in: [fixture.workspace]) }.value
    XCTAssertEqual(entries.values, ["first"], "First branch entered; next branch must never enter")
  }

  func testDetachedWorktreeCheckpointStopsBeforeSecondObserver() async throws {
    let head = String(repeating: "a", count: 40)
    let inventory = "/unselected/first /unselected/second".split(separator: " ").map { "worktree \($0)\nHEAD \(head)\ndetached\n\n" }
      .joined()
    let fixture = try fixture(branches: "", inventory: inventory)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let entries = ScanCheckpointEntries()
    var discovery = fixture.discovery
    discovery.detachedWorktreeWillInspect = { entries.enterAndCancel($0) }
    let scanning = discovery
    _ = await Task.detached { await scanning.scan(in: [fixture.workspace]) }.value
    XCTAssertEqual(entries.values, ["/unselected/first"], "First detached checkout entered; next must never enter")
  }

  func testMalformedFlatDirtyRecordCheckpointStopsBeforeSecondObserver() async throws {
    let fixture = try fixture(status: "malformed-first\0malformed-second\0")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let entries = ScanCheckpointEntries()
    let paths = ScanCheckpointEntries()
    var discovery = fixture.discovery
    discovery.dirtyRecordWillInspect = { entries.enterAndCancel($0) }
    discovery.dirtyPathWillInspect = { paths.enterAndCancel($0) }
    let scanning = discovery
    _ = await Task.detached { await scanning.scan(in: [fixture.workspace]) }.value
    XCTAssertEqual(entries.values, ["malformed-first"], "First malformed record entered; next must never enter")
    XCTAssertTrue(paths.values.isEmpty, "Malformed flat records must not reach native metadata inspection")
  }

  func testDirtyPathCancellationCatchOmitsGenericDirtyPathDiagnostic() async throws {
    let fixture = try fixture(status: "?? first\0")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let entries = ScanCheckpointEntries()
    var discovery = fixture.discovery
    discovery.dirtyPathWillInspect = { entries.enterAndCancel($0) }
    let scanning = discovery
    let scan = await Task.detached { await scanning.scan(in: [fixture.workspace]) }.value
    XCTAssertEqual(entries.values, ["first"])
    XCTAssertFalse(
      scan.diagnostics.contains { $0.contains("dirty paths") || $0.contains("Working tree changed during scan") }, "\(scan.diagnostics)")
  }

  private func fixture(branches: String? = nil, inventory: String? = nil, status: String = "") throws -> (
    directory: URL, workspace: WorkspaceRoot, discovery: GitDiscovery
  ) {
    let temporary = try makeTemporaryDirectory(prefix: "ScanCheckpoint")
    let directory = URL(fileURLWithPath: canonicalPath(temporary))
    try FileManager.default.createDirectory(at: directory.appendingPathComponent(".git"), withIntermediateDirectories: false)
    let head = String(repeating: "a", count: 40)
    let worktrees = inventory ?? "worktree \(directory.path)\nHEAD \(head)\nbranch refs/heads/feature\n\n"
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.capture = { query in
      let output: String
      switch query.arguments {
      case ["rev-parse", "--is-inside-work-tree"]: output = "true\n"
      case ["worktree", "list", "--porcelain"]: output = worktrees
      case ["rev-parse", "--path-format=absolute", "--git-common-dir"]: output = directory.appendingPathComponent(".git").path + "\n"
      case ["rev-parse", "--show-toplevel"]: output = directory.path + "\n"
      case ["rev-parse", "HEAD"]: output = head + "\n"
      case ["symbolic-ref", "--quiet", "HEAD"]: output = "refs/heads/feature\n"
      default:
        if query.arguments.first == "for-each-ref" {
          output = branches ?? "refs/heads/feature\t\t100\tWork\n"
        } else if query.arguments.first == "status" {
          output = status
        } else {
          output = ""
        }
      }
      return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
    }
    // A configuration can’t list the workspace folder itself, so this shape exists only in tests.
    let workspace = WorkspaceRoot(
      id: "root", path: directory.path, name: "root", addedAt: fixtureRuntime.now(), repositories: [directory.path])
    return (directory, workspace, discovery)
  }
}
