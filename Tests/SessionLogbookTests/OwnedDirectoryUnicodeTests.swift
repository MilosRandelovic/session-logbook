import Darwin
import Foundation
import XCTest

@testable import LogbookCore

struct NativeFixtureIdentityOperations {
  var lstat: (_ path: String, _ information: UnsafeMutablePointer<stat>) -> Int32 = { Darwin.lstat($0, $1) }
  var realpath: (_ path: String) -> UnsafeMutablePointer<CChar>? = { Darwin.realpath($0, nil) }
  var fstat: (_ descriptor: Int32, _ information: UnsafeMutablePointer<stat>) -> Int32 = { Darwin.fstat($0, $1) }
}

struct NativeFixtureRemovalOperations {
  var afterRemoval: ((_ path: URL) -> Void)?
  var lstat: (_ path: String, _ information: UnsafeMutablePointer<stat>) -> Int32 = { Darwin.lstat($0, $1) }
}

struct NativeDirectoryCreationIdentity: Sendable {
  let canonical: String
  let device: dev_t
  let inode: ino_t
  let uid: uid_t

  init(canonical: String, device: dev_t, inode: ino_t, uid: uid_t) {
    self.canonical = canonical
    self.device = device
    self.inode = inode
    self.uid = uid
  }

  init(at path: URL, operations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()) throws {
    var information = stat()
    let result = operations.lstat(path.path, &information)
    let errorNumber = errno
    guard result == 0 else {
      throw contextualError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Inspect native fixture directory \(path.path)")
    }
    guard information.st_mode & S_IFMT == S_IFDIR, information.st_uid == getuid() else {
      throw LogbookError.invalid("Native fixture directory identity is unavailable: \(path.path)")
    }
    let resolution = operations.realpath(path.path)
    let resolutionErrorNumber = errno
    guard let resolved = resolution else {
      throw contextualError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(resolutionErrorNumber)), operation: "Resolve native fixture directory \(path.path)")
    }
    defer { free(resolved) }
    canonical = String(cString: resolved)
    device = information.st_dev
    inode = information.st_ino
    uid = information.st_uid
    print("OWNED_DIRECTORY identity path=\(path.path) canonical=\(canonical) device=\(device) inode=\(inode) uid=\(uid)")
  }

  func verifyOpened(
    _ directory: OwnedDirectory, at path: URL, operations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()
  ) throws {
    var information = stat()
    let result = operations.fstat(directory.descriptor, &information)
    let errorNumber = errno
    guard result == 0 else {
      throw contextualError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Inspect opened native fixture directory \(path.path)")
    }
    guard information.st_dev == device, information.st_ino == inode, information.st_uid == uid else {
      throw LogbookError.invalid("Opened fixture does not match its native creation identity: \(path.path)")
    }
  }

  func remove(at path: URL, operations: NativeFixtureRemovalOperations = NativeFixtureRemovalOperations()) throws {
    let current = try Self(at: path)
    guard current.canonical == canonical, current.device == device, current.inode == inode, current.uid == uid else {
      throw LogbookError.invalid("Native fixture creation identity changed before removal: \(path.path)")
    }
    try FileManager.default.removeItem(at: path)
    operations.afterRemoval?(path)
    var information = stat()
    let result = operations.lstat(path.path, &information)
    let errorNumber = errno
    guard result == -1 else { throw LogbookError.invalid("Native fixture remains after removal: \(path.path)") }
    guard errorNumber == ENOENT else {
      throw contextualError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Verify native fixture removal \(path.path)")
    }
    print("OWNED_DIRECTORY absent path=\(path.path)")
  }
}

func makeOwnedDirectoryFixture(
  openDirectory: (_ path: String) throws -> OwnedDirectory = { try OwnedDirectory.open(path: $0) },
  identityOperations: NativeFixtureIdentityOperations = NativeFixtureIdentityOperations()
) throws -> OwnedDirectory {
  let path = try makeTemporaryDirectory(prefix: "OwnedDirectory")
  let creation = try NativeDirectoryCreationIdentity(at: path, operations: identityOperations)
  do {
    let directory = try openDirectory(path.path)
    try creation.verifyOpened(directory, at: path, operations: identityOperations)
    return directory
  } catch {
    do { try creation.remove(at: path) } catch let cleanupError {
      let contextual = contextualError(error, operation: "Clean native fixture after constructor failure; cleanup refused: \(cleanupError)")
      var details = contextual.userInfo
      details["NativeFixtureCleanupError"] = cleanupError as NSError
      throw NSError(domain: contextual.domain, code: contextual.code, userInfo: details)
    }
    throw error
  }
}

