import Darwin
import Foundation
import XCTest

@testable import LogbookCore

private let composedBranch = "feature/caf\u{00E9}"
private let decomposedBranch = "feature/cafe\u{0301}"

// The lock guards native query outputs and HEAD samples recorded by Sendable capture callbacks.
private final class UnicodeGitSamples: @unchecked Sendable {
  private let lock = NSLock()
  private var references: [Data] = []
  private var heads: [[Int64]] = []

  func recordReference(_ data: Data) -> Int {
    lock.withLock {
      references.append(data)
      return references.count
    }
  }

  func recordHead(_ information: stat) {
    lock.withLock {
      heads.append([
        Int64(information.st_dev), Int64(information.st_ino), Int64(information.st_mtimespec.tv_sec),
        Int64(information.st_mtimespec.tv_nsec), Int64(information.st_ctimespec.tv_sec), Int64(information.st_ctimespec.tv_nsec),
      ])
    }
  }

  var referenceOutputs: [Data] { lock.withLock { references } }
  var headSamples: [[Int64]] { lock.withLock { heads } }
}

struct UnicodeGitFixture {
  let directory: URL
  let repository: URL
  let workspace: WorkspaceRoot
  let evaluatedAt = Date(timeIntervalSince1970: 2_000_000_000)
  let owned: OwnedDirectory
  private let creation: NativeDirectoryCreationIdentity

  init(
    defaultBranch: String = "main", inherited: [String: String] = ProcessInfo.processInfo.environment,
    didCreate: (_ directory: URL) -> Void = { _ in },
    openDirectory: (_ path: String) throws -> OwnedDirectory = { try OwnedDirectory.open(path: $0) },
    identityOperations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()
  ) throws {
    let createdDirectory = try makeTemporaryDirectory(prefix: "UnicodeGitProducer")
    creation = try NativeDirectoryCreationIdentity(at: createdDirectory)
    directory = URL(fileURLWithPath: creation.canonical)
    repository = directory.appendingPathComponent("repo")
    workspace = WorkspaceRoot(id: "root", path: directory.path, name: "root", addedAt: Date(timeIntervalSince1970: 100))
    didCreate(directory)
    do {
      try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
      try Self.git(["init", "-b", defaultBranch], at: repository, inherited: inherited)
      try Self.git(["config", "user.name", "Session Logbook Tests"], at: repository, inherited: inherited)
      try Self.git(["config", "user.email", "tests@session-logbook.local"], at: repository, inherited: inherited)
      try Self.git(["config", "core.precomposeunicode", "false"], at: repository, inherited: inherited)
      try Self.git(["commit", "--allow-empty", "-m", "Initial"], at: repository, inherited: inherited)
      owned = try openDirectory(directory.path)
      try creation.verifyOpened(owned, at: directory, operations: identityOperations)
    } catch {
      try creation.remove(at: directory)
      throw error
    }
  }

