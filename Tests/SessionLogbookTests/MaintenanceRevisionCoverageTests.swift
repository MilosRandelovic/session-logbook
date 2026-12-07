import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class MaintenanceRevisionCoverageTests: XCTestCase {
  func testFinalWorktreeEvidenceRefusesEachChangedReviewedValueAndKeepsStableControls() throws {
    for scenario in ["attached", "detached", "head", "detached-commit", "branch", "base-head", "base-reference", "missing-target"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      if scenario == "detached" || scenario == "detached-commit" {
        try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
      } else {
        try fixture.addCheckout()
      }
      try runGit(["branch", "feature/alternate"], at: fixture.repository)
      try runGit(["update-ref", "refs/remotes/origin/control", "HEAD"], at: fixture.repository)
      let owner = try registerWork(
        in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished", worktreePath: fixture.checkout.path)
      let candidate = try XCTUnwrap(try fixture.preview(branch: nil).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect, "\(scenario): \(candidate.blockers)")
      let administration = try XCTUnwrap(candidate.worktreeCheckout).administration.url
      let final = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.beforeFinalProof = { _ in
        switch scenario {
        case "head", "detached-commit": try runGit(["commit", "--allow-empty", "-m", "Clean final commit"], at: fixture.checkout)
        case "branch": try runGit(["switch", "feature/alternate"], at: fixture.checkout)
        case "base-head":
          let next = GitOutput.line(
            from: String(
              decoding: try fixtureGit(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Advance base"], at: fixture.repository),
              as: UTF8.self))
          try runGit(["update-ref", "refs/heads/main", next], at: fixture.repository)
        case "base-reference":
          try runGit(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/control"], at: fixture.repository)
        default: break
        }
        XCTAssertTrue(try fixtureGit(["status", "--porcelain"], at: fixture.checkout).isEmpty)
        final.set(Date(timeIntervalSince1970: 1))
      }
      service.capture = { query in
        let output = try native(query)
        if scenario == "missing-target", final().timeIntervalSince1970 == 1, query.arguments == ["worktree", "list", "--porcelain", "-z"] {
          let text = String(decoding: output.standardOutput, as: UTF8.self)
          let main = text.components(separatedBy: "\0\0")[0] + "\0\0"
          return SubprocessOutput(status: 0, standardOutput: Data(main.utf8), standardError: Data())
        }
        return output
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
      let stable = scenario == "attached" || scenario == "detached"
      XCTAssertEqual(final().timeIntervalSince1970, 1)
      XCTAssertEqual(result.succeeded, stable, scenario)
      XCTAssertEqual(
        result.message,
        stable ? "Removed worktree; branch retained unless separately selected." : "Worktree HEAD, branch, or base changed since review.",
        scenario)
      XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.checkout.path), !stable, scenario)
      if !stable {
        XCTAssertFalse(try Data(contentsOf: administration.appendingPathComponent("HEAD")).isEmpty)
        XCTAssertFalse(try Data(contentsOf: administration.appendingPathComponent("logs/HEAD")).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.appendingPathComponent("README.md").path))
      }
      XCTAssertTrue(try fixture.branchExists())
      XCTAssertEqual(try fixture.store.list(), [owner])
    }
  }

  func testFinalDetachedPreservationRechecksStableHeadAgainstFinalBase() throws {
    for preserved in [true, false] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
      let candidate = try XCTUnwrap(try fixture.preview(branch: nil).first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect)
      let administration = try XCTUnwrap(candidate.worktreeCheckout).administration.url
      let final = TestDateProvider(Date(timeIntervalSince1970: 0))
      let queried = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.beforeFinalProof = { _ in final.set(Date(timeIntervalSince1970: 1)) }
      service.capture = { query in
        let output = try native(query)
        if final().timeIntervalSince1970 == 1, query.arguments.first == "merge-base" {
          queried.set(Date(timeIntervalSince1970: 1))
          XCTAssertEqual(query.arguments, ["merge-base", "--is-ancestor", candidate.head, try XCTUnwrap(candidate.baseHead)])
          return preserved ? output : SubprocessOutput(status: 1, standardOutput: Data(), standardError: Data())
        }
        return output
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
      XCTAssertEqual(queried().timeIntervalSince1970, 1)
      XCTAssertEqual(result.succeeded, preserved)
      if !preserved {
        XCTAssertEqual(result.message, "Detached commit preservation cannot be verified at removal.")
        XCTAssertFalse(try Data(contentsOf: administration.appendingPathComponent("HEAD")).isEmpty)
        XCTAssertFalse(try Data(contentsOf: administration.appendingPathComponent("logs/HEAD")).isEmpty)
      }
      XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.checkout.path), !preserved)
    }
  }

  func testSelectedCheckoutRootEqualityUsesAuthorizedNativeMarker() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    let marker = try Data(contentsOf: fixture.repository.appendingPathComponent(".git/HEAD"))
    let file = try Data(contentsOf: fixture.repository.appendingPathComponent("README.md"))
    XCTAssertTrue(try XCTUnwrap(try fixture.preview().first).canSelect)
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    let queried = TestDateProvider(Date(timeIntervalSince1970: 0))
    service.capture = { query in
      let output = try native(query)
      if query.arguments == ["rev-parse", "--show-toplevel"] {
        queried.set(Date(timeIntervalSince1970: 1))
        return SubprocessOutput(status: 0, standardOutput: Data((fixture.directory.path + "\n").utf8), standardError: Data())
      }
      return output
    }
    let blocked = try XCTUnwrap(try fixture.preview(service: service).first)
    XCTAssertEqual(queried().timeIntervalSince1970, 1)
    XCTAssertFalse(blocked.canSelect)
    XCTAssertEqual(blocked.blockers, ["The selected path is not a repository checkout root."])
    XCTAssertEqual(try Data(contentsOf: fixture.repository.appendingPathComponent(".git/HEAD")), marker)
    XCTAssertEqual(try Data(contentsOf: fixture.repository.appendingPathComponent("README.md")), file)
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testRepeatedAdministrativeBindingRejectsOnlyChangedReportedPath() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let other = fixture.directory.appendingPathComponent("other")
    try runGit(["worktree", "add", "-b", "feature/other", other.path, "main"], at: fixture.repository)
    let alternate = GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: other), as: UTF8.self))
    let retained = try OwnedDirectory.open(path: alternate)
    let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    let checkout = try XCTUnwrap(candidate.worktreeCheckout)
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).associations(items: [owner], workspaces: [fixture.workspace])[owner.id],
      .worktree([canonicalPath(fixture.checkout)]))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    let queries = TestDateProvider(Date(timeIntervalSince1970: 0))
    service.capture = { query in
      let output = try native(query)
      if macOSRootAlias(query.directory.url.path) == macOSRootAlias(fixture.checkout.path),
        query.arguments == ["rev-parse", "--absolute-git-dir"]
      {
        queries.set(queries().addingTimeInterval(1))
        if queries().timeIntervalSince1970 == 2 {
          return SubprocessOutput(status: 0, standardOutput: Data((alternate + "\n").utf8), standardError: Data())
        }
      }
      return output
    }
    XCTAssertEqual(service.associations(items: [owner], workspaces: [fixture.workspace])[owner.id], .unknown)
    XCTAssertEqual(queries().timeIntervalSince1970, 2)
    XCTAssertTrue(retained.matchesCurrentPath)
    XCTAssertTrue(checkout.administration.matchesCurrentPath)
    XCTAssertTrue(checkout.ancestors.allSatisfy { $0.matchesCurrentPath })
    XCTAssertEqual(GitCheckoutDiscovery.metadataSnapshot(try XCTUnwrap(try checkout.directory.information(named: ".git"))), checkout.marker)
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testInitialCumulativeRetainedProofBoundaryBeforeSecondRemoval() throws {
    for nestedSecond in [false, true] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let aliasParent = fixture.directory.appendingPathComponent("aliases")
      try FileManager.default.createDirectory(at: aliasParent, withIntermediateDirectories: true)
      let second = fixture.directory.appendingPathComponent(nestedSecond ? "parent/second" : "second")
      try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
      try runGit(["branch", "feature/second"], at: fixture.repository)
      try runGit(["worktree", "add", second.path, "feature/second"], at: fixture.repository)
      for index in 0..<127 {
        let alias = aliasParent.appendingPathComponent("alias-\(index)")
        _ = try registerWork(in: fixture.store, sessionID: "alias-\(index)", repositoryPath: alias.path, branch: "feature/finished")
      }
      _ = try registerWork(in: fixture.store, sessionID: "second", repositoryPath: second.path, branch: "feature/second")
      for index in 0..<127 {
        try FileManager.default.createSymbolicLink(
          at: aliasParent.appendingPathComponent("alias-\(index)"), withDestinationURL: fixture.checkout)
      }
      let owners = try fixture.store.list()
      let firstCandidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
      let secondCandidate = try XCTUnwrap(try fixture.preview(branch: "feature/second").first { $0.kind == .worktree })
      XCTAssertTrue(firstCandidate.canSelect && secondCandidate.canSelect)
      let removals = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments.starts(with: ["worktree", "remove"]) { removals.set(removals().addingTimeInterval(1)) }
        return try native(query)
      }
      let results = service.execute(selected: [firstCandidate, secondCandidate], store: fixture.store)
      XCTAssertEqual(results.map(\.succeeded), [true, !nestedSecond])
      XCTAssertEqual(removals().timeIntervalSince1970, nestedSecond ? 1 : 2)
      XCTAssertEqual(
        results.last?.message,
        nestedSecond
          ? "Cleanup ownership proof exceeded its resource limit." : "Removed worktree; branch retained unless separately selected.")
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
      XCTAssertEqual(FileManager.default.fileExists(atPath: second.path), nestedSecond)
      XCTAssertTrue(try fixture.branchExists())
      XCTAssertTrue(try fixture.branchExists("feature/second"))
      XCTAssertEqual(try fixture.store.list(), owners)
    }
  }

  func testInitiallyBlockedSelectionDoesNotReinspectOrMutate() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "main")
    let candidate = try XCTUnwrap(try fixture.preview(branch: "main").first)
    XCTAssertFalse(candidate.canSelect)
    let inspected = TestDateProvider(Date(timeIntervalSince1970: 0))
    let mutated = TestDateProvider(Date(timeIntervalSince1970: 0))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    service.capture = { query in
      inspected.set(Date(timeIntervalSince1970: 1))
      return try native(query)
    }
    service.beforeMutation = { _ in mutated.set(Date(timeIntervalSince1970: 1)) }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Blocked cleanup selection.")
    XCTAssertEqual(inspected().timeIntervalSince1970, 0)
    XCTAssertEqual(mutated().timeIntervalSince1970, 0)
    XCTAssertTrue(try fixture.branchExists("main"))
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testTargetRegularMarkerChangeAloneIsRefusedByBindingCheckBeforeRemoval() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
    let checkout = try XCTUnwrap(candidate.worktreeCheckout)
    let marker = fixture.checkout.appendingPathComponent(".git")
    let bytes = try Data(contentsOf: marker)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: marker.path)
    XCTAssertTrue(checkout.directory.matchesCurrentPath)
    XCTAssertTrue(checkout.administration.matchesCurrentPath)
    XCTAssertEqual(try Data(contentsOf: marker), bytes)
    let finalProof = TestDateProvider(Date(timeIntervalSince1970: 0))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeFinalProof = { _ in finalProof.set(Date(timeIntervalSince1970: 1)) }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Worktree ancestry or Git marker changed.")
    XCTAssertEqual(finalProof().timeIntervalSince1970, 0)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertTrue(try fixture.branchExists())
  }

  func testOnlyAliasParentReplacementAfterRemovalRefusesBranchDeletion() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let canonicalParent = fixture.directory.appendingPathComponent("canonical-parent")
    let aliasParent = fixture.directory.appendingPathComponent("alias-parent")
    for parent in [canonicalParent, aliasParent] { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
    let checkout = canonicalParent.appendingPathComponent("linked")
    try runGit(["worktree", "add", checkout.path, "feature/finished"], at: fixture.repository)
    let alias = aliasParent.appendingPathComponent("alias")
    let owner = try registerWork(in: fixture.store, repositoryPath: alias.path, branch: "feature/finished", worktreePath: alias.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
    let oldParent = try OwnedDirectory.open(path: aliasParent.path)
    let canonical = try OwnedDirectory.open(path: canonicalParent.path)
    let marker = GitCheckoutDiscovery.metadataSnapshot(try XCTUnwrap(try oldParent.information(named: "alias")))
    let candidates = try fixture.preview()
    XCTAssertTrue(candidates.allSatisfy { $0.canSelect && $0.owners == [owner] })
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { candidate in
      guard candidate.kind == .branch else { return }
      XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.path))
      try FileManager.default.moveItem(at: aliasParent, to: fixture.directory.appendingPathComponent("retained-alias-parent"))
      try FileManager.default.createDirectory(at: aliasParent, withIntermediateDirectories: true)
      observed.set(Date(timeIntervalSince1970: 1))
    }
    let results = service.execute(selected: candidates, store: fixture.store)
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertEqual(results.map(\.succeeded), [true, false])
    XCTAssertEqual(results.last?.message, "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertFalse(oldParent.matchesCurrentPath)
    XCTAssertTrue(canonical.matchesCurrentPath)
    XCTAssertEqual(GitCheckoutDiscovery.metadataSnapshot(try XCTUnwrap(try oldParent.information(named: "alias"))), marker)
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertEqual(try fixture.store.list(), [owner])
  }

  func testDirectSurvivingParentAcceptsStableAndRefusesOnlyParentReplacement() throws {
    for replace in [false, true] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      let parent = fixture.directory.appendingPathComponent("checkout-parent")
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      let checkout = parent.appendingPathComponent("linked")
      try runGit(["worktree", "add", checkout.path, "feature/finished"], at: fixture.repository)
      let owner = try registerWork(in: fixture.store, repositoryPath: checkout.path, branch: "feature/finished")
      let ownedParent = try OwnedDirectory.open(path: parent.path)
      let candidates = try fixture.preview()
      XCTAssertTrue(candidates.allSatisfy { $0.canSelect && $0.owners == [owner] })
      let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.beforeMutation = { candidate in
        guard candidate.kind == .branch else { return }
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.path))
        if replace {
          try FileManager.default.moveItem(at: parent, to: fixture.directory.appendingPathComponent("retained-parent"))
          try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        observed.set(Date(timeIntervalSince1970: 1))
      }
      let results = service.execute(selected: candidates, store: fixture.store)
      XCTAssertEqual(observed().timeIntervalSince1970, 1)
      XCTAssertEqual(results.map(\.succeeded), [true, !replace])
      if replace { XCTAssertEqual(results.last?.message, "Local state changed or is blocked; reopen Clean Up to review it.") }
      XCTAssertEqual(ownedParent.matchesCurrentPath, !replace)
      XCTAssertEqual(try fixture.branchExists(), replace)
      XCTAssertEqual(try fixture.store.list(), [owner])
    }
  }

  func testRetainedProofBoundaryAccepts256AndRefusesExcessBeforeNativeRemoval() throws {
    for aliasCount in [127, 128] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      let canonicalParent = fixture.directory.appendingPathComponent("canonical-parent")
      let aliasParent = fixture.directory.appendingPathComponent("alias-parent")
      for parent in [canonicalParent, aliasParent] {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      }
      let checkout = canonicalParent.appendingPathComponent("linked")
      try runGit(["worktree", "add", checkout.path, "feature/finished"], at: fixture.repository)
      for index in 0..<aliasCount {
        let alias = aliasParent.appendingPathComponent("alias-\(index)")
        _ = try registerWork(
          in: fixture.store, sessionID: "alias-\(index)", repositoryPath: alias.path, branch: "feature/finished", worktreePath: alias.path)
      }
      for index in 0..<aliasCount {
        let alias = aliasParent.appendingPathComponent("alias-\(index)")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
      }
      let owners = try fixture.store.list()
      let candidate = try XCTUnwrap(try fixture.preview().first { $0.kind == .worktree })
      XCTAssertTrue(candidate.canSelect)
      XCTAssertEqual(candidate.owners.count, aliasCount)
      let removed = TestDateProvider(Date(timeIntervalSince1970: 0))
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      let native = service.capture
      service.capture = { query in
        if query.arguments.starts(with: ["worktree", "remove"]) { removed.set(Date(timeIntervalSince1970: 1)) }
        return try native(query)
      }
      let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
      XCTAssertEqual(result.succeeded, aliasCount == 127)
      XCTAssertEqual(removed().timeIntervalSince1970, aliasCount == 127 ? 1 : 0)
      XCTAssertEqual(
        result.message,
        aliasCount == 127
          ? "Removed worktree; branch retained unless separately selected." : "Cleanup ownership proof exceeded its resource limit.")
      XCTAssertEqual(FileManager.default.fileExists(atPath: checkout.path), aliasCount == 128)
      XCTAssertTrue(try fixture.branchExists())
      XCTAssertEqual(try fixture.store.list(), owners)
    }
  }

  func testOnlyFinalBaseHeadChangeRefusesStillIntegratedBranch() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let next = GitOutput.line(
      from: String(
        decoding: try fixtureGit(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Advance final base"], at: fixture.repository),
        as: UTF8.self))
    let candidate = try XCTUnwrap(try fixture.preview().first)
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeFinalProof = { _ in
      try runGit(["update-ref", "refs/heads/main", next], at: fixture.repository)
      observed.set(Date(timeIntervalSince1970: 1))
    }
    let result = try XCTUnwrap(service.execute(selected: [candidate], store: fixture.store).first)
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertFalse(result.succeeded)
    XCTAssertEqual(result.message, "Branch is checked out or its integration proof changed.")
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertNotEqual(
      GitOutput.line(from: String(decoding: try fixtureGit(["rev-parse", "main"], at: fixture.repository), as: UTF8.self)),
      candidate.baseHead)
    XCTAssertEqual(
      try captureFixtureGit(
        ["merge-base", "--is-ancestor", candidate.head, "main"], directory: OwnedDirectory.open(path: fixture.repository.path)
      ).status, 0)
  }

  func testExplicitSelectedChildAliasAssociationPreservesRecordedSpelling() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let alias = fixture.directory.appendingPathComponent("selected-child")
    let owner = try registerWork(
      in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished", worktreePath: alias.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.checkout)
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).associations(items: [owner], workspaces: [fixture.workspace])[owner.id],
      .worktree([alias.path]))
    XCTAssertEqual(LocalGitMaintenance(runtime: fixtureRuntime).associations(items: [owner], workspaces: [])[owner.id], .unknown)
    try FileManager.default.removeItem(at: alias)
    let outside = try makeTemporaryDirectory(prefix: "UnselectedAlias")
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).associations(items: [owner], workspaces: [fixture.workspace])[owner.id], .unknown)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertTrue(try fixture.branchExists())
  }

  func testExplicitDetachedPathSelectsOnlyOneOfTwoCheckouts() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let other = fixture.directory.appendingPathComponent("other")
    for checkout in [fixture.checkout, other] {
      try runGit(["worktree", "add", "--detach", checkout.path, "main"], at: fixture.repository)
    }
    for checkout in [fixture.checkout, other] {
      let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: fixture.repository.path, worktreePath: checkout.path)], items: [],
        workspaces: [fixture.workspace])
      XCTAssertEqual(candidates.count, 1)
      let candidate = try XCTUnwrap(candidates.first)
      XCTAssertEqual(candidate.kind, .worktree)
      XCTAssertNil(candidate.branch)
      XCTAssertEqual(candidate.path, canonicalPath(checkout))
      XCTAssertEqual(
        candidate.id,
        "worktree:\(Data(canonicalPath(fixture.repository).utf8).base64EncodedString()):\(Data(canonicalPath(checkout).utf8).base64EncodedString())"
      )
      XCTAssertTrue(candidate.canSelect)
      if checkout == fixture.checkout {
        XCTAssertEqual(
          LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: candidates, store: fixture.store).map(\.succeeded), [true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(try fixture.branchExists("main"))
      }
    }
  }

  func testRequestedLinkedMarkerChangeAloneRefusesBranchDeletion() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["worktree", "add", "-b", "feature/source", fixture.checkout.path, "main"], at: fixture.repository)
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: fixture.checkout.path, branch: "feature/finished")], items: [],
      workspaces: [fixture.workspace])
    let candidate = try XCTUnwrap(candidates.first)
    XCTAssertTrue(candidate.canSelect)
    let requested = try XCTUnwrap(candidate.requestedCheckout)
    let marker = fixture.checkout.appendingPathComponent(".git")
    let bytes = try Data(contentsOf: marker)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: marker.path)
    XCTAssertTrue(requested.directory.matchesCurrentPath)
    XCTAssertTrue(requested.administration.matchesCurrentPath)
    XCTAssertEqual(try Data(contentsOf: marker), bytes)
    XCTAssertNoThrow(
      try XCTUnwrap(candidate.repositoryCheckout).verifyBinding(),
      "The repository proof still verifies, so the refusal comes from the requested checkout")
    XCTAssertNil(candidate.worktreeCheckout)
    let result = try XCTUnwrap(LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: candidates, store: fixture.store).first)
    XCTAssertEqual(result.message, "Worktree ancestry or Git marker changed.")
    XCTAssertFalse(result.succeeded)
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
  }

  func testMalformedExplicitWorktreeExcludesWholeClaimInVerifiedAndFallbackOwners() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    for malformed in ["relative", fixture.checkout.path + "\0suffix"] {
      var invalid = owner
      invalid.worktreePath = malformed
      for roots in [[fixture.workspace], []] {
        let candidate = try XCTUnwrap(
          try LocalGitMaintenance(runtime: fixtureRuntime).preview(
            targets: [CleanupTarget(repositoryPath: fixture.repository.path, branch: owner.branch)], items: [owner, invalid],
            workspaces: roots
          ).first)
        XCTAssertEqual(candidate.ownershipIsVerified, !roots.isEmpty)
        XCTAssertEqual(candidate.owners, [owner], "\(malformed), \(roots)")
      }
    }
  }

  func testMainMarkerChangeDuringLinkedAssociationWithStableLinkedMarkerIsUnknown() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    let linked = try OwnedDirectory.open(path: fixture.checkout.path)
    let marker = try XCTUnwrap(try linked.information(named: ".git"))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    XCTAssertEqual(
      service.associations(items: [owner], workspaces: [fixture.workspace])[owner.id], .worktree([canonicalPath(fixture.checkout)]))
    let native = service.capture
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    service.capture = { query in
      let output = try native(query)
      if query.directory.url.path == linked.url.path, query.arguments == ["symbolic-ref", "--quiet", "HEAD"] {
        observed.set(Date(timeIntervalSince1970: 1))
        try FileManager.default.setAttributes(
          [.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: fixture.repository.appendingPathComponent(".git").path)
      }
      return output
    }
    XCTAssertEqual(service.associations(items: [owner], workspaces: [fixture.workspace])[owner.id], .unknown)
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertEqual(
      GitCheckoutDiscovery.metadataSnapshot(try XCTUnwrap(try linked.information(named: ".git"))),
      GitCheckoutDiscovery.metadataSnapshot(marker))
    XCTAssertTrue(linked.matchesCurrentPath)
  }

  func testMasterFallbackDetachedNoBaseAndOperationalIntegrationClassification() throws {
    for scenario in ["master", "no-base", "operational"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      if scenario == "master" { try runGit(["branch", "-m", "main", "master"], at: fixture.repository) }
      if scenario == "no-base" {
        try runGit(["worktree", "add", "--detach", fixture.checkout.path, "main"], at: fixture.repository)
        try runGit(["branch", "-m", "main", "trunk"], at: fixture.repository)
      }
      if scenario == "operational" {
        let native = service.capture
        service.capture = { query in
          if query.arguments.first == "merge-base" {
            return SubprocessOutput(status: 128, standardOutput: Data(), standardError: Data("fatal integration fixture".utf8))
          }
          return try native(query)
        }
      }
      let candidates = try fixture.preview(branch: scenario == "no-base" ? nil : "feature/finished", service: service)
      let candidate = try XCTUnwrap(candidates.first { scenario != "no-base" || $0.kind == .worktree })
      switch scenario {
      case "master":
        XCTAssertEqual(candidate.baseReference, "refs/heads/master")
        XCTAssertEqual(candidate.blockers, [])
        XCTAssertEqual(service.execute(selected: [candidate], store: fixture.store).map(\.succeeded), [true])
        XCTAssertFalse(try fixture.branchExists())
      case "no-base":
        XCTAssertEqual(candidate.blockers, ["Detached commit preservation cannot be verified."])
        XCTAssertEqual(service.execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
      default:
        XCTAssertEqual(candidate.blockers, ["Could not prove branch integration: fatal integration fixture"])
        XCTAssertEqual(service.execute(selected: [candidate], store: fixture.store).map(\.succeeded), [false])
        XCTAssertTrue(try fixture.branchExists())
      }
    }
  }

  func testRestoredSelectedChildAliasesRetainExactOwnersAndExcludeEscapingAlias() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let alias = fixture.directory.appendingPathComponent("alias")
    let owner = try registerWork(in: fixture.store, repositoryPath: alias.path, branch: "feature/finished", worktreePath: alias.path)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.checkout)
    let outside = try makeTemporaryDirectory(prefix: "EscapingMaintenance")
    defer { try? FileManager.default.removeItem(at: outside) }
    let escape = fixture.directory.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)
    var escaping = owner
    escaping.repositoryPath = escape.path
    escaping.worktreePath = escape.path
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: fixture.repository.path, branch: owner.branch)], items: [owner, escaping],
      workspaces: [fixture.workspace])
    XCTAssertEqual(candidates.count, 2)
    XCTAssertTrue(candidates.allSatisfy { $0.owners == [owner] })
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    service.beforeMutation = { _ in _ = try fixture.store.update(id: owner.id, summary: "Changed alias owner") }
    let results = service.execute(selected: candidates, store: fixture.store)
    XCTAssertEqual(results.map(\.succeeded), [false, false])
    XCTAssertTrue(results.allSatisfy { $0.message == "Local state changed or is blocked; reopen Clean Up to review it." })
    XCTAssertTrue(try fixture.branchExists())
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    XCTAssertEqual(try fixture.store.list().map(\.id), [owner.id])
  }

  func testExplicitAliasedTargetSelectsExactlyOneCheckout() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let other = fixture.directory.appendingPathComponent("other")
    try runGit(["worktree", "add", "--force", other.path, "feature/finished"], at: fixture.repository)
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.checkout)
    let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
      targets: [CleanupTarget(repositoryPath: fixture.repository.path, worktreePath: alias.path)], items: [],
      workspaces: [fixture.workspace])
    XCTAssertEqual(candidates.map(\.path), [canonicalPath(fixture.checkout)])
    XCTAssertEqual(candidates.map(\.kind), [.worktree])
    XCTAssertEqual(
      LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: candidates, store: fixture.store).map(\.succeeded), [true])
    XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    XCTAssertTrue(try fixture.branchExists())
  }

  func testAliasOwnersSurviveOwnBatchRemovalButRejectChangedProofOrOwners() throws {
    for scenario in ["stable", "new-owner", "changed-owner", "retargeted", "replaced"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      try fixture.addCheckout()
      let alias = fixture.directory.appendingPathComponent("alias")
      let owner = try registerWork(in: fixture.store, repositoryPath: alias.path, branch: "feature/finished", worktreePath: alias.path)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.checkout)
      let snapshot = try fixture.store.snapshot()
      let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [CleanupTarget(repositoryPath: alias.path, branch: owner.branch)], items: snapshot.items, workspaces: snapshot.workspaces)
      XCTAssertEqual(candidates.count, 2)
      XCTAssertTrue(candidates.allSatisfy { $0.canSelect && $0.owners == [owner] })
      var service = LocalGitMaintenance(runtime: fixtureRuntime)
      service.beforeMutation = { candidate in
        guard candidate.kind == .branch else { return }
        switch scenario {
        case "new-owner":
          _ = try registerWork(in: fixture.store, sessionID: "new", repositoryPath: fixture.repository.path, branch: owner.branch)
        case "changed-owner": _ = try fixture.store.update(id: owner.id, summary: "Changed after removal")
        case "retargeted":
          try FileManager.default.removeItem(at: alias)
          try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.repository)
        case "replaced":
          try FileManager.default.moveItem(at: alias, to: fixture.directory.appendingPathComponent("old-alias"))
          try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.checkout)
        default: break
        }
      }
      let results = service.execute(selected: candidates.reversed(), store: fixture.store)
      XCTAssertEqual(results.map(\.succeeded), [true, scenario == "stable"], scenario)
      if scenario != "stable" {
        XCTAssertEqual(results.last?.message, "Local state changed or is blocked; reopen Clean Up to review it.", scenario)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.checkout.path))
      XCTAssertEqual(try fixture.branchExists(), scenario != "stable")
      XCTAssertTrue(try fixture.store.list().contains { $0.id == owner.id })
    }
  }

  func testPerCheckoutAdministrationReplacementRefusesWithoutChangingCheckoutOrCommonDirectory() throws {
    for requestedSource in [false, true] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      if requestedSource {
        try runGit(["worktree", "add", "-b", "feature/source", fixture.checkout.path, "main"], at: fixture.repository)
      } else {
        try fixture.addCheckout()
      }
      let candidates = try LocalGitMaintenance(runtime: fixtureRuntime).preview(
        targets: [
          CleanupTarget(repositoryPath: requestedSource ? fixture.checkout.path : fixture.repository.path, branch: "feature/finished")
        ], items: [], workspaces: [fixture.workspace])
      let candidate = try XCTUnwrap(candidates.first { $0.kind == (requestedSource ? .branch : .worktree) })
      XCTAssertTrue(candidate.canSelect)
      let checkout = try XCTUnwrap(requestedSource ? candidate.requestedCheckout : candidate.worktreeCheckout)
      let marker = try Data(contentsOf: fixture.checkout.appendingPathComponent(".git"))
      let administration = checkout.administration.url
      let moved = fixture.directory.appendingPathComponent("old-administration")
      try FileManager.default.moveItem(at: administration, to: moved)
      try FileManager.default.copyItem(at: moved, to: administration)
      XCTAssertFalse(checkout.administration.matchesCurrentPath)
      XCTAssertFalse(checkout.administration.hasSameIdentity(as: try OwnedDirectory.open(path: administration.path)))
      XCTAssertTrue(checkout.directory.matchesCurrentPath)
      XCTAssertTrue(try XCTUnwrap(candidate.administration).matchesCurrentPath)
      XCTAssertEqual(try Data(contentsOf: fixture.checkout.appendingPathComponent(".git")), marker)
      if requestedSource {
        XCTAssertNoThrow(
          try XCTUnwrap(candidate.repositoryCheckout).verifyBinding(),
          "The repository proof still verifies, so the refusal comes from the requested checkout")
        XCTAssertNil(candidate.worktreeCheckout)
      }
      let result = try XCTUnwrap(LocalGitMaintenance(runtime: fixtureRuntime).execute(selected: [candidate], store: fixture.store).first)
      XCTAssertFalse(result.succeeded)
      XCTAssertEqual(
        result.message,
        requestedSource ? "Worktree ancestry or Git marker changed." : "Local paths changed since review; reopen Clean Up to inspect them.")
      XCTAssertTrue(try fixture.branchExists())
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.checkout.path))
    }
  }

  func testAssociationRejectsAdministrativeDirectoryReplacementDuringProof() throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try fixture.addCheckout()
    let owner = try registerWork(in: fixture.store, repositoryPath: fixture.repository.path, branch: "feature/finished")
    let administration = URL(
      fileURLWithPath: GitOutput.line(
        from: String(decoding: try fixtureGit(["rev-parse", "--absolute-git-dir"], at: fixture.checkout), as: UTF8.self)))
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let native = service.capture
    let checkout = try OwnedDirectory.open(path: fixture.checkout.path)
    let common = try OwnedDirectory.open(path: fixture.repository.appendingPathComponent(".git").path)
    let priorAdministration = try OwnedDirectory.open(path: administration.path)
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    service.capture = { query in
      let output = try native(query)
      if macOSRootAlias(query.directory.url.path) == macOSRootAlias(fixture.checkout.path),
        query.arguments == ["symbolic-ref", "--quiet", "HEAD"], observed().timeIntervalSince1970 == 0
      {
        observed.set(Date(timeIntervalSince1970: 1))
        let moved = fixture.directory.appendingPathComponent("old-administration")
        try FileManager.default.moveItem(at: administration, to: moved)
        try FileManager.default.copyItem(at: moved, to: administration)
      }
      return output
    }
    XCTAssertEqual(service.associations(items: [owner], workspaces: [fixture.workspace])[owner.id], .unknown)
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertTrue(checkout.matchesCurrentPath)
    XCTAssertTrue(common.matchesCurrentPath)
    XCTAssertFalse(priorAdministration.matchesCurrentPath)
    XCTAssertFalse(priorAdministration.hasSameIdentity(as: try OwnedDirectory.open(path: administration.path)))
    XCTAssertTrue(try fixture.branchExists())
  }

  func testSameBranchResultsDistinguishRepositoriesOnSuccessAndRefusal() throws {
    let first = try MaintenanceFixture()
    let second = try MaintenanceFixture()
    defer {
      first.clean();
      second.clean()
    }
    var service = LocalGitMaintenance(runtime: fixtureRuntime)
    let candidates = try first.preview() + second.preview()
    _ = try first.store.addWorkspace(path: second.directory.path)
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    service.beforeMutation = { candidate in
      if macOSRootAlias(candidate.repositoryPath) == macOSRootAlias(second.repository.path) {
        observed.set(Date(timeIntervalSince1970: 1))
        _ = try registerWork(in: first.store, sessionID: "changed", repositoryPath: second.repository.path, branch: "feature/finished")
      }
    }
    let results = service.execute(selected: candidates, store: first.store)
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertEqual(results.map(\.title), ["feature/finished", "feature/finished"])
    XCTAssertEqual(results.map(\.repositoryPath), [canonicalPath(first.repository), canonicalPath(second.repository)])
    XCTAssertEqual(results.map(\.succeeded), [true, false])
    XCTAssertEqual(results.last?.message, "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertFalse(try first.branchExists())
    XCTAssertTrue(try second.branchExists())
  }
}
