import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class GitFixtureIsolationTests: XCTestCase {
  func testOwnedFixtureQueriesIgnoreChildLocalRepositoryPoisonAndKeepNativeBinding() throws {
    let fixture = try NativeOwnershipFixture(prefix: "OwnedQueryIsolation")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    let decoy = fixture.directory.appendingPathComponent("decoy")
    try initializeRepository(at: repository, branch: "feature/owned")
    try initializeRepository(at: decoy, branch: "feature/decoy")
    try runGit(["commit", "--allow-empty", "-m", "Decoy identity"], at: decoy)
    let decoyHEAD = try fixtureGit(["rev-parse", "HEAD"], at: decoy)
    let expectedHEAD = try fixtureGit(["rev-parse", "HEAD"], at: repository)
    XCTAssertNotEqual(expectedHEAD, decoyHEAD)
    let owned = try OwnedDirectory.open(path: repository.path)
    let poison = [
      "GIT_DIR": decoy.appendingPathComponent(".git").path, "GIT_WORK_TREE": decoy.path, "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
    ]
    for (arguments, expected) in [
      (["symbolic-ref", "--quiet", "HEAD"], Data("refs/heads/feature/owned\n".utf8)), (["rev-parse", "HEAD"], expectedHEAD),
      (["rev-parse", "--absolute-git-dir"], Data((canonicalPath(repository.appendingPathComponent(".git")) + "\n").utf8)),
    ] {
      let result = try captureFixtureGit(arguments, directory: owned, options: FixtureGitOptions(inherited: poison))
      XCTAssertEqual(result.status, 0)
      XCTAssertEqual(result.standardOutput, expected, "Owned native Git query must ignore child-local decoy selection")
    }
    XCTAssertEqual(try fixtureGit(["rev-parse", "HEAD"], at: decoy), decoyHEAD)
  }

  func testSharedRunGitIgnoresExplicitInheritedPoison() throws {
    let fixture = try NativeOwnershipFixture(prefix: "SharedGitIsolation")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    for (index, inherited) in try poisonedEnvironments(in: fixture).enumerated() {
      let branch = "topic/\(index)"
      XCTAssertNoThrow(
        try runGit(["switch", "-c", branch], at: repository, inherited: inherited), "Shared fixture must ignore inherited Git poison")
      XCTAssertNoThrow(
        try runGit(["commit", "--allow-empty", "-m", branch], at: repository, inherited: inherited),
        "Shared fixture must ignore inherited Git poison")
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--short", "HEAD"], at: repository), Data((branch + "\n").utf8),
        "Shared fixture must mutate only its owned repository")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("hook-ran").path))
  }

  func testUnicodeGitIgnoresExplicitInheritedPoisonAndRetainsFixedDates() throws {
    let fixture = try NativeOwnershipFixture(prefix: "UnicodeGitIsolation")
    defer { fixture.clean() }
    for (index, inherited) in try poisonedEnvironments(in: fixture).enumerated() {
      var created: UnicodeGitFixture?
      XCTAssertNoThrow(
        created = try UnicodeGitFixture(defaultBranch: "native/\(index)", inherited: inherited),
        "Unicode fixture must ignore inherited Git poison")
      guard let created else { continue }
      defer { created.remove() }
      let branch = "topic/cafe\u{0301}/\(index)"
      XCTAssertNoThrow(
        try UnicodeGitFixture.git(["switch", "-c", branch], at: created.repository, inherited: inherited),
        "Unicode fixture must ignore inherited Git poison")
      XCTAssertNoThrow(
        try UnicodeGitFixture.git(["commit", "--allow-empty", "-m", "Topic"], at: created.repository, inherited: inherited),
        "Unicode fixture must ignore inherited Git poison")
      XCTAssertEqual(
        try UnicodeGitFixture.git(["symbolic-ref", "--short", "HEAD"], at: created.repository), Data((branch + "\n").utf8),
        "Unicode fixture must mutate only its owned repository")
      XCTAssertEqual(
        try UnicodeGitFixture.git(["log", "-1", "--format=%at %ct"], at: created.repository), Data("1700000000 1700000000\n".utf8),
        "Unicode fixture dates must override inherited dates after restriction")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("hook-ran").path))
  }

  func testUnicodeConstructionRemovesNativeCreationAfterActualGitSetupFailure() throws {
    let survivor = try NativeOwnershipFixture(prefix: "GitSetupSurvivor")
    defer { survivor.clean() }
    var created: URL?
    var creation: NativeDirectoryCreationIdentity?
    defer { removeFailedCreationIfPresent(created, creation) }
    XCTAssertThrowsError(
      try UnicodeGitFixture(
        defaultBranch: "bad..branch",
        didCreate: {
          created = $0
          creation = try? NativeDirectoryCreationIdentity(at: $0)
        })
    ) {
      let error = $0 as NSError
      XCTAssertEqual(error.domain, "UnicodeGitProducerTests.Git")
      XCTAssertEqual(error.code, 128)
      XCTAssertTrue(error.localizedDescription.contains("invalid initial branch name"), "Actual Git init refusal must be retained")
    }
    assertFailedCreationAbsent(try XCTUnwrap(created), creation: try XCTUnwrap(creation), phase: "Git setup")
    XCTAssertTrue(survivor.owned.matchesCurrentPath, "Unrelated native creation must survive Git setup cleanup")
  }

  func testUnicodeConstructionRemovesNativeCreationAfterActualPostSetupOpenFailure() throws {
    let survivor = try NativeOwnershipFixture(prefix: "GitOpenSurvivor")
    defer { survivor.clean() }
    var created: URL?
    var creation: NativeDirectoryCreationIdentity?
    defer { removeFailedCreationIfPresent(created, creation) }
    XCTAssertThrowsError(
      try UnicodeGitFixture(
        didCreate: {
          created = $0
          creation = try? NativeDirectoryCreationIdentity(at: $0)
        },
        openDirectory: { path in
          let repository = URL(fileURLWithPath: path).appendingPathComponent("repo")
          XCTAssertEqual(try UnicodeGitFixture.git(["symbolic-ref", "--short", "HEAD"], at: repository), Data("main\n".utf8))
          return try OwnedDirectory.open(path: URL(fileURLWithPath: path).appendingPathComponent("missing").path)
        })
    ) {
      guard let created else { return XCTFail("Native creation must precede the failing open") }
      let path = created.appendingPathComponent("missing").path
      assertNativePOSIXRefusal($0, code: ENOENT, operation: "Open directory component missing in \(path)")
    }
    assertFailedCreationAbsent(try XCTUnwrap(created), creation: try XCTUnwrap(creation), phase: "Post-setup open")
    XCTAssertTrue(survivor.owned.matchesCurrentPath, "Unrelated native creation must survive post-setup open cleanup")
  }

  func testUnicodeConstructionRejectsUnrelatedOpenedIdentityAndPreservesIt() throws {
    let survivor = try NativeOwnershipFixture(prefix: "GitIdentitySurvivor")
    defer { survivor.clean() }
    var created: URL?
    var creation: NativeDirectoryCreationIdentity?
    var transferred: UnicodeGitFixture?
    defer {
      transferred?.remove()
      removeFailedCreationIfPresent(created, creation)
    }
    XCTAssertThrowsError(
      transferred = try UnicodeGitFixture(
        didCreate: {
          created = $0
          creation = try? NativeDirectoryCreationIdentity(at: $0)
        }, openDirectory: { _ in survivor.owned }), "Unrelated opened identity must not acquire fixture cleanup"
    ) {
      guard let created else { return XCTFail("Native creation must precede ownership transfer") }
      guard case LogbookError.invalid(let message) = $0 else { return XCTFail("Ownership transfer must retain its identity refusal") }
      XCTAssertEqual(message, "Opened fixture does not match its native creation identity: \(created.path)")
    }
    assertFailedCreationAbsent(try XCTUnwrap(created), creation: try XCTUnwrap(creation), phase: "Ownership transfer")
    XCTAssertTrue(survivor.owned.matchesCurrentPath, "Unrelated opened native creation must survive refused transfer")
  }

  private func poisonedEnvironments(in fixture: NativeOwnershipFixture) throws -> [[String: String]] {
    let decoy = fixture.directory.appendingPathComponent("decoy")
    try initializeRepository(at: decoy)
    let hooks = fixture.directory.appendingPathComponent("hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
    let hook = hooks.appendingPathComponent("pre-commit")
    try Data("#!/bin/sh\n: > '\(fixture.directory.path)/hook-ran'\nexit 1\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
    let config = fixture.directory.appendingPathComponent("poison.config")
    let configuration = "[core]\n hooksPath = \(hooks.path)\n[commit]\n gpgSign = true\n[gpg]\n program = \(hook.path)\n"
    try Data(configuration.utf8).write(to: config)
    let xdg = fixture.directory.appendingPathComponent("xdg/git")
    try FileManager.default.createDirectory(at: xdg, withIntermediateDirectories: true)
    try Data(configuration.utf8).write(to: xdg.appendingPathComponent("config"))
    let home = fixture.directory.appendingPathComponent("git-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    try Data(configuration.utf8).write(to: home.appendingPathComponent(".gitconfig"))
    return [
      ["GIT_DIR": decoy.appendingPathComponent(".git").path, "GIT_WORK_TREE": decoy.path], ["GIT_CONFIG_GLOBAL": config.path],
      ["GIT_CONFIG_SYSTEM": config.path, "GIT_CONFIG_NOSYSTEM": "0"],
      ["HOME": home.path, "XDG_CONFIG_HOME": fixture.directory.appendingPathComponent("xdg").path],
      [
        "GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": hooks.path,
        "GIT_CONFIG_KEY_1": "commit.gpgSign", "GIT_CONFIG_VALUE_1": "true", "GIT_AUTHOR_DATE": "1800000000 +0000",
        "GIT_COMMITTER_DATE": "1800000000 +0000",
      ],
    ].map { ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }.merging($0) { _, poison in poison } }
  }

  private func assertFailedCreationAbsent(
    _ path: URL, creation: NativeDirectoryCreationIdentity, phase: String, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(path.path, creation.canonical, file: file, line: line)
    var information = stat()
    let result = lstat(path.path, &information)
    let errorNumber = errno
    XCTAssertEqual(result, -1, "\(phase) failure must remove its native creation", file: file, line: line)
    XCTAssertEqual(errorNumber, ENOENT, "\(phase) failure must establish native absence", file: file, line: line)
  }

  private func removeFailedCreationIfPresent(_ path: URL?, _ creation: NativeDirectoryCreationIdentity?) {
    guard let path, let creation else { return }
    var information = stat()
    if lstat(path.path, &information) == 0 { XCTAssertNoThrow(try creation.remove(at: path)) }
  }
}