  @discardableResult static func git(
    _ arguments: [String], at directory: URL, inherited: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> Data {
    try fixtureGit(
      arguments, at: directory,
      options: FixtureGitOptions(inherited: inherited, commitDate: "1700000000 +0000", errorDomain: "UnicodeGitProducerTests.Git"))
  }

  func createPair(composedTarget: String = "main", decomposedTarget: String = "main") throws {
    try Self.git(["branch", composedBranch, composedTarget], at: repository)
    // Packed refs retain literal bytes even when macOS loose-ref filenames are canonically equivalent.
    try Self.git(["pack-refs", "--all"], at: repository)
    try Self.git(["branch", decomposedBranch, decomposedTarget], at: repository)
    try Self.git(["pack-refs", "--all"], at: repository)
    let output = try Self.git(["for-each-ref", "--format=%(refname:short)", "refs/heads"], at: repository)
    let branches = Set(output.split(separator: 10).map { Data($0) })
    XCTAssertTrue(branches.contains(Data(composedBranch.utf8)), "Native Git must retain NFC ref bytes")
    XCTAssertTrue(branches.contains(Data(decomposedBranch.utf8)), "Native Git must retain NFD ref bytes")
    XCTAssertNotEqual(Data(composedBranch.utf8), Data(decomposedBranch.utf8))
    print("Native Git refs UTF8 hex: \(output.map { String(format: "%02x", $0) }.joined())")
  }

  func createOpenCommit() throws {
    try Self.git(["switch", "-c", "open-commit"], at: repository)
    try Self.git(["commit", "--allow-empty", "-m", "Open"], at: repository)
    try Self.git(["switch", "main"], at: repository)
  }

  func dirty(_ checkout: URL, at date: Date) throws {
    let file = checkout.appendingPathComponent("dirty.txt")
    try Data("dirty\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
  }

  func scan() -> DiscoveryScan<DiscoveredWork> {
    var discovery = GitDiscovery(runtime: fixtureRuntime)
    discovery.now = { evaluatedAt }
    return discovery.scan(in: [workspace])
  }

  func remove() {
    XCTAssertTrue(owned.matchesCurrentPath, "Fixture identity must match before removal")
    guard owned.matchesCurrentPath else { return }
    XCTAssertNoThrow(try creation.remove(at: directory))
  }
}

final class UnicodeGitProducerTests: XCTestCase {
  func testOpenedOperationalFailurePreservesPOSIXContextAndVerifiedRecovery() throws {
    var path: URL?
    var identity: NativeDirectoryCreationIdentity?
    var opened: OwnedDirectory?
    var operations = NativeFixtureIdentityOperations()
    operations.fstat = { _, information in Darwin.fstat(-1, information) }
    XCTAssertThrowsError(
      try UnicodeGitFixture(
        didCreate: { path = $0 },
        openDirectory: {
          let directory = try OwnedDirectory.open(path: $0)
          identity = try NativeDirectoryCreationIdentity(at: directory.url)
          opened = directory
          return directory
        }, identityOperations: operations)
    ) {
      guard let path else { return XCTFail("Constructor must reach its native opened verification") }
      assertNativePOSIXRefusal($0, code: EBADF, operation: "Inspect opened native fixture directory \(path.path)")
    }
    let retained = try XCTUnwrap(opened)
    let creation = try XCTUnwrap(identity)
    var information = stat()
    XCTAssertEqual(Darwin.fstat(retained.descriptor, &information), 0, "Opened native descriptor must survive refusal")
    XCTAssertEqual(information.st_dev, creation.device)
    XCTAssertEqual(information.st_ino, creation.inode)
    XCTAssertEqual(information.st_uid, creation.uid)
    let result = Darwin.lstat(try XCTUnwrap(path).path, &information)
    let errorNumber = errno
    XCTAssertEqual(result, -1, "Constructor must remove only its proved creation")
    XCTAssertEqual(errorNumber, ENOENT)
    let recovery = try UnicodeGitFixture()
    defer { recovery.remove() }
    XCTAssertTrue(recovery.owned.matchesCurrentPath)
    try NativeDirectoryCreationIdentity(at: recovery.directory).verifyOpened(recovery.owned, at: recovery.directory)
  }

  func testNativeLeadingCombiningMarkRemoteDefaultUsesASCIISlash() throws {
    let literal = "\u{0301}default"
    try withFixture(defaultBranch: literal) { fixture in
      try UnicodeGitFixture.git(["switch", "-c", "feature/independent"], at: fixture.repository)
      try UnicodeGitFixture.git(["commit", "--allow-empty", "-m", "Open"], at: fixture.repository)
      try UnicodeGitFixture.git(["switch", literal], at: fixture.repository)
      try UnicodeGitFixture.git(["update-ref", "refs/remotes/origin/" + literal, literal], at: fixture.repository)
      try UnicodeGitFixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/" + literal], at: fixture.repository)
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], at: fixture.repository),
        Data(("origin/" + literal + "\n").utf8))
      let scan = fixture.scan()
      XCTAssertEqual(
        scan.items.map { Data($0.branch.utf8) }, [Data("feature/independent".utf8)],
        "ASCII remote slash must omit exactly the clean decorated default")
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
    }
  }

  func testNativeLeadingCombiningMarkInventoryRetainsExactCheckoutAndDirtyDestination() throws {
    let literal = "\u{0301}topic"
    try withFixture(defaultBranch: literal) { fixture in
      let name = "\u{0301}dirty.txt"
      let date = fixture.evaluatedAt.addingTimeInterval(-60)
      let destination = fixture.repository.appendingPathComponent(name)
      try Data("dirty\n".utf8).write(to: destination)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
      let inventory = try UnicodeGitFixture.git(["worktree", "list", "--porcelain"], at: fixture.repository)
      XCTAssertTrue(inventory.split(separator: 10).contains { Data($0) == Data(("branch refs/heads/" + literal).utf8) })
      XCTAssertEqual(
        try UnicodeGitFixture.git(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], at: fixture.repository),
        Data(("?? " + name + "\0").utf8))
      let paths = UnicodeGitSamples()
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.now = { fixture.evaluatedAt }
      discovery.dirtyPathWillInspect = { _ = paths.recordReference(Data($0.utf8)) }
      let scan = discovery.scan(in: [fixture.workspace])
      XCTAssertEqual(scan.items.map { Data($0.branch.utf8) }, [Data(literal.utf8)])
      let item = try XCTUnwrap(scan.items.first)
      XCTAssertEqual(item.worktreePath, fixture.repository.path, "ASCII inventory prefix and offset must retain the exact checkout")
      XCTAssertTrue(item.isDirty, "Native decorated checkout remains dirty")
      XCTAssertEqual(item.workingTreeActivityAt, date, "ASCII status separator and offset must credit the exact dirty destination date")
      XCTAssertEqual(paths.referenceOutputs, [Data(name.utf8)], "ASCII status offsets must retain the exact dirty destination bytes")
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
    }
  }

  func testNativeRemoteDefaultSuffixIsOmittedWithoutHidingIndependentOpenBranch() throws {
    for suffix in ["\u{0085}", "\u{2028}"] {
      let literal = "default/native" + suffix
      try withFixture(defaultBranch: literal) { fixture in
        try UnicodeGitFixture.git(["switch", "-c", "feature/independent"], at: fixture.repository)
        try UnicodeGitFixture.git(["commit", "--allow-empty", "-m", "Open"], at: fixture.repository)
        try UnicodeGitFixture.git(["switch", literal], at: fixture.repository)
        try UnicodeGitFixture.git(["update-ref", "refs/remotes/origin/" + literal, literal], at: fixture.repository)
        try UnicodeGitFixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/" + literal], at: fixture.repository)
        let output = try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], at: fixture.repository)
        XCTAssertEqual(output, Data(("origin/" + literal + "\n").utf8))
        XCTAssertEqual(
          try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: fixture.repository), Data((literal + "\n").utf8))
        print("Native remote default UTF8 hex: \(output.map { String(format: "%02x", $0) }.joined())")
        let scan = fixture.scan()
        XCTAssertFalse(scan.items.contains { Data($0.branch.utf8) == Data(literal.utf8) }, "Clean literal remote default must be omitted")
        XCTAssertEqual(scan.items.map { Data($0.branch.utf8) }, [Data("feature/independent".utf8)])
        XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      }
    }
  }

  func testNativeSuffixedCheckoutCreditsOnlyLiteralRegisteredClaim() throws {
    try withFixture { fixture in
      let prefix = "feature/native"
      let literal = prefix + "\u{0085}\u{2028}"
      try UnicodeGitFixture.git(["check-ref-format", "refs/heads/" + literal], at: fixture.repository)
      try UnicodeGitFixture.git(["branch", prefix], at: fixture.repository)
      try UnicodeGitFixture.git(["switch", "-c", literal], at: fixture.repository)
      let bytes = try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: fixture.repository)
      XCTAssertEqual(bytes, Data((literal + "\n").utf8), "Native suffixed ref precondition")
      print("Native suffixed ref UTF8 hex: \(bytes.map { String(format: "%02x", $0) }.joined())")
      let clock = TestDateProvider(Date(timeIntervalSince1970: 100))
      let store = LogbookStore(
        runtime: fixtureRuntime.replacingNow({ clock() }), databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
      _ = try store.addWorkspace(path: fixture.directory.path)
      let plain = try registerWork(in: store, sessionID: "plain", repositoryPath: fixture.repository.path, branch: prefix)
      let exact = try registerWork(in: store, sessionID: "literal", repositoryPath: fixture.repository.path, branch: literal)
      XCTAssertEqual(Data(exact.branch.utf8), Data(literal.utf8), "Registration must preserve the literal native branch bytes")
      clock.set(Date(timeIntervalSince1970: 200))
      XCTAssertTrue(
        try store.observeActivity(sessionID: "plain", harness: "codex", workingDirectory: fixture.repository.path).isEmpty,
        "Plain prefix must not receive durable credit for a suffixed checkout")
      XCTAssertEqual(try store.item(id: plain.id), plain)
      XCTAssertEqual(
        try store.observeActivity(sessionID: "literal", harness: "codex", workingDirectory: fixture.repository.path).map(\.id), [exact.id])
      var expected = exact
      expected.harnessActivityAt = clock()
      XCTAssertEqual(try store.item(id: exact.id), expected)
      let head = try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository)
      try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/" + prefix], at: fixture.repository)
      XCTAssertEqual(try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository), head)
      clock.set(Date(timeIntervalSince1970: 300))
      XCTAssertTrue(try store.observeActivity(sessionID: "literal", harness: "codex", workingDirectory: fixture.repository.path).isEmpty)
      XCTAssertEqual(try store.item(id: exact.id), expected, "Literal branch switch must not renew previous branch credit")
    }
  }

  func testNativeSuffixedHistoricalProofPreservesUnchangedRefAndRejectsSameCommitSwitch() throws {
    try withFixture { fixture in
      let prefix = "feature/historical"
      let literal = prefix + "\u{0085}\u{2028}"
      try UnicodeGitFixture.git(["check-ref-format", "refs/heads/" + literal], at: fixture.repository)
      try UnicodeGitFixture.git(["branch", prefix], at: fixture.repository)
      try UnicodeGitFixture.git(["switch", "-c", literal], at: fixture.repository)
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: fixture.repository), Data((literal + "\n").utf8))
      var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
      let control = try XCTUnwrap(
        discovery.activityCheckout(
          at: fixture.repository.path, inside: fixture.directory.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
        "Unchanged suffixed historical proof must succeed")
      XCTAssertEqual(Data(control.branch.utf8), Data(literal.utf8))
      XCTAssertLessThanOrEqual(try XCTUnwrap(control.headChangedAt), try XCTUnwrap(control.verifiedAt))
      let head = try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository)
      let samples = UnicodeGitSamples()
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if query.arguments == ["symbolic-ref", "--quiet", "HEAD"], samples.recordReference(output.standardOutput) == 1 {
          try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/" + prefix], at: fixture.repository)
        }
        return output
      }
      discovery.headInformation = { directory in
        let information = try XCTUnwrap(directory.information(named: "HEAD"))
        samples.recordHead(information)
        return information
      }
      XCTAssertNil(
        try discovery.activityCheckout(
          at: fixture.repository.path, inside: fixture.directory.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
        "Repeated suffixed proof must reject a literal same-commit branch switch")
      XCTAssertEqual(samples.referenceOutputs, [Data(("refs/heads/" + literal + "\n").utf8), Data(("refs/heads/" + prefix + "\n").utf8)])
      let administration = try OwnedDirectory.open(path: fixture.repository.appendingPathComponent(".git").path)
      samples.recordHead(try XCTUnwrap(administration.information(named: "HEAD")))
      XCTAssertGreaterThanOrEqual(samples.headSamples.count, 2)
      XCTAssertTrue(samples.headSamples.allSatisfy { $0 == samples.headSamples.first }, "Switch precedes both stable native HEAD snapshots")
      XCTAssertEqual(try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository), head)
    }
  }

  func testNativeSuffixedScannerProofPreservesInventoryAndRejectsSameCommitSwitch() throws {
    try withFixture { fixture in
      let prefix = "feature/scanner"
      let literal = prefix + "\u{0085}\u{2028}"
      try UnicodeGitFixture.git(["check-ref-format", "refs/heads/" + literal], at: fixture.repository)
      try UnicodeGitFixture.git(["branch", prefix], at: fixture.repository)
      try UnicodeGitFixture.git(["switch", "-c", literal], at: fixture.repository)
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: fixture.repository), Data((literal + "\n").utf8))
      try fixture.dirty(fixture.repository, at: fixture.evaluatedAt.addingTimeInterval(-60))
      let control = try XCTUnwrap(fixture.scan().items.first { Data($0.branch.utf8) == Data(literal.utf8) })
      XCTAssertEqual(control.worktreePath, fixture.repository.path, "Unchanged suffixed scanner checkout must retain inventory identity")
      XCTAssertTrue(control.isDirty)
      XCTAssertNotNil(control.workingTreeActivityAt)
      let head = try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository)
      var discovery = GitDiscovery(runtime: fixtureRuntime)
      discovery.now = { fixture.evaluatedAt }
      let capture = discovery.capture
      let samples = UnicodeGitSamples()
      discovery.capture = { query in
        let output = try capture(query)
        if query.arguments == ["worktree", "list", "--porcelain"] {
          XCTAssertTrue(output.standardOutput.split(separator: 10).contains { Data($0) == Data(("branch refs/heads/" + literal).utf8) })
          try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/" + prefix], at: fixture.repository)
        }
        if query.arguments == ["symbolic-ref", "--quiet", "HEAD"] { _ = samples.recordReference(output.standardOutput) }
        return output
      }
      let scan = discovery.scan(in: [fixture.workspace])
      let changed = try XCTUnwrap(scan.items.first { Data($0.branch.utf8) == Data(literal.utf8) })
      XCTAssertNil(changed.worktreePath, "Suffixed inventory must reject plain-prefix checkout even at the same commit")
      XCTAssertNil(changed.workingTreeActivityAt)
      XCTAssertFalse(changed.isDirty)
      XCTAssertEqual(changed.lastCommitAt, control.lastCommitAt)
      XCTAssertTrue(scan.diagnostics.contains { $0.hasPrefix("Worktree no longer matches its repository inventory: ") })
      XCTAssertFalse(samples.referenceOutputs.isEmpty)
      XCTAssertTrue(samples.referenceOutputs.allSatisfy { $0 == Data(("refs/heads/" + prefix + "\n").utf8) })
      XCTAssertEqual(try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository), head)
    }
  }

  func testNativeSuffixedBranchAndMergedListsUseOnlyASCIILFSeparators() throws {
    try withFixture { fixture in
      let merged = "feature/merged\u{0085}\u{2028}"
      let open = "feature/open\u{0085}\u{2028}"
      for literal in [merged, open] { try UnicodeGitFixture.git(["check-ref-format", "refs/heads/" + literal], at: fixture.repository) }
      try UnicodeGitFixture.git(["branch", merged], at: fixture.repository)
      try fixture.createOpenCommit()
      try UnicodeGitFixture.git(["branch", open, "open-commit"], at: fixture.repository)
      let branches = try UnicodeGitFixture.git(["for-each-ref", "--format=%(refname:short)", "refs/heads"], at: fixture.repository)
      XCTAssertTrue(branches.split(separator: 10).contains { Data($0) == Data(open.utf8) })
      let mergedBytes = try UnicodeGitFixture.git(["branch", "--merged", "main", "--format=%(refname:short)"], at: fixture.repository)
      XCTAssertTrue(mergedBytes.split(separator: 10).contains { Data($0) == Data(merged.utf8) })
      XCTAssertFalse(mergedBytes.split(separator: 10).contains { Data($0) == Data(open.utf8) })
      let scan = fixture.scan()
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      XCTAssertTrue(
        scan.items.contains { Data($0.branch.utf8) == Data(open.utf8) }, "ASCII LF branch consumer must retain complete suffixed open ref")
      XCTAssertFalse(
        scan.items.contains { Data($0.branch.utf8) == Data(merged.utf8) }, "ASCII LF merged consumer must hide complete suffixed merged ref"
      )
      XCTAssertFalse(scan.items.contains { Data($0.branch.utf8) == Data("feature/open".utf8) })
    }
  }

  func testDiscoveryKeyPreservesBothLiteralBranchesWithoutWorktrees() throws {
    try withFixture { fixture in
      try fixture.createOpenCommit()
      try fixture.createPair(composedTarget: "open-commit", decomposedTarget: "open-commit")
      let scan = fixture.scan()
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      let pair = scan.items.filter { $0.branch.hasPrefix("feature/") }
      XCTAssertEqual(
        Set(pair.map { Data($0.branch.utf8) }), Set([Data(composedBranch.utf8), Data(decomposedBranch.utf8)]),
        "Opaque discovery key must preserve both ref spellings")
      XCTAssertEqual(pair.count, 2)
      XCTAssertTrue(pair.allSatisfy { $0.worktreePath == nil })
      XCTAssertNotEqual(pair[0].id, pair[1].id, "Public IDs must distinguish native literal branches")
      let identities = Set(pair.map(\.id))
      XCTAssertEqual(identities.count, 2, "Public identity set must retain both native literal branches")
      for item in pair { XCTAssertTrue(identities.contains(item.id)) }
    }
  }

  func testEncodedPublicIDIsStableAndSeparatesComponentsAndOptionalCheckout() {
    func row(_ repository: String, _ branch: String, _ checkout: String? = nil) -> DiscoveredWork {
      DiscoveredWork(
        workspaceID: "root", repositoryPath: repository, repositoryName: "repo", branch: branch, worktreePath: checkout,
        lastCommitSubject: "Work")
    }
    let original = row("/repo:part", "branch", "/checkout")
    XCTAssertEqual(original.id, row("/repo:part", "branch", "/checkout").id)
    XCTAssertNotEqual(original.id, row("/repo", "part:branch", "/checkout").id)
    XCTAssertNotEqual(row("/repo", "branch:part", "checkout").id, row("/repo", "branch", "part:checkout").id)
    let absent = row("/repo", "branch").id
    XCTAssertNotEqual(absent, row("/repo", "branch", "").id)
    XCTAssertNotEqual(absent, row("/repo", "branch", "/repo").id)
  }

  func testWorktreeAssociationAndReconciledCreditUseLiteralBranch() throws {
    try withFixture { fixture in
      try fixture.createPair()
      let linked = fixture.directory.appendingPathComponent("linked")
      try UnicodeGitFixture.git(["switch", composedBranch], at: fixture.repository)
      try UnicodeGitFixture.git(["worktree", "add", linked.path, decomposedBranch], at: fixture.repository)
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: fixture.repository),
        Data((composedBranch + "\n").utf8))
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "HEAD"], at: linked), Data((decomposedBranch + "\n").utf8))
      let firstDate = fixture.evaluatedAt.addingTimeInterval(-120)
      let secondDate = fixture.evaluatedAt.addingTimeInterval(-60)
      try fixture.dirty(fixture.repository, at: firstDate)
      try fixture.dirty(linked, at: secondDate)
      let scan = fixture.scan()
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      let first = try XCTUnwrap(scan.items.first { Data($0.branch.utf8) == Data(composedBranch.utf8) })
      let second = try XCTUnwrap(scan.items.first { Data($0.branch.utf8) == Data(decomposedBranch.utf8) })
      XCTAssertEqual(first.worktreePath, fixture.repository.path, "NFC association uses its own checkout")
      XCTAssertEqual(second.worktreePath, linked.path, "NFD association uses its own checkout")
      XCTAssertEqual(first.workingTreeActivityAt, firstDate)
      XCTAssertEqual(second.workingTreeActivityAt, secondDate)
      XCTAssertTrue(first.isDirty && second.isDirty)
      let store = LogbookStore(
        runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 100) }),
        databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
      let claims = try [
        registerWork(
          in: store, sessionID: "first", repositoryPath: fixture.repository.path, branch: composedBranch,
          worktreePath: fixture.repository.path),
        registerWork(
          in: store, sessionID: "second", repositoryPath: fixture.repository.path, branch: decomposedBranch, worktreePath: linked.path),
      ]
      let merged = ActivityReconciler().merge(
        items: claims, discoveries: scan.items, harnessActivity: [], workspaces: [fixture.workspace], evaluatedAt: fixture.evaluatedAt)
      XCTAssertEqual(
        merged.map(\.observedActivityAt), [firstDate, secondDate], "Actual producer activity credits each literal claim independently")
      XCTAssertEqual(merged.map(\.heartbeatAt), claims.map(\.heartbeatAt))
    }
  }

  func testRemoteDefaultComparisonDoesNotHideEquivalentOpenBranch() throws {
    try withFixture { fixture in
      try fixture.createOpenCommit()
      try fixture.createPair(decomposedTarget: "open-commit")
      try UnicodeGitFixture.git(["update-ref", "refs/remotes/origin/" + composedBranch, composedBranch], at: fixture.repository)
      try UnicodeGitFixture.git(
        ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/" + composedBranch], at: fixture.repository)
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], at: fixture.repository),
        Data(("origin/" + composedBranch + "\n").utf8))
      let scan = fixture.scan()
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      XCTAssertTrue(
        scan.items.contains { Data($0.branch.utf8) == Data(decomposedBranch.utf8) }, "Remote NFC default must not hide open NFD branch")
      XCTAssertFalse(scan.items.contains { Data($0.branch.utf8) == Data(composedBranch.utf8) })
    }
  }

  func testMergedClassificationDoesNotHideEquivalentUnmergedBranch() throws {
    try withFixture { fixture in
      try fixture.createOpenCommit()
      try fixture.createPair(decomposedTarget: "open-commit")
      let nativeMerged = try UnicodeGitFixture.git(["branch", "--merged", "main", "--format=%(refname:short)"], at: fixture.repository)
      let mergedBytes = Set(nativeMerged.split(separator: 10).map { Data($0) })
      XCTAssertTrue(mergedBytes.contains(Data(composedBranch.utf8)))
      XCTAssertFalse(mergedBytes.contains(Data(decomposedBranch.utf8)))
      let scan = fixture.scan()
      XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
      XCTAssertTrue(
        scan.items.contains { Data($0.branch.utf8) == Data(decomposedBranch.utf8) },
        "Merged NFC ref must not classify unmerged NFD ref as merged")
      XCTAssertFalse(scan.items.contains { Data($0.branch.utf8) == Data(composedBranch.utf8) })
    }
  }

  func testScannerInventoryProofRejectsLiteralBranchChangeWithSameCommit() throws {
    try withFixture { fixture in
      try fixture.createPair()
      try UnicodeGitFixture.git(["switch", composedBranch], at: fixture.repository)
      try fixture.dirty(fixture.repository, at: fixture.evaluatedAt.addingTimeInterval(-60))
      let control = try XCTUnwrap(fixture.scan().items.first { Data($0.branch.utf8) == Data(composedBranch.utf8) })
      XCTAssertTrue(control.isDirty)
      XCTAssertEqual(control.worktreePath, fixture.repository.path)
      let head = try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository)
      let samples = UnicodeGitSamples()
      var discovery = GitDiscovery(runtime: fixtureRuntime, maximumDepth: 1)
      discovery.now = { fixture.evaluatedAt }
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if query.arguments == ["worktree", "list", "--porcelain"] {
          let records = String(decoding: output.standardOutput, as: UTF8.self).split(separator: "\n").map { Data($0.utf8) }
          XCTAssertTrue(records.contains(Data(("branch refs/heads/" + composedBranch).utf8)))
          try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/" + decomposedBranch], at: fixture.repository)
        }
        if query.arguments == ["symbolic-ref", "--quiet", "HEAD"] { _ = samples.recordReference(output.standardOutput) }
        return output
      }
      let scan = discovery.scan(in: [fixture.workspace])
      let original = try XCTUnwrap(scan.items.first { Data($0.branch.utf8) == Data(composedBranch.utf8) })
      XCTAssertNil(original.worktreePath, "Inventory NFC branch must reject actual NFD checkout")
      XCTAssertNil(original.workingTreeActivityAt)
      XCTAssertFalse(original.isDirty)
      XCTAssertEqual(original.lastCommitAt, control.lastCommitAt)
      let omission = "Worktree no longer matches its repository inventory: "
      XCTAssertTrue(
        scan.diagnostics.contains {
          $0.hasPrefix(omission) && macOSRootAlias(String($0.dropFirst(omission.count))) == fixture.repository.path
        }, "\(scan.diagnostics)")
      XCTAssertFalse(samples.referenceOutputs.isEmpty)
      XCTAssertTrue(samples.referenceOutputs.allSatisfy { $0 == Data(("refs/heads/" + decomposedBranch + "\n").utf8) })
      XCTAssertEqual(try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository), head)
      let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("claims.sqlite3"))
      let claim = try registerWork(
        in: store, repositoryPath: fixture.repository.path, branch: composedBranch, worktreePath: fixture.repository.path)
      XCTAssertNil(
        ActivityReconciler().merge(
          items: [claim], discoveries: scan.items, harnessActivity: [], workspaces: [fixture.workspace], evaluatedAt: fixture.evaluatedAt
        ).first?.observedActivityAt)
    }
  }

  func testRepeatedCheckoutProofRejectsLiteralBranchChangeBeforeHeadSnapshots() throws {
    try withFixture { fixture in
      try fixture.createPair()
      try UnicodeGitFixture.git(["switch", composedBranch], at: fixture.repository)
      var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
      let control = try XCTUnwrap(
        discovery.activityCheckout(
          at: fixture.repository.path, inside: fixture.directory.path,
          budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
      XCTAssertEqual(Data(control.branch.utf8), Data(composedBranch.utf8))
      XCTAssertNotNil(control.headChangedAt)
      XCTAssertNotNil(control.verifiedAt)
      let head = try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository)
      let samples = UnicodeGitSamples()
      let capture = discovery.capture
      discovery.capture = { query in
        let output = try capture(query)
        if query.arguments == ["symbolic-ref", "--quiet", "HEAD"], samples.recordReference(output.standardOutput) == 1 {
          try UnicodeGitFixture.git(["symbolic-ref", "HEAD", "refs/heads/" + decomposedBranch], at: fixture.repository)
        }
        return output
      }
      discovery.headInformation = { directory in
        let information = try XCTUnwrap(directory.information(named: "HEAD"))
        samples.recordHead(information)
        return information
      }
      let result = try discovery.activityCheckout(
        at: fixture.repository.path, inside: fixture.directory.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait))
      XCTAssertNil(result, "Repeated proof must reject byte-distinct branch even with stable post-change HEAD")
      XCTAssertEqual(
        samples.referenceOutputs,
        [Data(("refs/heads/" + composedBranch + "\n").utf8), Data(("refs/heads/" + decomposedBranch + "\n").utf8)])
      let administration = try OwnedDirectory.open(path: fixture.repository.appendingPathComponent(".git").path)
      samples.recordHead(try XCTUnwrap(administration.information(named: "HEAD")))
      XCTAssertGreaterThanOrEqual(samples.headSamples.count, 2)
      XCTAssertTrue(samples.headSamples.allSatisfy { $0 == samples.headSamples.first })
      XCTAssertEqual(try UnicodeGitFixture.git(["rev-parse", "HEAD"], at: fixture.repository), head)
    }
  }

  func testRepeatedQueryDisagreementRejectsWhileNativeHeadRemainsOriginal() throws {
    for (original, repeated) in [("feature/suffix\u{2028}", "feature/suffix"), (composedBranch, decomposedBranch)] {
      try withFixture { fixture in
        try UnicodeGitFixture.git(["switch", "-c", original], at: fixture.repository)
        var discovery = GitCheckoutDiscovery(runtime: fixtureRuntime)
        XCTAssertNotNil(
          try discovery.activityCheckout(
            at: fixture.repository.path, inside: fixture.directory.path,
            budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)))
        let samples = UnicodeGitSamples()
        let capture = discovery.capture
        discovery.capture = { query in
          let output = try capture(query)
          if query.arguments == ["symbolic-ref", "--quiet", "HEAD"], samples.recordReference(output.standardOutput) == 2 {
            return SubprocessOutput(
              status: output.status, standardOutput: Data(("refs/heads/" + repeated + "\n").utf8), standardError: output.standardError)
          }
          return output
        }
        XCTAssertNil(
          try discovery.activityCheckout(
            at: fixture.repository.path, inside: fixture.directory.path,
            budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)),
          "Repeated response must agree by literal bytes even when native HEAD stays original")
        XCTAssertEqual(samples.referenceOutputs, Array(repeating: Data(("refs/heads/" + original + "\n").utf8), count: 2))
        XCTAssertEqual(
          try UnicodeGitFixture.git(["symbolic-ref", "--quiet", "HEAD"], at: fixture.repository),
          Data(("refs/heads/" + original + "\n").utf8))
      }
    }
  }

  func testASCIIDefaultFallbackMembershipCompatibility() throws {
    for branch in ["main", "master", "develop", "development"] {
      try withFixture(defaultBranch: branch) { fixture in
        XCTAssertTrue(fixture.scan().items.isEmpty, "Clean ASCII default \(branch) remains hidden")
        try UnicodeGitFixture.git(["switch", "-c", "topic"], at: fixture.repository)
        try UnicodeGitFixture.git(["commit", "--allow-empty", "-m", "Topic"], at: fixture.repository)
        try UnicodeGitFixture.git(["switch", branch], at: fixture.repository)
        let scan = fixture.scan()
        XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)")
        XCTAssertEqual(scan.items.map { Data($0.branch.utf8) }, [Data("topic".utf8)])
      }
    }
  }

  private func withFixture(defaultBranch: String = "main", _ body: (_ fixture: UnicodeGitFixture) throws -> Void) throws {
    let fixture = try UnicodeGitFixture(defaultBranch: defaultBranch)
    defer { fixture.remove() }
    try body(fixture)
  }
}