final class OwnedDirectoryUnicodeTests: XCTestCase {
  func testNativeFixtureOperationalFailuresPreserveSpecificPOSIXContextAndOwnedObjects() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let identity = try NativeDirectoryCreationIdentity(at: fixture.url)
    let missing = fixture.url.appendingPathComponent("missing").path
    var operations = NativeFixtureIdentityOperations()
    operations.lstat = { _, information in Darwin.lstat(missing, information) }
    XCTAssertThrowsError(try NativeDirectoryCreationIdentity(at: fixture.url, operations: operations)) {
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Inspect native fixture directory \(fixture.url.path)")
    }
    operations = NativeFixtureIdentityOperations()
    operations.realpath = { _ in Darwin.realpath(missing, nil) }
    XCTAssertThrowsError(try NativeDirectoryCreationIdentity(at: fixture.url, operations: operations)) {
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Resolve native fixture directory \(fixture.url.path)")
    }
    operations = NativeFixtureIdentityOperations()
    operations.fstat = { _, information in Darwin.fstat(-1, information) }
    XCTAssertThrowsError(try identity.verifyOpened(fixture, at: fixture.url, operations: operations)) {
      assertNativePOSIXRefusal($0, code: EBADF, operation: "Inspect opened native fixture directory \(fixture.url.path)")
    }
    for ownershipFixture in [false, true] {
      var createdPath: URL?
      var creation: NativeDirectoryCreationIdentity?
      defer {
        if let createdPath, let creation {
          var information = stat()
          if lstat(createdPath.path, &information) == 0 { XCTAssertNoThrow(try creation.remove(at: createdPath)) }
        }
      }
      let open: (_ path: String) throws -> OwnedDirectory = { path in
        createdPath = URL(fileURLWithPath: path)
        creation = try NativeDirectoryCreationIdentity(at: URL(fileURLWithPath: path))
        return try OwnedDirectory.open(path: path)
      }
      XCTAssertThrowsError(
        try ownershipFixture
          ? NativeOwnershipFixture(prefix: "FailedFixtureStat", openDirectory: open, identityOperations: operations).owned
          : makeOwnedDirectoryFixture(openDirectory: open, identityOperations: operations)
      ) {
        guard let createdPath else { return XCTFail("Native constructor must open its created directory") }
        assertNativePOSIXRefusal($0, code: EBADF, operation: "Inspect opened native fixture directory \(createdPath.path)")
      }
      let path = try XCTUnwrap(createdPath)
      var information = stat()
      let result = lstat(path.path, &information)
      let errorNumber = errno
      XCTAssertEqual(result, -1)
      XCTAssertEqual(errorNumber, ENOENT)
    }
    try identity.verifyOpened(fixture, at: fixture.url)
    XCTAssertTrue(fixture.matchesCurrentPath)
  }

  func testCreationIdentityRefusesRemovalOfReplacementAndPreservesRenamedOriginal() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let original = fixture.url.appendingPathComponent("original")
    let moved = fixture.url.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    let creation = try NativeDirectoryCreationIdentity(at: original)
    try FileManager.default.moveItem(at: original, to: moved)
    let movedCreation = try NativeDirectoryCreationIdentity(at: moved)
    defer { XCTAssertNoThrow(try movedCreation.remove(at: moved)) }
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    let replacement = try NativeDirectoryCreationIdentity(at: original)
    defer {
      var information = stat()
      if lstat(original.path, &information) == 0 { XCTAssertNoThrow(try replacement.remove(at: original)) }
    }
    XCTAssertNotEqual(creation.inode, replacement.inode, "Replacement must be a different native object")
    XCTAssertThrowsError(try creation.remove(at: original), "Creation identity must refuse replacement removal") {
      guard let error = $0 as? LogbookError, case .invalid(let message) = error else {
        return XCTFail("Replacement refusal must be LogbookError.invalid, received \($0)")
      }
      XCTAssertEqual(message, "Native fixture creation identity changed before removal: \(original.path)")
    }
    for (path, identity) in [(original, replacement), (moved, movedCreation)] {
      var information = stat()
      XCTAssertEqual(lstat(path.path, &information), 0, "Both native objects must survive refused removal")
      XCTAssertEqual(information.st_mode & S_IFMT, S_IFDIR)
      XCTAssertEqual(information.st_dev, identity.device)
      XCTAssertEqual(information.st_ino, identity.inode)
      XCTAssertEqual(information.st_uid, identity.uid)
    }
  }

  func testOwnedDirectoryFixtureRejectsSuccessfullyOpenedDifferentDirectory() throws {
    try assertConstructorRejectsDifferentDirectory { open in try makeOwnedDirectoryFixture(openDirectory: open) }
  }

  func testNativeOwnershipFixtureRejectsSuccessfullyOpenedDifferentDirectory() throws {
    try assertConstructorRejectsDifferentDirectory { open in
      try NativeOwnershipFixture(prefix: "DifferentOwnedOpen", openDirectory: open).owned
    }
  }

  private func assertConstructorRejectsDifferentDirectory(
    _ construct: (_ openDirectory: (_ path: String) throws -> OwnedDirectory) throws -> OwnedDirectory
  ) throws {
    let separate = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(separate) }
    var createdPath: URL?
    var creation: NativeDirectoryCreationIdentity?
    defer {
      if let createdPath, let creation {
        var information = stat()
        if lstat(createdPath.path, &information) == 0 { XCTAssertNoThrow(try creation.remove(at: createdPath)) }
      }
    }
    XCTAssertThrowsError(
      try construct { path in
        createdPath = URL(fileURLWithPath: path)
        creation = try NativeDirectoryCreationIdentity(at: URL(fileURLWithPath: path))
        XCTAssertTrue(separate.matchesCurrentPath, "Different directory must be successfully opened")
        return separate
      }, "Constructor must reject a successfully opened different directory"
    ) {
      guard let path = createdPath, let error = $0 as? LogbookError, case .invalid(let message) = error else {
        return XCTFail("Opened identity mismatch must be LogbookError.invalid, received \($0)")
      }
      XCTAssertEqual(message, "Opened fixture does not match its native creation identity: \(path.path)")
    }
    let path = try XCTUnwrap(createdPath)
    let identity = try XCTUnwrap(creation)
    var information = stat()
    let result = lstat(path.path, &information)
    let errorNumber = errno
    XCTAssertEqual(result, -1, "Mismatched constructor must remove only its native creation")
    XCTAssertEqual(errorNumber, ENOENT, "Mismatched constructor must prove native absence")
    XCTAssertEqual(lstat(separate.url.path, &information), 0, "Separately owned directory must survive constructor refusal")
    XCTAssertEqual(fstat(separate.descriptor, &information), 0, "Separately owned descriptor must remain open")
    XCTAssertTrue(separate.matchesCurrentPath)
    XCTAssertTrue(information.st_dev != identity.device || information.st_ino != identity.inode)
  }

  func testCreationIdentityRejectsSymlinkAndAcceptsMatchingDirectory() throws { try assertCreationIdentityRejectsKind(symbolicLink: true) }

  func testCreationIdentityRejectsRegularFileAndAcceptsMatchingDirectory() throws {
    try assertCreationIdentityRejectsKind(symbolicLink: false)
  }

  private func assertCreationIdentityRejectsKind(symbolicLink: Bool) throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let identity = try NativeDirectoryCreationIdentity(at: fixture.url)
    var information = stat()
    XCTAssertEqual(fstat(fixture.descriptor, &information), 0)
    XCTAssertEqual(information.st_dev, identity.device)
    XCTAssertEqual(information.st_ino, identity.inode)
    XCTAssertEqual(information.st_uid, identity.uid)
    let path = fixture.url.appendingPathComponent("entry")
    if symbolicLink {
      try FileManager.default.createSymbolicLink(at: path, withDestinationURL: fixture.url)
    } else {
      try Data("file".utf8).write(to: path)
    }
    XCTAssertEqual(lstat(path.path, &information), 0)
    XCTAssertEqual(information.st_mode & S_IFMT, symbolicLink ? S_IFLNK : S_IFREG)
    XCTAssertThrowsError(try NativeDirectoryCreationIdentity(at: path), "Creation identity must refuse the native non-directory kind") {
      guard let error = $0 as? LogbookError, case .invalid(let message) = error else {
        return XCTFail("Non-directory refusal must be LogbookError.invalid, received \($0)")
      }
      XCTAssertEqual(message, "Native fixture directory identity is unavailable: \(path.path)")
    }
    XCTAssertEqual(lstat(path.path, &information), 0, "Refused non-directory must survive until owned cleanup")
    XCTAssertEqual(information.st_mode & S_IFMT, symbolicLink ? S_IFLNK : S_IFREG)
  }

  func testFixtureConstructorsRemoveOnlyTheirNativeCreationAfterActualOpenFailure() throws {
    for ownershipFixture in [false, true] {
      var createdPath: URL?
      var createdIdentity: NativeDirectoryCreationIdentity?
      defer {
        if let createdPath, let createdIdentity {
          var information = stat()
          if lstat(createdPath.path, &information) == 0 { XCTAssertNoThrow(try createdIdentity.remove(at: createdPath)) }
        }
      }
      let failedOpen: (_ path: String) throws -> OwnedDirectory = { path in
        let directory = URL(fileURLWithPath: path)
        createdPath = directory
        createdIdentity = try NativeDirectoryCreationIdentity(at: directory)
        return try OwnedDirectory.open(path: directory.appendingPathComponent("missing").path)
      }
      XCTAssertThrowsError(
        try ownershipFixture
          ? NativeOwnershipFixture(prefix: "FailedOwnedOpen", openDirectory: failedOpen).owned
          : makeOwnedDirectoryFixture(openDirectory: failedOpen)
      ) {
        guard let directory = createdPath else { return XCTFail("Failed open must observe its native creation") }
        let path = directory.appendingPathComponent("missing").path
        assertNativePOSIXRefusal($0, code: ENOENT, operation: "Open directory component missing in \(path)")
      }
      let path = try XCTUnwrap(createdPath)
      XCTAssertNotNil(createdIdentity)
      var information = stat()
      let result = lstat(path.path, &information)
      let errorNumber = errno
      XCTAssertEqual(result, -1, "Failed fixture construction must remove its exact native creation")
      XCTAssertEqual(errorNumber, ENOENT, "Failed fixture construction must establish native absence")
    }
  }

  func testDotFollowedByCombiningMarkExcludesNativeRepositoriesAndBothHarnessEntryKinds() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let root = URL(fileURLWithPath: canonicalPath(fixture.url))
    let workspaceURL = root.appendingPathComponent("workspace")
    let valid = workspaceURL.appendingPathComponent("valid")
    let hidden = workspaceURL.appendingPathComponent(".\u{0301}hidden")
    try initializeRepository(at: valid, branch: "feature/work")
    try initializeRepository(at: hidden, branch: "feature/work")
    try initializeRepository(at: workspaceURL.appendingPathComponent(".\u{0301}directory/repo"), branch: "feature/nested-hidden")
    let workspace = WorkspaceRoot(id: "root", path: workspaceURL.path, name: "root", addedAt: .distantPast)
    let git = GitDiscovery(runtime: fixtureRuntime).scan(in: [workspace])
    XCTAssertEqual(git.items.map(\.repositoryPath), [valid.path], "Hidden combining-mark repository must be excluded")
    XCTAssertEqual(git.items.map(\.branch), ["feature/work"])
    XCTAssertTrue(git.diagnostics.isEmpty, "\(git.diagnostics)")
    let codex = root.appendingPathComponent("codex")
    let claude = root.appendingPathComponent("claude")
    for store in [codex, claude] {
      try FileManager.default.createDirectory(
        at: store.appendingPathComponent(".\u{0301}hidden-directory"), withIntermediateDirectories: true)
      for (name, id) in [
        ("valid.jsonl", "valid"), (".\u{0301}hidden.jsonl", "hidden-file"), (".\u{0301}hidden-directory/session.jsonl", "hidden-directory"),
      ] {
        let sessionID = "\(store.lastPathComponent)-\(id)"
        let record =
          store == codex
          ? "{\"payload\":{\"id\":\"\(sessionID)\",\"cwd\":\"\(valid.path)\"}}\n"
          : "{\"sessionId\":\"\(sessionID)\",\"cwd\":\"\(valid.path)\",\"gitBranch\":\"feature/work\"}\n"
        try Data(record.utf8).write(to: store.appendingPathComponent(name))
      }
    }
    let harness = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude).scan(
      in: [workspace], since: .distantPast)
    XCTAssertEqual(
      harness.items.map(\.sessionID).sorted(), ["claude-valid", "codex-valid"], "Hidden harness directory and regular file must be excluded"
    )
    XCTAssertTrue(harness.items.allSatisfy { $0.workingDirectory == valid.path && $0.verifiedCheckout?.branch == "feature/work" })
    XCTAssertTrue(harness.diagnostics.isEmpty, "\(harness.diagnostics)")
  }

  func testOpenRejectsRelativeAndNULFullPathsWithExactInvalidPathError() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    XCTAssertTrue(try OwnedDirectory.open(path: fixture.url.path).matchesCurrentPath)
    for path in [String(fixture.url.path.dropFirst()), fixture.url.path + "\0"] {
      XCTAssertThrowsError(try OwnedDirectory.open(path: path), "Open full-path guard") {
        guard let error = $0 as? LogbookError, case .invalid(let message) = error else {
          return XCTFail("Open full-path guard must throw LogbookError.invalid, received \($0)")
        }
        XCTAssertEqual(message, "Expected an absolute directory path", "Open full-path guard")
      }
    }
    let missing = "/\u{0301}owned-directory-missing-\(UUID().uuidString)"
    var information = stat()
    let result = lstat(missing, &information)
    let errorNumber = errno
    guard result == -1, errorNumber == ENOENT else { return XCTFail("Decorated open path must be natively absent") }
    XCTAssertThrowsError(try OwnedDirectory.open(path: missing)) {
      let component = String(decoding: missing.utf8.dropFirst(), as: UTF8.self)
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Open directory component \(component) in \(missing)")
    }
  }

  func testAncestryRejectsRelativeAndNULFullPathsWithExactInvalidPathError() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    XCTAssertEqual(try fixture.descendantAncestry(to: fixture.url.path).count, 1)
    for path in [String(fixture.url.path.dropFirst()), fixture.url.path + "\0"] {
      XCTAssertThrowsError(try fixture.descendantAncestry(to: path), "Ancestry full-path guard") {
        guard let error = $0 as? LogbookError, case .invalid(let message) = error else {
          return XCTFail("Ancestry full-path guard must throw LogbookError.invalid, received \($0)")
        }
        XCTAssertEqual(message, "Expected an absolute directory path", "Ancestry full-path guard")
      }
    }
    let missing = "/\u{0301}owned-ancestry-missing-\(UUID().uuidString)"
    var information = stat()
    let result = lstat(missing, &information)
    let errorNumber = errno
    guard result == -1, errorNumber == ENOENT else { return XCTFail("Decorated ancestry path must be natively absent") }
    let root = try OwnedDirectory.open(path: "/")
    XCTAssertThrowsError(try root.descendantAncestry(to: missing)) {
      let component = String(decoding: missing.utf8.dropFirst(), as: UTF8.self)
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Open child directory \(component) in /")
    }
  }

  func testComponentLoopCancellationStopsBeforeNextNativeComponentOpen() async throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let path = fixture.url.appendingPathComponent("cancel-here/not-visited")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    XCTAssertTrue(try OwnedDirectory.open(path: path.path).matchesCurrentPath)
    let visited = OwnedComponentVisits()
    let task = Task.detached {
      XCTAssertFalse(Task.isCancelled)
      do {
        _ = try OwnedDirectory.open(
          path: path.path,
          componentOpened: { name, descriptor in
            var information = stat()
            XCTAssertEqual(fstat(descriptor, &information), 0, "Observer must receive an actual native directory")
            visited.record(name, descriptor: descriptor)
            if name == "cancel-here" { withUnsafeCurrentTask { $0?.cancel() } }
          })
        XCTFail("Component-loop cancellation must throw before the next open")
      } catch { XCTAssertTrue(error is CancellationError, "Expected CancellationError, received \(error)") }
    }
    await task.value
    let descriptor = try XCTUnwrap(visited.cancelledDescriptor)
    var information = stat()
    errno = 0
    let result = fstat(descriptor, &information)
    let errorNumber = errno
    XCTAssertEqual(result, -1, "Joined cancellation must close the actual observed component descriptor")
    XCTAssertEqual(errorNumber, EBADF, "Joined cancellation must establish EBADF before cleanup or reopen")
    if result == 0 { XCTAssertEqual(close(descriptor), 0, "Mutation cleanup must close only the retained leaked descriptor") }
    XCTAssertTrue(visited.names.contains("cancel-here"))
    XCTAssertFalse(visited.names.contains("not-visited"), "Cancelled traversal must never open the remaining component")
  }

  func testNativeComponentsRefuseIntermediateSymlinkBeforeLeadingCombiningMark() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let real = fixture.url.appendingPathComponent("real")
    let decorated = real.appendingPathComponent("\u{0301}leaf")
    try FileManager.default.createDirectory(at: decorated, withIntermediateDirectories: true)
    let link = fixture.url.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    XCTAssertTrue(try OwnedDirectory.open(path: decorated.path).matchesCurrentPath)
    let path = link.path + "/\u{0301}leaf"
    XCTAssertThrowsError(try OwnedDirectory.open(path: path)) {
      assertNativePOSIXRefusal($0, code: ENOTDIR, operation: "Open directory component link in \(path)")
    }
  }

  func testNativeAncestrySeparatesDecoratedSlashAndUsesUTF8RootOffset() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let rootURL = fixture.url.appendingPathComponent("界🪵")
    let leaf = rootURL.appendingPathComponent("parent/\u{0301}leaf/child")
    try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
    let root = try OwnedDirectory.open(path: rootURL.path)
    let ancestry = try XCTUnwrap(try? root.descendantAncestry(to: leaf.path), "Native ancestry must accept a Unicode-width root")
    XCTAssertEqual(ancestry.map(\.url.path), [rootURL.path, rootURL.path + "/parent", rootURL.path + "/parent/\u{0301}leaf", leaf.path])
    for (index, directory) in ancestry.enumerated() {
      XCTAssertTrue(directory.hasSameIdentity(as: try OwnedDirectory.open(path: directory.url.path)))
      for other in ancestry.dropFirst(index + 1) { XCTAssertFalse(directory.hasSameIdentity(as: other)) }
    }
    let direct = rootURL.path + "/\u{0301}direct"
    try FileManager.default.createDirectory(atPath: direct, withIntermediateDirectories: false)
    let directAncestry = try XCTUnwrap(try? root.descendantAncestry(to: direct), "Byte containment must accept a decorated separator")
    XCTAssertEqual(directAncestry.map(\.url.path), [rootURL.path, direct])
    XCTAssertThrowsError(try root.descendantAncestry(to: rootURL.path + "sibling")) {
      XCTAssertEqual(
        ($0 as? LogbookError)?.errorDescription,
        LogbookError.invalid("Directory is outside the opened root: \(rootURL.path)sibling").errorDescription)
    }
    let missing = "/\u{0301}owned-root-offset-missing-\(UUID().uuidString)"
    var information = stat()
    XCTAssertEqual(lstat(missing, &information), -1)
    XCTAssertEqual(errno, ENOENT)
    let systemRoot = try OwnedDirectory.open(path: "/")
    XCTAssertThrowsError(try systemRoot.descendantAncestry(to: missing)) {
      let component = String(decoding: missing.utf8.dropFirst(), as: UTF8.self)
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Open child directory \(component) in /")
    }
  }

  func testNativeAncestryRetainsDescendantComponentsAfterMultibyteRootPrependCharacter() throws {
    // Unicode Prepend joins the following slash and combining mark into the root's final Character.
    let parent = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(parent) }
    let rootURL = parent.url.appendingPathComponent("界🪵-\(UUID().uuidString)\u{0600}")
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
    let creation = try NativeDirectoryCreationIdentity(at: rootURL)
    defer { XCTAssertNoThrow(try creation.remove(at: rootURL)) }
    let root = try OwnedDirectory.open(path: rootURL.path)
    var information = stat()
    XCTAssertEqual(fstat(root.descriptor, &information), 0)
    XCTAssertEqual(information.st_dev, creation.device)
    XCTAssertEqual(information.st_ino, creation.inode)
    XCTAssertEqual(information.st_uid, creation.uid)
    try FileManager.default.createDirectory(at: rootURL.appendingPathComponent("leaf/child"), withIntermediateDirectories: true)
    for component in ["plain", "\u{0301}leaf"] {
      let parent = rootURL.appendingPathComponent(component)
      let leaf = parent.appendingPathComponent("child")
      try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
      let expected = [root, try root.child(named: component), try OwnedDirectory.open(path: leaf.path)]
      let ancestry = try XCTUnwrap(
        try? root.descendantAncestry(to: leaf.path), "Literal suffix must retain the decorated descendant component")
      XCTAssertEqual(
        ancestry.map { Data($0.url.lastPathComponent.utf8) },
        [Data(rootURL.lastPathComponent.utf8), Data(component.utf8), Data("child".utf8)])
      XCTAssertEqual(ancestry.map(\.url.path), [rootURL.path, parent.path, leaf.path])
      XCTAssertEqual(ancestry.count, expected.count)
      for (directory, expectedDirectory) in zip(ancestry, expected) {
        XCTAssertTrue(directory.hasSameIdentity(as: expectedDirectory), "Ancestry must open the exact expected native descendant")
      }
    }
  }

  func testDecoratedSlashChildInputsRejectBeforeNativeTraversal() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    try FileManager.default.createDirectory(
      at: fixture.url.appendingPathComponent("parent/\u{0301}leaf"), withIntermediateDirectories: true)
    try Data("file".utf8).write(to: fixture.url.appendingPathComponent("parent/\u{0301}file"))
    for name in ["parent/\u{0301}leaf", "parent/\u{0301}file"] {
      let expected = LogbookError.invalid("Expected one child path component in \(fixture.url.path)")
      XCTAssertThrowsError(try fixture.child(named: name)) {
        XCTAssertEqual(($0 as? LogbookError)?.errorDescription, expected.errorDescription)
      }
      XCTAssertThrowsError(try fixture.information(named: name)) {
        XCTAssertEqual(($0 as? LogbookError)?.errorDescription, expected.errorDescription)
      }
      XCTAssertThrowsError(try fixture.openRegularFile(named: name)) {
        XCTAssertEqual(($0 as? LogbookError)?.errorDescription, expected.errorDescription)
      }
    }
  }

  func testRelativeModificationDateUsesNativeSeparatorsAndRejectsDecoratedAbsolutePath() throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture) }
    let leaf = fixture.url.appendingPathComponent("parent/\u{0301}leaf")
    try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
    try Data("file".utf8).write(to: leaf.appendingPathComponent("\u{0301}file"))
    let ownedLeaf = try OwnedDirectory.open(path: leaf.path)
    let expected = OwnedDirectory.modificationDate(try XCTUnwrap(ownedLeaf.information(named: "\u{0301}file")))
    XCTAssertEqual(try fixture.modificationDate(relativePath: "parent/\u{0301}leaf/\u{0301}file"), expected)
    XCTAssertEqual(try fixture.modificationDate(relativePath: "./parent/\u{0301}leaf/\u{0301}file"), expected)
    try Data("file".utf8).write(to: fixture.url.appendingPathComponent("\u{0301}file"))
    XCTAssertNotNil(try fixture.modificationDate(relativePath: "\u{0301}file"))
    XCTAssertNil(try fixture.modificationDate(relativePath: "/\u{0301}file"))
  }

  func testEntryCancelledRootOpenThrowsCancellationWithUncancelledControl() async throws {
    XCTAssertTrue(try OwnedDirectory.open(path: "/").matchesCurrentPath)
    let task = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try OwnedDirectory.open(path: "/")
        XCTFail("Entry-cancelled root open must throw CancellationError")
      } catch { XCTAssertTrue(error is CancellationError, "Expected CancellationError, received \(error)") }
    }
    await task.value
  }
}

// The lock protects native component observations shared with the owned traversal task.
private final class OwnedComponentVisits: @unchecked Sendable {
  private let lock = NSLock()
  private var visited: [String] = []
  private var observedDescriptor: Int32?
  func record(_ name: String, descriptor: Int32) {
    lock.withLock {
      visited.append(name)
      if name == "cancel-here" { observedDescriptor = descriptor }
    }
  }
  var names: [String] { lock.withLock { visited } }
  var cancelledDescriptor: Int32? { lock.withLock { observedDescriptor } }
}
