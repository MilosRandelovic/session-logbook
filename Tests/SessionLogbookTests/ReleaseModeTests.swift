import Foundation
import XCTest

final class ReleaseModeTests: XCTestCase {
  private func choose(identity: String, allowUnsigned: String) throws -> ScriptResult {
    try ScriptFixture.bash([
      "-c", #"source "$1"; select_release_mode "$2" "$3" || exit $?; printf "IDENTITY=%s NOTARIZE=%s\n" "$IDENTITY" "$NOTARIZE""#,
      "release-mode-test", ScriptFixture.script("release-mode.sh").path, identity, allowUnsigned,
    ])
  }

  /// Copies the release entry point beside a `common.sh` whose bundle assembly only records the mode it was given and stops.
  private func makeReleaseFixture(prefix: String) throws -> (root: URL, release: URL, marker: URL) {
    let root = try makeTemporaryDirectory(prefix: prefix)
    let scripts = root.appendingPathComponent("scripts")
    try ScriptFixture.makeDirectory(scripts)
    for name in ["release-mode.sh", "release.sh"] {
      try FileManager.default.copyItem(at: ScriptFixture.script(name), to: scripts.appendingPathComponent(name))
    }
    try Data(
      #"""
      #!/bin/bash
      assemble_bundle() { printf "NOTARIZE=%s IDENTITY=%s\n" "$NOTARIZE" "$IDENTITY" > "$BUNDLE_MARKER"; return 93; }

      """#.utf8
    ).write(to: scripts.appendingPathComponent("common.sh"))
    return (root, scripts.appendingPathComponent("release.sh"), root.appendingPathComponent("bundle-mode"))
  }

  func testSignedReleaseNotarizes() throws {
    let result = try choose(identity: "Developer ID Application: Example", allowUnsigned: "0")
    XCTAssertEqual(result.status, 0)
    XCTAssertTrue(result.standardOutput.contains("IDENTITY=Developer ID Application: Example NOTARIZE=1"), result.standardOutput)
  }

  func testUnsignedPrototypeSkipsNotarization() throws {
    let result = try choose(identity: "", allowUnsigned: "1")
    XCTAssertEqual(result.status, 0)
    XCTAssertTrue(result.standardOutput.contains("IDENTITY=- NOTARIZE=0"), result.standardOutput)
  }

  func testMissingSigningIdentityFailsClosed() throws {
    let result = try choose(identity: "", allowUnsigned: "0")
    XCTAssertEqual(result.status, 1)
    XCTAssertTrue(result.standardError.contains("No Developer ID"), result.standardError)
  }

  func testReleaseEntryPointChecksModeBeforeBundleOrPublication() throws {
    let fixture = try makeReleaseFixture(prefix: "ReleaseModeUnsigned")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let stubs = fixture.root.appendingPathComponent("stubs")
    try ScriptFixture.makeDirectory(stubs)
    try ScriptFixture.writeExecutable("#!/bin/sh\nexit 0\n", to: stubs.appendingPathComponent("security"))
    for allowUnsigned in ["0", "1"] {
      let result = try ScriptFixture.bash(
        [fixture.release.path], environment: ["SIGN_IDENTITY": "", "ALLOW_UNSIGNED": allowUnsigned, "BUNDLE_MARKER": fixture.marker.path],
        stubs: stubs)
      if allowUnsigned == "0" {
        XCTAssertEqual(result.status, 1, "ALLOW_UNSIGNED=\(allowUnsigned) \(result.standardError)")
        XCTAssertTrue(result.standardError.contains("No Developer ID"), "ALLOW_UNSIGNED=\(allowUnsigned) \(result.standardError)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.marker.path), "ALLOW_UNSIGNED=\(allowUnsigned)")
      } else {
        XCTAssertEqual(result.status, 93, "ALLOW_UNSIGNED=\(allowUnsigned) \(result.standardError)")
        XCTAssertEqual(
          try String(contentsOf: fixture.marker, encoding: .utf8), "NOTARIZE=0 IDENTITY=-\n", "ALLOW_UNSIGNED=\(allowUnsigned)")
      }
      XCTAssertFalse(result.standardOutput.contains("Code-signing"), "ALLOW_UNSIGNED=\(allowUnsigned) \(result.standardOutput)")
      XCTAssertFalse(result.standardOutput.contains("Release artifact"), "ALLOW_UNSIGNED=\(allowUnsigned) \(result.standardOutput)")
    }
  }

  func testReleaseEntryPointPassesSignedModeToBundleAssembly() throws {
    let fixture = try makeReleaseFixture(prefix: "ReleaseModeSigned")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let result = try ScriptFixture.bash(
      [fixture.release.path],
      environment: ["SIGN_IDENTITY": "Developer ID Application: Example", "ALLOW_UNSIGNED": "0", "BUNDLE_MARKER": fixture.marker.path])
    XCTAssertEqual(result.status, 93, result.standardError)
    XCTAssertEqual(try String(contentsOf: fixture.marker, encoding: .utf8), "NOTARIZE=1 IDENTITY=Developer ID Application: Example\n")
    XCTAssertFalse(result.standardOutput.contains("Code-signing"), result.standardOutput)
  }
}
