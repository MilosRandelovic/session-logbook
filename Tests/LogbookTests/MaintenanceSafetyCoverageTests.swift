import Foundation
import XCTest

@testable import Logbook
@testable import LogbookCore

final class MaintenanceSafetyCoverageTests: XCTestCase {
  func testSHA256InventoryAndBareSecondaryRecordThroughService() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("sha256")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    try runGit(["init", "--object-format=sha256", "-b", "main"], at: repository)
    try runGit(["config", "user.name", "Fixture"], at: repository)
    try runGit(["config", "user.email", "fixture@example.invalid"], at: repository)
    try runGit(["commit", "--allow-empty", "-m", "Initial"], at: repository)
    try runGit(["branch", "feature/sha256"], at: repository)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      let result = try native(query)
      if query.arguments == ["worktree", "list", "--porcelain", "-z"] {
        return SubprocessOutput(
          status: 0, standardOutput: result.standardOutput + Data("worktree /unselected/bare\0bare\0\0".utf8), standardError: Data())
      }
      return result
    }
    let candidates = try service.preview(
      targets: [CleanupTarget(repositoryPath: repository.path, branch: "feature/sha256")], items: [], workspaces: [fixture.workspace])
    XCTAssertEqual(candidates.count, 1)
    XCTAssertEqual(candidates[0].head.utf8.count, 64)
    XCTAssertTrue(candidates[0].canSelect)
    XCTAssertEqual(service.execute(selected: candidates, store: fixture.store).map(\.succeeded), [true])
  }

  @MainActor func testPublishedAssociationInvalidatesChangedClaimIdentityAndGrants() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let claim = try registerWork(
      in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished", worktreePath: fixture.checkout.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: FolderDiscovery(GitDiscovery(runtime: fixtureRuntime)),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: fixture.directory.appendingPathComponent("no-codex"),
        claudeProjectsURL: fixture.directory.appendingPathComponent("no-claude")))
    await model.refresh()
    XCTAssertEqual(model.checkoutAssociation(for: claim), .worktree([claim.worktreePath!]))
    for identity in ["repository", "branch", "worktree"] {
      var changed = claim
      switch identity {
      case "repository": changed.repositoryPath = fixture.directory.path
      case "branch": changed.branch = "feature/changed"
      default: changed.worktreePath = fixture.repository.path
      }
      XCTAssertEqual(model.checkoutAssociation(for: changed), .unknown, identity)
    }
    try fixture.store.removeWorkspace(id: fixture.workspace.id)
    await model.refresh()
    XCTAssertEqual(model.checkoutAssociation(for: claim), .unknown)
    await model.cancelActions()
  }

  func testOriginDefaultProofRejectsOperationalAndMalformedSuccess() throws {
    for (status, value, diagnostic) in [
      (128, "", "Git origin default reference proof failed (status 128): fatal fixture"),
      (0, "refs/heads/main\n", "Malformed origin default reference proof."),
      (0, "refs/remotes/origin/\n", "Malformed origin default reference proof."), (0, "", "Malformed origin default reference proof."),
    ] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments == ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"] {
          return SubprocessOutput(status: Int32(status), standardOutput: Data(value.utf8), standardError: Data("fatal fixture".utf8))
        }
        return try native(query)
      }
      let candidate = try XCTUnwrap(try fixture.preview(service: service).first)
      XCTAssertEqual(candidate.blockers, [diagnostic])
      XCTAssertFalse(candidate.ownershipIsVerified)
      XCTAssertEqual(service.execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
      XCTAssertTrue(try fixture.branchExists())
    }
  }

  func testOriginTrunkAndUncheckedMasterProtectionUseContrastingAncestry() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["branch", "master"], at: fixture.repository)
    try runGit(["branch", "trunk"], at: fixture.repository)
    try fixture.addCheckout()
    try runGit(["commit", "--allow-empty", "-m", "Integrated only into trunk"], at: fixture.checkout)
    try runGit(["update-ref", "refs/heads/trunk", "feature/finished"], at: fixture.repository)
    try runGit(["update-ref", "refs/remotes/origin/trunk", "trunk"], at: fixture.repository)
    try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], at: fixture.repository)
    let candidates = try fixture.preview(branch: nil)
    let feature = try XCTUnwrap(candidates.first { $0.kind == .branch && $0.branch == "feature/finished" })
    XCTAssertEqual(feature.baseReference, "refs/remotes/origin/trunk")
    XCTAssertTrue(feature.canSelect, "\(feature.blockers)")
    for name in ["master", "trunk"] {
      let protected = try XCTUnwrap(candidates.first { $0.kind == .branch && $0.branch == name })
      XCTAssertEqual(protected.blockers, ["Default/base branches cannot be deleted."])
      XCTAssertEqual(
        LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [protected], store: fixture.store).map(\.succeeded), [false])
      XCTAssertTrue(try fixture.branchExists(name))
    }
  }

  func testMergedEvidenceCannotAuthorizeCustomDefaultWithoutBaseMetadata() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    try runGit(["branch", "-m", "trunk"], at: f.repository)
    try runGit(["checkout", "--detach"], at: f.repository)
    try runGit(["remote", "add", "origin", "https://github.com/org/repo.git"], at: f.repository)
    let owner = try registerWork(
      in: f.store, repositoryPath: f.repository.path, branch: "trunk", pullRequestURL: "https://github.com/org/repo/pull/12")
    let ordinary = try XCTUnwrap(f.preview(branch: owner.branch).first)
    XCTAssertNil(ordinary.baseReference)
    let service = LocalGitMaintenance(runtime: fixtureRuntime)
    for withLocalMain in [false, true] {
      if withLocalMain {
        try runGit(["branch", "main", "trunk"], at: f.repository)
        try runGit(["checkout", "trunk"], at: f.repository)
        try runGit(["commit", "--allow-empty", "-m", "Custom default diverged from local main"], at: f.repository)
        try runGit(["checkout", "--detach", "main"], at: f.repository)
      }
      let tip = try XCTUnwrap(f.preview(branch: owner.branch).first).head
      let candidates = try service.preview(
        targets: [CleanupTarget(repositoryPath: f.repository.path, branch: owner.branch)], items: [owner], workspaces: [f.workspace],
        verifiedMerges: [CleanupMergeEvidence(item: owner, head: tip)])
      XCTAssertEqual(candidates.first?.baseReference, withLocalMain ? "refs/heads/main" : nil)
      XCTAssertEqual(
        candidates.first?.blockers,
        withLocalMain
          ? ["Origin default-branch information is required before a merged PR can authorize branch deletion."]
          : ["No verified origin default branch or local main/master base."])
      XCTAssertEqual(service.execute(selected: candidates, store: f.store).map(\.succeeded), [false])
      XCTAssertTrue(try f.branchExists(owner.branch))
    }
  }

  func testFinalSameSHAChangeOfDefaultReferenceRefusesBranchRemoval() throws {
    let f = try MaintenanceFixture()
    defer { f.clean() }
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let branch = try XCTUnwrap(f.preview(service: service).first)
    XCTAssertTrue(branch.canSelect)
    XCTAssertEqual(branch.baseReference, "refs/heads/main")
    XCTAssertEqual(branch.head, branch.baseHead)
    service.beforeFinalProof = { _ in
      try runGit(["update-ref", "refs/remotes/origin/trunk", "main"], at: f.repository)
      try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], at: f.repository)
    }
    let result = try XCTUnwrap(service.execute(selected: [branch], store: f.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(result.message.contains("integration proof changed"), result.message)
    XCTAssertTrue(try f.branchExists())
  }

  func testCleanCommittedGitmodulesHasOnlySubmoduleBlocker() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    try Data("".utf8).write(to: fixture.checkout.appendingPathComponent(".gitmodules"))
    try runGit(["add", ".gitmodules"], at: fixture.checkout)
    try runGit(["commit", "-m", "Track submodule configuration"], at: fixture.checkout)
    XCTAssertTrue(try fixtureGit(["status", "--porcelain=v1", "-z"], at: fixture.checkout).isEmpty)
    let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    XCTAssertEqual(candidate.blockers, ["Submodule worktrees require manual cleanup."])
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertTrue(try fixture.branchExists())
  }

  func testInventoryDisagreementRetainsCheckoutWithSpecificBlockers() throws {
    for scenario in ["head", "detached", "branch", "common", "marker", "symlink", "tip"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let inventory = try fixtureGit(["worktree", "list", "--porcelain", "-z"], at: fixture.repository)
      let next = GitOutput.line(
        from: String(
          decoding: try fixtureGit(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Unpreserved tip"], at: fixture.repository),
          as: UTF8.self))
      if scenario == "head" { try runGit(["update-ref", "refs/heads/feature/finished", next], at: fixture.repository) }
      if scenario == "detached" { try runGit(["checkout", "--detach", next], at: fixture.checkout) }
      if scenario == "branch" { try runGit(["checkout", "-b", "feature/other"], at: fixture.checkout) }
      if scenario == "tip" { try runGit(["update-ref", "refs/heads/feature/finished", next], at: fixture.repository) }
      let marker = fixture.checkout.appendingPathComponent(".git")
      if scenario == "symlink" {
        let moved = fixture.directory.appendingPathComponent("marker")
        try FileManager.default.moveItem(at: marker, to: moved)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: moved)
      }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments == ["worktree", "list", "--porcelain", "-z"] {
          return SubprocessOutput(status: 0, standardOutput: inventory, standardError: Data())
        }
        if canonicalPath(query.directory.url) == canonicalPath(fixture.checkout) {
          if scenario == "common", query.arguments.contains("--git-common-dir") {
            return SubprocessOutput(status: 0, standardOutput: Data((fixture.directory.path + "\n").utf8), standardError: Data())
          }
          if scenario == "tip", query.arguments == ["rev-parse", "--verify", "HEAD"] {
            let head = GitOutput.line(
              from: String(decoding: inventory, as: UTF8.self).components(separatedBy: "\0").first { $0.hasPrefix("HEAD ") }!.dropFirst(5)
                .description)
            return SubprocessOutput(status: 0, standardOutput: Data((head + "\n").utf8), standardError: Data())
          }
          if scenario == "marker", query.arguments.first == "status" {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: marker.path)
          }
        }
        return try native(query)
      }
      let candidate = try XCTUnwrap(try fixture.preview(service: service).first { $0.kind == .worktree })
      let expected: String
      switch scenario {
      case "head", "detached", "common": expected = "Worktree no longer matches repository inventory."
      case "branch": expected = "Checkout branch changed."
      case "marker": expected = "Worktree ancestry or Git marker changed."
      case "symlink": expected = "Expected a real worktree Git marker."
      default: expected = "Branch tip does not preserve this checkout's commits."
      }
      XCTAssertEqual(candidate.blockers, [expected], scenario)
      XCTAssertEqual(service.execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false], scenario)
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path), scenario)
      XCTAssertTrue(try fixture.branchExists(), scenario)
    }
  }

  func testFreshHeadBaseReferenceAndBaseHeadComparisonsRefuseChangedState() throws {
    for scenario in ["head", "reference", "base"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.beforeMutation = { _ in
        switch scenario {
        case "head": try runGit(["commit", "--allow-empty", "-m", "Changed checkout"], at: fixture.checkout)
        case "reference":
          try runGit(["update-ref", "refs/remotes/origin/trunk", "main"], at: fixture.repository)
          try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], at: fixture.repository)
        default: try runGit(["commit", "--allow-empty", "-m", "Changed base"], at: fixture.repository)
        }
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
      XCTAssertFalse(result.succeeded, scenario)
      XCTAssertEqual(result.message, "Local state changed or is blocked; reopen Clean Up to review it.", scenario)
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path), scenario)
      XCTAssertTrue(try fixture.branchExists(), scenario)
    }
  }

  func testStrictTerminalSeparatorAndIndependentMalformedFields() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let claim = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    let inventory = String(decoding: try fixtureGit(["worktree", "list", "--porcelain", "-z"], at: fixture.repository), as: UTF8.self)
    let head = String(repeating: "a", count: 40)
    for (value, expected) in [
      (String(inventory.dropLast()), "Incomplete worktree inventory."),
      ("worktree /tmp/x\0HEAD \(head)\0HEAD \(head)\0branch refs/heads/x\0\0", "Malformed worktree inventory field."),
      ("worktree /tmp/x\0HEAD \(head)\0branch refs/heads/x\0detached\0\0", "Malformed worktree inventory record."),
      ("worktree relative\0HEAD \(head)\0branch refs/heads/x\0\0", "Malformed worktree inventory record."),
      (
        inventory.replacingOccurrences(
          of: "worktree \(canonicalPath(fixture.repository))\0",
          with: "worktree \(canonicalPath(fixture.repository))\0worktree \(canonicalPath(fixture.repository))\0"),
        "Malformed worktree inventory field."
      ),
      (
        inventory.replacingOccurrences(of: "branch refs/heads/main\0", with: "branch refs/heads/main\0branch refs/heads/main\0"),
        "Malformed worktree inventory field."
      ), (inventory + "worktree /tmp/secondary\0HEAD \(head)\0detached\0detached\0\0", "Malformed worktree inventory field."),
      (inventory + "worktree /tmp/secondary\0bare\0bare\0\0", "Malformed worktree inventory field."),
      (inventory.replacingOccurrences(of: "\0\0", with: "\0locked\0locked\0\0"), "Malformed worktree inventory field."),
      (inventory.replacingOccurrences(of: "\0\0", with: "\0prunable\0prunable\0\0"), "Malformed worktree inventory field."),
      (
        "worktree \(canonicalPath(fixture.repository))\0HEAD \(String(repeating: "g", count: 40))\0branch refs/heads/main\0\0",
        "Malformed worktree inventory record."
      ),
      (
        "worktree \(canonicalPath(fixture.repository))\0HEAD \(String(repeating: "g", count: 64))\0branch refs/heads/main\0\0",
        "Malformed worktree inventory record."
      ),
    ] {
      XCTAssertThrowsError(try LocalGitMaintenance.parseWorktrees(value)) { XCTAssertEqual($0.localizedDescription, expected) }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments.first == "worktree" {
          return SubprocessOutput(status: 0, standardOutput: Data(value.utf8), standardError: Data())
        }
        return try native(query)
      }
      XCTAssertEqual(service.associations(items: [claim], workspaces: [fixture.workspace])[claim.id], .unknown)
      XCTAssertEqual(try fixture.preview(service: service).first?.blockers, [expected])
      XCTAssertTrue(try fixture.branchExists())
    }
  }

  func testLinkedSourcePreviewExecutesWorktreeAndBranchAndPreservesRecordedOwners() throws {
    for both in [false, true] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let owner = try registerWork(in: fixture.store, repositoryPath: fixture.checkout.path, branch: "feature/finished")
      let snapshot = try fixture.store.snapshot()
      let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: fixture.checkout.path, branch: "feature/finished")], items: snapshot.items,
        workspaces: snapshot.workspaces)
      XCTAssertEqual(candidates.count, 2)
      XCTAssertTrue(candidates.allSatisfy(\.canSelect))
      XCTAssertTrue(candidates.allSatisfy { $0.owners == [owner] })
      let selected = both ? candidates : candidates.filter { $0.kind == .worktree }
      XCTAssertEqual(
        LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: selected, store: fixture.store).map(\.succeeded),
        both ? [true, true] : [true])
      XCTAssertEqual(try fixture.branchExists(), !both)
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
      XCTAssertEqual(try fixture.store.list(), [owner])
    }
  }

  func testLinkedCheckoutOnAnotherBranchCanDeleteIntegratedBranch() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "-b", "feature/source", fixture.checkout.path, "main"], at: fixture.repository)
    let snapshot = try fixture.store.snapshot()
    let candidate = try XCTUnwrap(
      try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: fixture.checkout.path, branch: "feature/finished")], items: [],
        workspaces: snapshot.workspaces
      ).first)
    XCTAssertTrue(candidate.canSelect)
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).map(\.succeeded), [true])
    XCTAssertFalse(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
  }

  func testReplacedSourceLinkedCheckoutRefusesWhileExecutionCheckoutIsUnchanged() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "-b", "feature/source", fixture.checkout.path, "main"], at: fixture.repository)
    let candidate = try XCTUnwrap(
      try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: fixture.checkout.path, branch: "feature/finished")], items: [],
        workspaces: [fixture.workspace]
      ).first)
    let moved = fixture.directory.appendingPathComponent("old-source")
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { _ in
      try FileManager.default.moveItem(at: fixture.checkout, to: moved)
      try FileManager.default.copyItem(at: moved, to: fixture.checkout)
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Requested checkout changed since review.")
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
  }

  func testNewAndChangedOwnersAfterBatchRemovalRefuseBranchDeletion() throws {
    for change in [false, true] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let owner = try registerWork(in: fixture.store, repositoryPath: fixture.checkout.path, branch: "feature/finished")
      let candidates = try fixture.preview()
      XCTAssertTrue(candidates.allSatisfy { $0.owners == [owner] })
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.beforeMutation = { candidate in
        if candidate.kind == .branch {
          if change {
            _ = try fixture.store.update(id: owner.id, summary: "Changed owner", heartbeatPolicy: .preserve)
          } else {
            _ = try registerWork(in: fixture.store, sessionID: "new", repositoryPath: fixture.checkout.path, branch: "feature/finished")
          }
        }
      }
      let results = service.execute(selected: candidates, store: fixture.store)
      XCTAssertEqual(results.map(\.succeeded), [true, false])
      XCTAssertEqual(results.last?.message, "Local state changed or is blocked; reopen Clean Up to review it.")
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
      XCTAssertTrue(try fixture.branchExists())
    }
  }

  func testDetachedIndividualScopeAndUnavailableRecordedOwner() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
    let target = CleanupTarget(repositoryPath: fixture.repository.path, worktreePath: fixture.checkout.path)
    var candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(targets: [target], items: [], workspaces: [fixture.workspace])
    XCTAssertEqual(candidates.map(\.kind), [.worktree])
    XCTAssertTrue(candidates[0].canSelect)
    try runGit(["commit", "--allow-empty", "-m", "Keep detached commits"], at: fixture.checkout)
    candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(targets: [target], items: [], workspaces: [fixture.workspace])
    XCTAssertEqual(candidates[0].blockers, ["Detached commits are not in the base."])
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: candidates, store: fixture.store).map(\.succeeded), [false])
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.capture = { _ in
      XCTFail("Unavailable grants must not authorize Git");
      throw LogbookError.invalid("Unexpected Git")
    }
    let blocked = try service.preview(
      targets: [CleanupTarget(repositoryPath: fixture.repository.path, branch: owner.branch)], items: [owner], workspaces: [])
    XCTAssertEqual(blocked[0].owners, [owner])
    XCTAssertFalse(blocked[0].ownershipIsVerified)
    XCTAssertEqual(blocked[0].blockers, ["Path is unavailable or outside authorised workspaces: \(fixture.repository.path)"])
  }

  func testAssociationRemainsVerifiedWhenCleanupBaseIsBroken() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let claim = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      if query.arguments == ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"] {
        return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("broken base".utf8))
      }
      return try native(query)
    }
    XCTAssertEqual(
      service.associations(items: [claim], workspaces: [fixture.workspace])[claim.id], .worktree([canonicalPath(fixture.checkout)]))
    XCTAssertFalse(try fixture.preview(service: service)[0].canSelect)
  }

  func testAssociationIdentityChangesReplacePositiveProofWithUnknown() throws {
    for scenario in ["branch", "common", "marker", "repository", "claimBranch", "claimWorktree", "grants"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      var claim = try registerWork(
        in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished", worktreePath: fixture.checkout.path)
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      XCTAssertEqual(service.associations(items: [claim], workspaces: [fixture.workspace])[claim.id], .worktree([claim.worktreePath!]))
      let native = service.capture
      service.capture = { query in
        let output = try native(query)
        if canonicalPath(query.directory.url) == canonicalPath(fixture.checkout) {
          if scenario == "branch", query.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
            return SubprocessOutput(status: 0, standardOutput: Data("refs/heads/feature/changed\n".utf8), standardError: Data())
          }
          if scenario == "common", query.arguments.contains("--git-common-dir") {
            return SubprocessOutput(status: 0, standardOutput: Data((fixture.directory.path + "\n").utf8), standardError: Data())
          }
          if scenario == "marker", query.arguments.contains("--git-common-dir") {
            try FileManager.default.setAttributes(
              [.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: fixture.checkout.appendingPathComponent(".git").path)
          }
        }
        return output
      }
      if scenario == "repository" { claim.repositoryPath = fixture.directory.path }
      if scenario == "claimBranch" { claim.branch = "feature/changed" }
      if scenario == "claimWorktree" { claim.worktreePath = fixture.repository.path }
      XCTAssertEqual(
        service.associations(items: [claim], workspaces: scenario == "grants" ? [] : [fixture.workspace])[claim.id], .unknown, scenario)
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    }
  }

  func testExactOwnerIDsExcludeUnrelatedAndByteDistinctMetadata() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["branch", "é"], at: fixture.repository)
    try runGit(["worktree", "add", fixture.checkout.path, "é"], at: fixture.repository)
    let exact = try registerWork(
      in: fixture.store, sessionID: "exact", repositoryPath: fixture.repository.path, branch: "é", worktreePath: fixture.checkout.path)
    let otherBranch = try registerWork(
      in: fixture.store, sessionID: "branch", repositoryPath: fixture.repository.path, branch: "feature/other")
    let otherRepo = try registerWork(in: fixture.store, sessionID: "repo", repositoryPath: fixture.directory.path, branch: "é")
    let otherCheckout = try registerWork(
      in: fixture.store, sessionID: "checkout", repositoryPath: fixture.repository.path, branch: "é", worktreePath: fixture.repository.path)
    let otherBytes = try registerWork(in: fixture.store, sessionID: "bytes", repositoryPath: fixture.repository.path, branch: "e\u{301}")
    var malformed = otherRepo
    malformed.repositoryPath = "relative"
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: fixture.repository.path, branch: "é")],
      items: [exact, otherBranch, otherRepo, otherCheckout, otherBytes, malformed], workspaces: [fixture.workspace])
    let worktree = try XCTUnwrap(candidates.first { $0.kind == .worktree })
    XCTAssertEqual(worktree.owners.map(\.id), [exact.id])
    XCTAssertEqual(worktree.owners.map { Data($0.branch.utf8) }, [Data("é".utf8)])
    XCTAssertEqual(Set(candidates.first { $0.kind == .branch }!.owners.map(\.id)), [exact.id, otherCheckout.id])
  }

  func testNonDefaultMainCheckoutAndAbsentBaseDiagnostics() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["checkout", "feature/finished"], at: fixture.repository)
    var candidate = try XCTUnwrap(try fixture.preview().first)
    XCTAssertEqual(candidate.blockers, ["Checked out in the main working directory."])
    try runGit(["branch", "-D", "main"], at: fixture.repository)
    candidate = try XCTUnwrap(try fixture.preview().first)
    XCTAssertEqual(
      candidate.blockers, ["Checked out in the main working directory.", "No verified origin default branch or local main/master base."])
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
    XCTAssertTrue(try fixture.branchExists())
  }

  func testParserAcceptanceAndAuthorizedAliasOverlapThroughService() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let branch = "feature/\u{301}literal\u{2028}name"
    try runGit(["branch", branch], at: fixture.repository)
    try runGit(["worktree", "add", fixture.checkout.path, branch], at: fixture.repository)
    let head = String(repeating: "b", count: 64)
    let records = try LocalGitMaintenance.parseWorktrees(
      "worktree /tmp/main\0HEAD \(head)\0branch refs/heads/x\0\0worktree /tmp/bare\0bare\0\0worktree /tmp/linked\0HEAD \(head)\0detached\0locked reason\0prunable reason\0\0"
    )
    XCTAssertEqual(records[0].head, head)
    XCTAssertTrue(records[1].isBare)
    XCTAssertTrue(records[2].isLocked)
    XCTAssertTrue(records[2].isPrunable)
    XCTAssertThrowsError(try LocalGitMaintenance.parseWorktrees("worktree /tmp/bare\0bare\0\0")) {
      XCTAssertEqual($0.localizedDescription, "No unique main checkout in worktree inventory.")
    }
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.repository)
    var broad = fixture.workspace
    broad.aliases = [fixture.directory.appendingPathComponent("selected-alias").path]
    try FileManager.default.createSymbolicLink(atPath: broad.aliases[0], withDestinationPath: fixture.directory.path)
    let nested = WorkspaceRoot(id: "nested", path: canonicalPath(fixture.repository), name: "Nested", addedAt: fixtureRuntime.now())
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: broad.aliases[0] + "/repo", branch: branch)], items: [], workspaces: [nested, broad])
    XCTAssertEqual(candidates.count, 2)
    XCTAssertTrue(candidates.allSatisfy(\.canSelect))
    XCTAssertTrue(candidates.allSatisfy { $0.branch.map { Data($0.utf8) } == Data(branch.utf8) })
  }

  func testNativeHookAndFSMonitorSentinelsStayIdle() throws {
    for hook in ["reference-transaction", "fsmonitor"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      let sentinel = fixture.directory.appendingPathComponent("ran")
      let script = fixture.directory.appendingPathComponent("sentinel-hook")
      try Data("#!/bin/sh\n: > '\(sentinel.path)'\nexit 0\n".utf8).write(to: script)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
      if hook == "reference-transaction" {
        try FileManager.default.createDirectory(at: fixture.directory.appendingPathComponent("hooks"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: script, to: fixture.directory.appendingPathComponent("hooks/reference-transaction"))
        try runGit(["config", "core.hooksPath", fixture.directory.appendingPathComponent("hooks").path], at: fixture.repository)
        let candidate = try XCTUnwrap(try fixture.preview().first)
        XCTAssertEqual(
          LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).map(\.succeeded), [true])
        XCTAssertFalse(try fixture.branchExists())
      } else {
        try fixture.addCheckout()
        try runGit(["config", "core.fsmonitor", script.path], at: fixture.repository)
        let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
        XCTAssertTrue(candidate.canSelect)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), hook)
    }
  }
}
