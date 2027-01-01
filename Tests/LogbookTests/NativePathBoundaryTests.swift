import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class NativePathBoundaryTests: XCTestCase {
  private let decorated = "/\u{0301}logbook-unselected-native-boundary"

  private func ownedDecoratedPath(_ expected: String) throws -> String {
    // Foundation must cancel the synthetic component before any native path consumer receives this spelling.
    let raw = decorated + "/.." + expected
    guard Data(URL(fileURLWithPath: raw).standardizedFileURL.path.utf8) == Data(expected.utf8) else {
      throw LogbookError.invalid("Decorated fixture path does not standardize to its exact owned path: \(expected)")
    }
    return raw
  }

  private func item(repository: String, worktree: String? = nil) -> WorkItem {
    WorkItem(
      id: "claim", sessionID: "session", harness: "codex", theme: "Theme", repositoryPath: repository, repositoryName: "repo",
      branch: "feature/work", summary: "work", worktreePath: worktree, checkStatus: .unknown, status: .active, createdAt: .distantPast,
      updatedAt: .distantPast, heartbeatAt: .distantPast)
  }

  private func root(_ path: String, aliases: [String] = []) -> WorkspaceRoot {
    WorkspaceRoot(id: "root", path: path, name: "root", addedAt: .distantPast, aliases: aliases)
  }

  func testDecoratedClaimRepositoryEligibility() {
    XCTAssertTrue(item(repository: decorated).hasEligiblePaths, "Decorated repository eligibility")
    XCTAssertTrue(item(repository: "/ordinary").hasEligiblePaths)
    XCTAssertFalse(item(repository: decorated + "\0").hasEligiblePaths)
  }

  func testDecoratedClaimWorktreeEligibility() {
    XCTAssertTrue(item(repository: "/ordinary", worktree: decorated).hasEligiblePaths, "Decorated worktree eligibility")
    XCTAssertFalse(item(repository: "/ordinary", worktree: decorated + "\0").hasEligiblePaths)
  }

  func testDecoratedReconcilerMetadataMatching() {
    let discovery = DiscoveredWork(
      workspaceID: "root", repositoryPath: decorated, repositoryName: "repo", branch: "feature/work", lastCommitSubject: "work")
    XCTAssertTrue(ActivityReconciler().claimMatches(item(repository: decorated), discovery: discovery), "Decorated lexical matching")
    XCTAssertFalse(ActivityReconciler().claimMatches(item(repository: decorated + "\0"), discovery: discovery))
  }

  func testDecoratedResolverCallerEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeResolverCaller")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing").path
    let grants = [WorkspacePathGrant(lexicalPath: fixture.directory.path, canonicalRoot: fixture.directory.path)]
    XCTAssertTrue(
      workspacePathResolution(try ownedDecoratedPath(missing), grants: grants).authorization == .unresolved,
      "Decorated caller reaches resolution")
    XCTAssertTrue(workspacePathResolution(try ownedDecoratedPath(missing) + "\0", grants: grants).authorization == .noMatchingGrant)
    XCTAssertTrue(
      workspacePathResolution(try ownedDecoratedPath(missing), grants: [WorkspacePathGrant(lexicalPath: "/", canonicalRoot: "/")])
        .authorization == .noMatchingGrant)
  }

  func testDecoratedResolverLexicalGrantEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeResolverLexicalGrant")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing").path
    let grants = [WorkspacePathGrant(lexicalPath: try ownedDecoratedPath(missing), canonicalRoot: fixture.directory.path)]
    XCTAssertTrue(
      workspacePathResolution(missing, grants: grants).authorization == .unresolved, "Decorated lexical grant reaches resolution")
  }

  func testDecoratedResolverCanonicalGrantEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeResolverCanonicalGrant")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing").path
    let grants = [WorkspacePathGrant(lexicalPath: fixture.directory.path, canonicalRoot: try ownedDecoratedPath(fixture.directory.path))]
    XCTAssertTrue(
      workspacePathResolution(missing, grants: grants).authorization == .unresolved, "Decorated canonical grant reaches resolution")
  }

  func testDecoratedAssociationCallerEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeAssociationCaller")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing").path
    XCTAssertTrue(pathIsAssociatedWithWorkspace(try ownedDecoratedPath(missing), workspace: root(missing)), "Decorated association caller")
    XCTAssertFalse(pathIsAssociatedWithWorkspace(try ownedDecoratedPath(missing) + "\0", workspace: root(missing)))
  }

  func testDecoratedAssociationWorkspaceEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeAssociationWorkspace")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing").path
    XCTAssertTrue(
      pathIsAssociatedWithWorkspace(missing, workspace: root(try ownedDecoratedPath(missing))), "Decorated association workspace")
    var legacy = root(try ownedDecoratedPath(missing))
    legacy.isUngranted = true
    XCTAssertFalse(pathIsAssociatedWithWorkspace(missing, workspace: legacy))
  }

  func testDecoratedAssociationAliasEligibility() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeAssociationAlias")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing-alias").path
    XCTAssertTrue(
      pathIsAssociatedWithWorkspace(
        missing, workspace: root(fixture.directory.appendingPathComponent("missing-root").path, aliases: [try ownedDecoratedPath(missing)])),
      "Decorated association alias")
  }

  func testAssociationRejectsRelativeAliasBesideAbsoluteAndDecoratedControls() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeRelativeAlias")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing-alias").path
    let workspace = fixture.directory.appendingPathComponent("missing-root").path
    let depth = FileManager.default.currentDirectoryPath.split(separator: "/").count
    let relative = String(repeating: "../", count: depth) + String(missing.dropFirst())
    XCTAssertEqual(URL(fileURLWithPath: relative).standardizedFileURL.path, missing)
    XCTAssertFalse(root(workspace).hasStablePath)
    XCTAssertTrue(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [missing])))
    XCTAssertTrue(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [try ownedDecoratedPath(missing)])))
    XCTAssertFalse(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [relative])))
  }

  func testAssociationRejectsNULAliasBesideAbsoluteAndDecoratedControls() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeNULAlias")
    defer { fixture.clean() }
    let missing = fixture.directory.appendingPathComponent("missing-alias").path
    let workspace = fixture.directory.appendingPathComponent("missing-root").path
    let malformed = missing + "/nul\0/.."
    XCTAssertEqual(URL(fileURLWithPath: malformed).standardizedFileURL.path, missing)
    XCTAssertFalse(root(workspace).hasStablePath)
    XCTAssertTrue(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [missing])))
    XCTAssertTrue(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [try ownedDecoratedPath(missing)])))
    XCTAssertFalse(pathIsAssociatedWithWorkspace(missing, workspace: root(workspace, aliases: [malformed])))
  }

  func testUnavailableAssociationDecoratedSeparator() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeUnavailableAssociation")
    defer { fixture.clean() }
    let workspace = root(
      fixture.directory.appendingPathComponent("missing-root").path,
      aliases: [fixture.directory.appendingPathComponent("missing-alias").path])
    for path in [workspace.path, workspace.aliases[0]] {
      XCTAssertTrue(pathIsAssociatedWithWorkspace(path + "/\u{0301}child", workspace: workspace), "Unavailable decorated descendant")
      XCTAssertTrue(pathIsAssociatedWithWorkspace(path + "/child", workspace: workspace))
      XCTAssertFalse(pathIsAssociatedWithWorkspace(path + "sibling/\u{0301}child", workspace: workspace))
    }
  }

  func testFixedMacOSAliasesDecoratedSeparator() {
    for path in ["/tmp", "/var", "/etc"] {
      XCTAssertEqual(macOSRootAlias(path + "/\u{0301}child"), "/private" + path + "/\u{0301}child", "Fixed alias decorated descendant")
      XCTAssertEqual(macOSRootAlias(path + "/child"), "/private" + path + "/child")
      XCTAssertEqual(macOSRootAlias(path + "sibling/\u{0301}child"), path + "sibling/\u{0301}child")
    }
    XCTAssertEqual(macOSRootAlias("/\u{0301}tmp/child"), "/\u{0301}tmp/child")
  }

  func testRootGrantRefusesBeforeResolutionAndExistingSamePrefixSiblingRemainsOutside() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeRootAndSiblingBoundary")
    defer { fixture.clean() }
    let selected = fixture.directory.appendingPathComponent("root")
    let sibling = fixture.directory.appendingPathComponent("root-sibling")
    for path in [selected, sibling] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) }
    let ownedSibling = try OwnedDirectory.open(path: sibling.path)
    _ = try git(["init", "-b", "feature/work"], at: sibling)
    _ = try git(
      ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Fixture"], at: sibling)
    let repository = try repository(in: fixture)
    let link = selected.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)
    let calls = TestDateProvider(.distantPast)
    let refused = workspacePathResolution(
      repository.path,
      grants: [
        WorkspacePathGrant(lexicalPath: "/", canonicalRoot: "/"), WorkspacePathGrant(lexicalPath: repository.path, canonicalRoot: "/"),
      ], resolutionWillStart: { _ in calls.set(.distantFuture) })
    XCTAssertTrue(refused.authorization == .noMatchingGrant)
    XCTAssertEqual(calls(), .distantPast, "Filesystem root grant must refuse before realpath")
    let escaped = workspacePathResolution(
      link.path, grants: [WorkspacePathGrant(lexicalPath: selected.path, canonicalRoot: canonicalPath(selected))],
      resolutionWillStart: { _ in calls.set(.distantFuture) })
    XCTAssertEqual(calls(), .distantFuture, "Existing sibling checkout must reach realpath containment")
    XCTAssertTrue(escaped.authorization == .outside)
    XCTAssertTrue(ownedSibling.matchesCurrentPath)
    XCTAssertEqual(try git(["symbolic-ref", "--quiet", "HEAD"], at: sibling).standardOutput, Data("refs/heads/feature/work\n".utf8))
    XCTAssertNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
        at: sibling.path, inside: selected.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    let checkout = try XCTUnwrap(
      GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
        at: ownedDecoratedPath(repository.path), inside: fixture.directory.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
    XCTAssertEqual(checkout.path, URL(fileURLWithPath: repository.path).standardizedFileURL.path)
    let scan = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root(fixture.directory.path)])
    XCTAssertEqual(scan.items.first { $0.repositoryPath == canonicalPath(repository) }?.worktreePath, canonicalPath(repository))
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }

  func testResolverLexicalDecoratedSeparator() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeLexicalBoundary")
    defer { fixture.clean() }
    let child = fixture.directory.appendingPathComponent("\u{0301}child")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
    for lexicalRoot in [fixture.directory.path, alias.path] {
      let grants = [WorkspacePathGrant(lexicalPath: lexicalRoot, canonicalRoot: fixture.directory.path)]
      let resolution = workspacePathResolution(lexicalRoot + "/\u{0301}child", grants: grants)
      XCTAssertTrue(resolution.authorization == .inside, "Lexical decorated descendant authorized")
      XCTAssertEqual(resolution.path, canonicalPath(child))
      XCTAssertTrue(workspacePathResolution(lexicalRoot + "sibling/child", grants: grants).authorization == .noMatchingGrant)
    }
  }

  func testResolverResolvedDecoratedSeparator() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeResolvedBoundary")
    defer { fixture.clean() }
    let child = fixture.directory.appendingPathComponent("\u{0301}child")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
    let link = fixture.directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
    let grants = [WorkspacePathGrant(lexicalPath: fixture.directory.path, canonicalRoot: fixture.directory.path)]
    XCTAssertTrue(workspacePathResolution(link.path, grants: grants).authorization == .inside, "Resolved decorated descendant authorized")
    let sibling = fixture.directory.appendingPathComponent("outside")
    try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: fixture.directory.deletingLastPathComponent())
    XCTAssertTrue(workspacePathResolution(sibling.path, grants: grants).authorization == .outside)
  }

  func testStableWorkspaceAbsoluteControl() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeStableBoundary")
    defer { fixture.clean() }
    XCTAssertTrue(root(try ownedDecoratedPath(fixture.directory.path)).hasStablePath, "Stable absolute workspace remains eligible")
    XCTAssertFalse(root(try ownedDecoratedPath(fixture.directory.appendingPathComponent("missing").path)).hasStablePath)
    XCTAssertFalse(root("/").hasStablePath)
    XCTAssertFalse(root(fixture.directory.path + "\0").hasStablePath)
  }

  func testStoreDecoratedAbsoluteMetadata() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeStoreBoundary")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let missing = fixture.directory.appendingPathComponent("missing").path
    var lookup: String?
    XCTAssertNoThrow(lookup = try store.repositoryPathForLookup(ownedDecoratedPath(missing)), "Store accepts decorated absolute metadata")
    guard let lookup else { return }
    XCTAssertEqual(lookup, missing, "Store accepts decorated absolute metadata")
    let registered = try registerWork(
      in: store, repositoryPath: ownedDecoratedPath(missing), worktreePath: ownedDecoratedPath(missing + "/worktree"))
    XCTAssertEqual(registered.repositoryPath, missing)
    XCTAssertEqual(try registerWork(in: store, repositoryPath: ownedDecoratedPath(missing)).id, registered.id)
    XCTAssertThrowsError(try store.repositoryPathForLookup(ownedDecoratedPath(missing) + "\0")) {
      XCTAssertEqual(($0 as? LogbookError)?.errorDescription, "Path must not contain NUL")
    }
  }

  private func git(_ arguments: [String], at directory: URL) throws -> SubprocessOutput {
    let owned = try OwnedDirectory.open(path: directory.path)
    let result = try captureFixtureGit(arguments, directory: owned)
    guard result.status == 0 else {
      throw LogbookError.invalid("Fixture Git failed: \(String(decoding: result.standardError, as: UTF8.self))")
    }
    return result
  }

  private func repository(in fixture: NativeOwnershipFixture) throws -> URL {
    let repository = fixture.directory.appendingPathComponent("\u{0301}repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
    _ = try git(["init", "-b", "feature/work"], at: repository)
    _ = try git(
      ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Fixture"], at: repository)
    return repository
  }

  func testCheckoutDecoratedContainment() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeCheckoutBoundary")
    defer { fixture.clean() }
    let repository = try repository(in: fixture)
    let checkout = try GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
      at: ownedDecoratedPath(repository.path), inside: fixture.directory.path,
      budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
    XCTAssertEqual(checkout?.branch, "feature/work", "Checkout decorated descendant verified")
    XCTAssertNil(
      try GitCheckoutDiscovery(runtime: fixtureRuntime).checkout(
        at: ownedDecoratedPath(repository.path), inside: fixture.directory.path + "sibling",
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
  }

  func testGitDecoratedContainmentAndSelectedAlias() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeGitBoundary")
    defer { fixture.clean() }
    let repository = try repository(in: fixture)
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    let decoratedAlias = try ownedDecoratedPath(alias.path)
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.capture = { query in
      let result = try captureFixtureGit(query.arguments, directory: query.directory)
      guard query.arguments == ["worktree", "list", "--porcelain"], result.status == 0 else { return result }
      let nativePath = Data("worktree \(canonicalPath(repository))\n".utf8)
      guard let range = result.standardOutput.range(of: nativePath) else {
        throw LogbookError.invalid("Owned Git inventory lacks its actual fixture worktree path")
      }
      var inventory = result.standardOutput
      guard Data(URL(fileURLWithPath: decoratedAlias).standardizedFileURL.path.utf8) == Data(alias.path.utf8) else {
        throw LogbookError.invalid("Decorated inventory path does not standardize to its exact owned alias")
      }
      inventory.replaceSubrange(range, with: Data("worktree \(decoratedAlias)\n".utf8))
      return SubprocessOutput(status: result.status, standardOutput: inventory, standardError: result.standardError)
    }
    let scan = discovery.scanFolders(in: [root(repository.path, aliases: [try ownedDecoratedPath(alias.path)])])
    XCTAssertEqual(scan.items.first?.worktreePath, canonicalPath(repository), "Git selected alias checkout retained")
    XCTAssertFalse(scan.items.first?.isOutsideWorkspace ?? true)
    let direct = GitDiscovery(runtime: fixtureRuntime).scanFolders(in: [root(fixture.directory.path)])
    XCTAssertEqual(direct.items.first?.worktreePath, canonicalPath(repository), "Git decorated descendant checkout retained")
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
    XCTAssertTrue(direct.diagnostics.isEmpty, "\(direct.diagnostics)")
  }

  func testHarnessSelectedAliasAndWorkingDirectory() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeHarnessBoundary")
    defer { fixture.clean() }
    let repository = try repository(in: fixture)
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repository)
    let codex = fixture.directory.appendingPathComponent("codex")
    try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: false)
    for (name, path) in [
      ("alias", try ownedDecoratedPath(alias.path)), ("canonical", repository.path), ("outside", alias.path + "sibling"),
    ] {
      let record: [String: Any] = ["payload": ["id": name, "cwd": path]]
      try JSONSerialization.data(withJSONObject: record).write(to: codex.appendingPathComponent(name + ".jsonl"))
    }
    let scan = HarnessActivityDiscovery(
      runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: fixture.directory.appendingPathComponent("missing")
    ).scan(in: [root(repository.path, aliases: [try ownedDecoratedPath(alias.path)])], since: .distantPast)
    XCTAssertEqual(
      scan.items.map(\.sessionID).sorted(), ["alias", "canonical"], "Harness selected alias and absolute working directory retained")
    XCTAssertTrue(scan.items.allSatisfy { $0.verifiedCheckout?.branch == "feature/work" })
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
  }
}
