import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

private let reviewURL = "https://github.com/org/repo/pull/12"

func reviewPayload(
  number: Int = 12, base: String = "org/repo", headOwner: String = "org/repo", head: String = String(repeating: "a", count: 40)
) -> Data {
  Data(
    """
    {"number":\(number),"merged_at":"2026-01-10T00:00:00Z","base":{"ref":"main","sha":"unused","repo":{"full_name":"\(base)"}},"head":{"ref":"feature/a+b","sha":"\(head)","repo":{"full_name":"\(headOwner)"}}}
    """.utf8)
}

final class ClaimReviewSafetyTests: XCTestCase {
  func testPullLinksRejectEachHostileComponent() throws {
    XCTAssertNotNil(GitHubPullLink(reviewURL))
    for link in [
      "http://github.com/org/repo/pull/12", "https://user@github.com/org/repo/pull/12", "https://:secret@github.com/org/repo/pull/12",
      "https://github.com:443/org/repo/pull/12", "https://github.com/./repo/pull/12", "https://github.com/org/../pull/12",
      "https://github.com/o%2Frg/repo/pull/12", "https://github.com/org/r%20epo/pull/12", "https://github.com/org/repo/pull/0",
      "https://github.com/org/repo/pull/-1", "https://github.com/org/repo/pull/01", "https://github.com/org/repo/pull/+1",
      "https://github.com/org/repo/pull/12/extra",
    ] { XCTAssertNil(GitHubPullLink(link), link) }
  }

  func testAPIRequiresExactEndpointAndIndependentMergeEvidence() async throws {
    let link = try XCTUnwrap(GitHubPullLink(reviewURL))
    for payload in [
      reviewPayload(number: 13), reviewPayload(base: "other/repo"), reviewPayload(head: "bad"),
      reviewPayload(head: String(repeating: "g", count: 40)),
      Data(String(decoding: reviewPayload(), as: UTF8.self).replacingOccurrences(of: "\"2026-01-10T00:00:00Z\"", with: "null").utf8),
    ] {
      let result = try await GitHubClaimAPI.verifiedMerge(link) { endpoint in
        XCTAssertEqual(endpoint.absoluteString, "https://api.github.com/repos/org/repo/pulls/12")
        return payload
      }
      XCTAssertNil(result)
    }
    let result = try await GitHubClaimAPI.verifiedMerge(link) { endpoint in
      if endpoint.path.hasSuffix("/12") {
        XCTAssertEqual(endpoint.absoluteString, "https://api.github.com/repos/org/repo/pulls/12")
        return reviewPayload()
      }
      XCTAssertEqual(endpoint.absoluteString, "https://api.github.com/repos/org/repo/pulls?state=open&per_page=1&head=org:feature/a%2Bb")
      return Data("[]".utf8)
    }
    XCTAssertEqual(result?.branch, "feature/a+b")
  }

