import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

final class GitHubMCPProfileTests: XCTestCase {
  func testOwnerSelectsOnlyItsMappedHelperAndUnmappedOwnerKeepsSavedCredential() throws {
    let mappings = ["example": "work", "sample": "personal"]
    for (owner, expected) in [("Example", GitHubMCPProfile.work), ("SAMPLE", .personal)] {
      let token = try GitHubMCPProfile.token(
        owner: owner, profiles: mappings,
        saved: { _ in
          XCTFail("Unexpected fallback");
          return nil
        }
      ) {
        XCTAssertEqual($0, expected)
        return Data(#"{"Authorization":"Bearer fixture","X-Ignored":"unused"}"#.utf8)
      }
      XCTAssertEqual(token, "fixture")
    }
    let token = try GitHubMCPProfile.token(
      owner: "Example-Other", profiles: mappings,
      saved: {
        XCTAssertEqual($0, "example-other");
        return "saved"
      }
    ) { _ in
      XCTFail("Unexpected helper");
      return Data()
    }
    XCTAssertEqual(token, "saved")
  }

  func testMappedFailureDoesNotFallBackOrDiscloseHelperOutput() {
    for (source, payload) in [
      ("typo", "{}"), ("work", "malformed"), ("personal", #"{"Authorization":"Basic private"}"#),
      ("work", #"{"Authorization":"Bearer private\r\nHeader: value"}"#), ("work", #"{"Authorization":"Bearer "}"#),
    ] {
      XCTAssertThrowsError(
        try GitHubMCPProfile.token(
          owner: "org", profiles: ["org": source],
          saved: { _ in
            XCTFail("Unexpected fallback");
            return nil
          }
        ) { _ in Data(payload.utf8) }
      ) { error in
        XCTAssertTrue(error is LogbookError)
        XCTAssertFalse(error.localizedDescription.contains("private"))
      }
    }
    XCTAssertThrowsError(
      try GitHubMCPProfile.token(owner: "org", profiles: ["org": "work"], saved: { _ in nil }) { _ in throw CancellationError() }
    ) { XCTAssertTrue($0 is CancellationError) }
  }

  func testHelperUsesFixedExecutableInSelectedHomeAndRejectsFailedOutput() throws {
    let home = try makeTemporaryDirectory(prefix: "CredentialHelper")
    defer { try? FileManager.default.removeItem(at: home) }
    let directory = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    func install(_ name: String, _ script: String) throws {
      let path = directory.appendingPathComponent(name)
      try Data(("#!/bin/sh\n" + script).utf8).write(to: path)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }
    try install("github-work-mcp-headers", "printf '%s' work")
    try install("github-personal-mcp-headers", "printf '%s' private; exit 1")
    let capture = SubprocessCapture(runtime: fixtureRuntime)
    XCTAssertEqual(try GitHubMCPProfile.work.readHeaders(home: home, capture: capture), Data("work".utf8))
    XCTAssertThrowsError(try GitHubMCPProfile.personal.readHeaders(home: home, capture: capture)) {
      XCTAssertEqual($0.localizedDescription, "GitHub MCP header helper failed.")
    }
  }
  func testUnknownProfileRejectsBeforeEitherCredentialProvider() {
    XCTAssertThrowsError(
      try GitHubMCPProfile.token(
        owner: "org", profiles: ["org": "typo"],
        saved: { _ in
          XCTFail("Unknown profile must not use saved credentials");
          return nil
        },
        headers: { _ in
          XCTFail("Unknown profile must not invoke a helper");
          return Data(#"{"Authorization":"Bearer valid"}"#.utf8)
        })
    ) { XCTAssertEqual($0.localizedDescription, "Choose a GitHub account in Settings → GitHub.") }
  }

  func testThrownHelperErrorIsRedactedAndIdentifiesActualHelper() {
    for profile in GitHubMCPProfile.allCases {
      XCTAssertThrowsError(
        try GitHubMCPProfile.token(
          owner: "org", profiles: ["org": profile.rawValue],
          saved: { _ in
            XCTFail("Mapped failures must not use saved credentials");
            return nil
          }, headers: { _ in throw LogbookError.invalid("sensitive-fixture-sentinel") })
      ) {
        XCTAssertEqual(
          $0.localizedDescription,
          "Couldn’t read credentials from \(profile.title). Check ~/.local/bin/\(profile.helperName) using the README’s GitHub setup guidance."
        )
      }
    }
  }

  func testMappingPreferencesRouteAbsentValidAndRejectMalformedValues() throws {
    let directory = try makeTemporaryDirectory(prefix: "AccountPreferences")
    defer { try? FileManager.default.removeItem(at: directory) }
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    func resolve() throws -> String? {
      try GitHubMCPProfile.token(owner: "Org", profiles: GitHubMCPProfile.mappings(in: preferences), saved: { _ in "saved" }) { _ in
        Data(#"{"Authorization":"Bearer mapped"}"#.utf8)
      }
    }
    XCTAssertEqual(try GitHubMCPProfile.mappings(in: preferences), [:])
    XCTAssertEqual(try resolve(), "saved")
    preferences.set(["org": "personal"], forKey: GitHubMCPProfile.preferencesKey)
    XCTAssertEqual(try resolve(), "mapped")
    for malformed: Any in ["invalid", ["org": 1], ["work"]] {
      preferences.set(malformed, forKey: GitHubMCPProfile.preferencesKey)
      XCTAssertThrowsError(try resolve()) { XCTAssertEqual($0.localizedDescription, "Invalid GitHub MCP account settings.") }
    }
  }

  func testSettingsReloadOwnersAndPreserveMappingOnRemovalAndFailedSave() throws {
    let directory = try makeTemporaryDirectory(prefix: "AccountSettings")
    defer { try? FileManager.default.removeItem(at: directory) }
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    _ = try GitHubAccountSettings.map(.work, to: "first", preferences: preferences)
    preferences.set(["first": "work", "other": "personal"], forKey: GitHubMCPProfile.preferencesKey)
    XCTAssertEqual(
      try GitHubAccountSettings.map(.personal, to: "org", preferences: preferences),
      ["first": "work", "other": "personal", "org": "personal"])
    var stored: [(String, String)] = []
    let remaining = try GitHubAccountSettings.save("", owner: "org", preferences: preferences) { stored.append(($0, $1)) }
    XCTAssertEqual(remaining["org"], "personal")
    XCTAssertEqual(stored.first?.0, "org")
    XCTAssertEqual(stored.first?.1, "")
    XCTAssertThrowsError(
      try GitHubAccountSettings.save("new", owner: "org", preferences: preferences) { _, _ in
        throw LogbookError.invalid("Fixture save failure")
      }
    ) { XCTAssertEqual($0.localizedDescription, "Fixture save failure") }
    XCTAssertEqual(try GitHubMCPProfile.mappings(in: preferences)["org"], "personal")
    let saved = try GitHubAccountSettings.save("new", owner: "org", preferences: preferences) { stored.append(($0, $1)) }
    XCTAssertNil(saved["org"])
    XCTAssertNil(try GitHubMCPProfile.mappings(in: preferences)["org"])
    XCTAssertEqual(saved["other"], "personal")
    XCTAssertEqual(stored.last?.1, "new")
    preferences.set("invalid", forKey: GitHubMCPProfile.preferencesKey)
    XCTAssertThrowsError(
      try GitHubAccountSettings.save("keep-entered-token", owner: "org", preferences: preferences) { _, _ in
        XCTFail("Malformed settings must fail before persisting a separate credential")
      }
    ) { XCTAssertEqual($0.localizedDescription, "Invalid GitHub MCP account settings.") }
    XCTAssertEqual(preferences.string(forKey: GitHubMCPProfile.preferencesKey), "invalid")
  }

  func testSettingsSaveStateRetainsInputAndFailureThenClearsOnlyOnSuccess() throws {
    let directory = try makeTemporaryDirectory(prefix: "AccountSaveState")
    defer { try? FileManager.default.removeItem(at: directory) }
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    var state = GitHubAccountSettingsState(profiles: ["org": "work"], token: "entered-token", message: "Previous message")
    preferences.set("invalid", forKey: GitHubMCPProfile.preferencesKey)
    state.save(state.token, owner: "org", preferences: preferences) { _, _ in
      XCTFail("Malformed settings must fail before credential persistence")
    }
    XCTAssertEqual(state.token, "entered-token")
    XCTAssertEqual(state.message, "Invalid GitHub MCP account settings.")
    XCTAssertFalse(state.message.contains("Token saved"))
    XCTAssertEqual(state.profiles, ["org": "work"])
    preferences.set(["org": "work", "other": "personal"], forKey: GitHubMCPProfile.preferencesKey)
    state.save(state.token, owner: "org", preferences: preferences) { owner, token in
      XCTAssertEqual(owner, "org")
      XCTAssertEqual(token, "entered-token")
      throw LogbookError.invalid("Fixture credential save failure")
    }
    XCTAssertEqual(state.token, "entered-token")
    XCTAssertEqual(state.message, "Fixture credential save failure")
    XCTAssertFalse(state.message.contains("Token saved"))
    XCTAssertEqual(state.profiles, ["org": "work"])
    XCTAssertEqual(try GitHubMCPProfile.mappings(in: preferences)["org"], "work")
    state.save(state.token, owner: "org", preferences: preferences) { owner, token in
      XCTAssertEqual(owner, "org")
      XCTAssertEqual(token, "entered-token")
    }
    XCTAssertEqual(state.token, "")
    XCTAssertEqual(state.message, "Token saved for org.")
    XCTAssertEqual(state.profiles, ["other": "personal"])
    XCTAssertEqual(try GitHubMCPProfile.mappings(in: preferences), ["other": "personal"])
  }

  func testHelperHonorsExplicitEnvironmentAndOutputLimit() throws {
    let fixture = try NativeOwnershipFixture(prefix: "AccountHelperBounds")
    defer { fixture.clean() }
    let directory = fixture.directory.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let helper = directory.appendingPathComponent("github-work-mcp-headers")
    func install(_ script: String) throws {
      try Data(("#!/bin/sh\n" + script).utf8).write(to: helper)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    }
    let runtime = LogbookRuntime(
      now: fixtureRuntime.now, monotonicNow: fixtureRuntime.monotonicNow, wait: fixtureRuntime.wait, sleep: fixtureRuntime.sleep,
      environment: ["RUNTIME_ONLY": "sensitive", "HOME": "wrong", "PATH": "wrong"])
    let environment = ["HOME": fixture.directory.path, "PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1"]
    let capture = SubprocessCapture(runtime: runtime, environment: environment)
    try install("printf '%s\\n' \"$HOME\" \"$PATH\" \"$PYTHONNOUSERSITE\" \"${RUNTIME_ONLY-unset}\"")
    let data = try GitHubMCPProfile.work.readHeaders(home: fixture.directory, capture: capture)
    XCTAssertEqual(String(decoding: data, as: UTF8.self), fixture.directory.path + "\n/usr/bin:/bin\n1\nunset\n")
    try install("/usr/bin/head -c 20000 /dev/zero")
    XCTAssertThrowsError(try GitHubMCPProfile.work.readHeaders(home: fixture.directory, capture: capture)) {
      guard case SubprocessError.outputLimit = $0 else { return XCTFail("Expected helper output limit, got \($0)") }
    }
  }

  func testHelperHangingScriptUsesTenSecondDeadline() throws {
    let fixture = try NativeOwnershipFixture(prefix: "AccountHelperTimeout")
    defer { fixture.clean() }
    let directory = fixture.directory.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let helper = directory.appendingPathComponent("github-work-mcp-headers")
    // A self-contained hanging shell has no descendant process to outlive capture cleanup.
    try Data("#!/bin/sh\nwhile :; do :; done\n".utf8).write(to: helper)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    let clock = ContinuousClock()
    let start = clock.now
    XCTAssertThrowsError(
      try GitHubMCPProfile.work.readHeaders(home: fixture.directory, capture: SubprocessCapture(runtime: fixtureRuntime))
    ) { guard case SubprocessError.timedOut = $0 else { return XCTFail("Expected helper timeout, got \($0)") } }
    XCTAssertLessThan(start.duration(to: clock.now), .seconds(16), "The generic twenty-second timeout must not replace the helper deadline")
  }

}