  func testLocalRefMustBeExactValidAndFromSameOrigin() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished")
    let link = try XCTUnwrap(GitHubPullLink(reviewURL))
    try runGit(["remote", "add", "origin", "https://github.com/other/repo.git"], at: f.repository)
    var git = LocalGitMaintenance(runtime: fixtureRuntime)
    assertRefused("Origin differs", item, f, git)
    let origin = "https://github.com/org/repo.git"
    let other = "https://github.com/other/repo.git"
    try runGit(["remote", "set-url", "origin", origin], at: f.repository)
    try runGit(["remote", "set-url", "--add", "origin", other], at: f.repository)
    assertRefused("Origin differs", item, f, git)
    try runGit(["remote", "set-url", "--delete", "origin", other], at: f.repository)
    try runGit(["config", "url.\(other).insteadOf", origin], at: f.repository)
    assertRefused("Origin differs", item, f, git)
    try runGit(["config", "--unset", "url.\(other).insteadOf"], at: f.repository)
    let head = try XCTUnwrap(try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]))
    let native = git.capture
    git.capture = { query in
      if query.arguments.first == "for-each-ref" {
        return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/feature/finished-extra\0\(head)\n".utf8), standardError: Data())
      }
      return try native(query)
    }
    XCTAssertNil(
      try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]), "A prefix match cannot supply the requested ref")
    for output in ["malformed\n", "refs/heads/feature/finished\0bad\n"] {
      git.capture = { query in
        if query.arguments.first == "for-each-ref" {
          return SubprocessOutput(status: 0, standardOutput: Data(output.utf8), standardError: Data())
        }
        return try native(query)
      }
      assertRefused("Invalid branch inventory", item, f, git)
    }
    for (repository, checkout) in [("relative", nil as String?), (f.repository.path, "bad\0path")] {
      var invalid = item
      invalid.repositoryPath = repository
      invalid.worktreePath = checkout
      assertRefused("Invalid claim paths", invalid, f, LocalGitMaintenance(runtime: fixtureRuntime))
    }
  }

  func testCheckoutGuardRefusalsPreserveClaimsAndResources() throws {
    for obstacle in [
      "locked", "prunable", "head", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "sequencer",
      "BISECT_LOG", "skip", "assume", "detached",
    ] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
      let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: f.checkout.path)
      var git = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = git.capture
      var reason = "Checkout has changed"
      switch obstacle {
      case "locked": try runGit(["worktree", "lock", f.checkout.path], at: f.repository)
      case "prunable":
        git.capture = { query in
          let output = try native(query)
          guard query.arguments.first == "worktree" else { return output }
          let text = String(decoding: output.standardOutput, as: UTF8.self).replacingOccurrences(
            of: "branch refs/heads/feature/finished\0\0", with: "branch refs/heads/feature/finished\0prunable test\0\0")
          return SubprocessOutput(status: 0, standardOutput: Data(text.utf8), standardError: Data())
        }
      case "head":
        git.capture = { query in
          let output = try native(query)
          guard query.arguments.first == "worktree" else { return output }
          let text = String(decoding: output.standardOutput, as: UTF8.self)
          let blocks = text.components(separatedBy: "\0\0")
          let fixed = blocks.enumerated().map { index, block in
            guard index == 1 else { return block }
            return block.components(separatedBy: "\0").map { field in
              field.hasPrefix("HEAD ") ? "HEAD " + String(repeating: "0", count: 40) : field
            }.joined(separator: "\0")
          }.joined(separator: "\0\0")
          return SubprocessOutput(status: 0, standardOutput: Data(fixed.utf8), standardError: Data())
        }
      case "skip", "assume":
        try runGit(["update-index", obstacle == "skip" ? "--skip-worktree" : "--assume-unchanged", "README.md"], at: f.checkout)
        reason = "unverified index entries"
      case "detached":
        try runGit(["checkout", "--detach"], at: f.checkout)
        reason = "Recorded checkout has changed"
      default:
        let admin = GitOutput.line(
          from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
        try Data("operation".utf8).write(to: URL(fileURLWithPath: admin).appendingPathComponent(obstacle))
        reason = "Git operation in progress"
      }
      assertRefused(reason, item, f, git)
      XCTAssertEqual(try f.store.item(id: item.id), item, obstacle)
      XCTAssertTrue(try f.branchExists(), obstacle)
      XCTAssertTrue(FileManager.default.fileExists(atPath: f.checkout.path), obstacle)
    }
  }

  func testRetainedCheckoutProofRefusesReassociationAfterCleanStatus() throws {
    for replacement in ["branch", "common", "admin", "admin-ancestry", "marker", "checkout-parent", "repository"] {
      let f = try MaintenanceFixture()
      defer { f.clean() }
      try f.addCheckout()
      try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
      let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished")
      var git = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = git.capture
      let changed = TestDateProvider(.distantPast)
      git.capture = { query in
        let output = try native(query)
        if query.arguments.first == "status", changed() == .distantPast {
          changed.set(.distantFuture)
          switch replacement {
          case "branch": try runGit(["symbolic-ref", "HEAD", "refs/heads/main"], at: f.checkout)
          case "marker":
            try FileManager.default.setAttributes(
              [.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: f.checkout.appendingPathComponent(".git").path)
          case "checkout-parent":
            try FileManager.default.moveItem(at: f.checkout, to: f.directory.appendingPathComponent("old-checkout"))
            try FileManager.default.createDirectory(at: f.checkout, withIntermediateDirectories: true)
          case "admin-ancestry":
            let path = GitOutput.line(
              from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: f.checkout), as: UTF8.self))
            let admin = URL(fileURLWithPath: path)
            let original = admin.deletingLastPathComponent().appendingPathComponent("original-linked")
            try FileManager.default.moveItem(at: admin, to: original)
            try FileManager.default.copyItem(at: original, to: admin)
          case "repository":
            let admin = f.repository.appendingPathComponent(".git")
            try FileManager.default.moveItem(at: admin, to: f.repository.appendingPathComponent("old-admin"))
            try FileManager.default.copyItem(at: f.repository.appendingPathComponent("old-admin"), to: admin)
          default: break
          }
        }
        if changed() == .distantFuture {
          if replacement == "common", query.arguments == ["rev-parse", "--path-format=absolute", "--git-common-dir"] {
            return SubprocessOutput(status: 0, standardOutput: Data((f.directory.path + "\n").utf8), standardError: Data())
          }
          if replacement == "admin", query.arguments == ["rev-parse", "--absolute-git-dir"] {
            return SubprocessOutput(status: 0, standardOutput: Data((f.directory.path + "\n").utf8), standardError: Data())
          }
        }
        return output
      }
      let expected = replacement == "checkout-parent" ? "Checkout contains local work" : "Checkout association changed"
      assertRefused(expected, item, f, git)
      XCTAssertEqual(try f.store.item(id: item.id), item)
      XCTAssertTrue(try f.branchExists())
    }
  }

  func testCheckoutReplacementBetweenAssociationAndCleanlinessCannotSupplyProof() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let replacement = f.directory.appendingPathComponent("replacement")
    try runGit(["clone", "--no-hardlinks", f.repository.path, replacement.path], at: f.directory)
    let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished")
    var git = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = git.capture
    let queries = TestDateProvider(Date(timeIntervalSince1970: 0))
    git.capture = { query in
      let result = try native(query)
      if query.directory.url.lastPathComponent == "linked", query.arguments == ["rev-parse", "--absolute-git-dir"] {
        queries.set(queries().addingTimeInterval(1))
        if queries().timeIntervalSince1970 == 2 {
          try FileManager.default.moveItem(at: f.checkout, to: f.directory.appendingPathComponent("original-checkout"))
          try FileManager.default.moveItem(at: replacement, to: f.checkout)
        }
      }
      return result
    }
    assertRefused("Worktree ancestry or Git marker changed", item, f, git)
    XCTAssertGreaterThanOrEqual(queries().timeIntervalSince1970, 2)
    XCTAssertEqual(try f.store.item(id: item.id), item)
    XCTAssertTrue(try f.branchExists())
    XCTAssertEqual(
      GitOutput.line(from: String(decoding: try fixtureGit(["symbolic-ref", "--short", "HEAD"], at: f.checkout), as: UTF8.self)), "main")
  }

  func testCheckoutHeadChangeAfterInventoryCannotSupplyCleanProof() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished")
    let previous = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "HEAD"], at: f.checkout), as: UTF8.self))
    var git = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = git.capture
    git.capture = { query in
      let result = try native(query)
      if query.directory.url.lastPathComponent == "linked", query.arguments == ["ls-files", "-v", "-z"] {
        try runGit(["commit", "--allow-empty", "-m", "New clean tip"], at: f.checkout)
      }
      return result
    }
    assertRefused("Checkout contains local work", item, f, git)
    XCTAssertEqual(try f.store.item(id: item.id), item)
    XCTAssertTrue(try f.branchExists())
    XCTAssertNotEqual(
      GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "HEAD"], at: f.checkout), as: UTF8.self)), previous)
    XCTAssertTrue(try fixtureGit(["status", "--porcelain"], at: f.checkout).isEmpty)
  }

  func testRepositoryReplacementWithoutMatchingCheckoutFailsFinalStability() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished")
    var git = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = git.capture
    let moved = f.directory.appendingPathComponent("original-repository")
    git.capture = { query in
      let result = try native(query)
      if query.arguments == ["for-each-ref", "--format=%(refname)%00%(objectname)", "refs/heads/feature/finished"] {
        try FileManager.default.moveItem(at: f.repository, to: moved)
        try FileManager.default.copyItem(at: moved, to: f.repository)
      }
      return result
    }
    assertRefused("Repository changed during review", item, f, git)
    XCTAssertEqual(try f.store.item(id: item.id), item)
    XCTAssertTrue(try f.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent(".git").path))
  }

  func testAvailableRecordedAliasAndMissingCheckoutAreAcceptedWithoutEscapingGrant() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try f.addCheckout()
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let alias = f.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.checkout)
    var item = try registerWork(in: f.store, repositoryPath: f.repository.path, branch: "feature/finished", worktreePath: alias.path)
    item.worktreePath = alias.path
    let git = LocalGitMaintenance(runtime: fixtureRuntime)
    let link = try XCTUnwrap(GitHubPullLink(reviewURL))
    XCTAssertNotNil(try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]))
    item.worktreePath = f.directory.appendingPathComponent("missing").path
    XCTAssertNotNil(try git.reviewedLocalHead(item: item, link: link, workspaces: [f.workspace]))
    try FileManager.default.removeItem(at: alias)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: URL(fileURLWithPath: "/"))
    item.worktreePath = alias.path
    assertRefused("Not a directory", item, f, git)
  }

  private func assertRefused(
    _ reason: String, _ item: WorkItem, _ f: MaintenanceFixture, _ git: LocalGitMaintenance, file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertThrowsError(
      try git.reviewedLocalHead(item: item, link: XCTUnwrap(GitHubPullLink(reviewURL)), workspaces: [f.workspace]), file: file, line: line
    ) { error in XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription, file: file, line: line) }
  }
}
