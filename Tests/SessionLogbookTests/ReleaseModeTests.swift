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

  /// The unsigned path runs the entry point's own signing, archiving and cask lines against a bundle whose name has a space.
  func testUnsignedReleaseArchivesTheSpacedBundleAndRewritesOnlyVersionAndChecksum() throws {
    let files = FileManager.default
    let root = try makeTemporaryDirectory(prefix: "ReleaseArchive")
    defer { try? files.removeItem(at: root) }
    let scripts = root.appendingPathComponent("scripts")
    try ScriptFixture.makeDirectory(scripts)
    for name in ["release-mode.sh", "release.sh"] {
      try files.copyItem(at: ScriptFixture.script(name), to: scripts.appendingPathComponent(name))
    }
    try Data(
      #"""
      #!/bin/bash
      APP_NAME="SessionLogbook"
      MCP_NAME="session-logbook-mcp"
      SHORT_VERSION="9.8.7"
      assemble_bundle() {
        APP="$PWD/Session Logbook.app"
        mkdir -p "$APP/Contents/MacOS"
        touch "$APP/Contents/MacOS/$APP_NAME" "$APP/Contents/MacOS/$MCP_NAME"
      }

      """#.utf8
    ).write(to: scripts.appendingPathComponent("common.sh"))
    let stubs = root.appendingPathComponent("stubs")
    try ScriptFixture.makeDirectory(stubs)
    try ScriptFixture.writeExecutable("#!/bin/sh\nexit 0\n", to: stubs.appendingPathComponent("security"))
    try ScriptFixture.writeExecutable(ScriptFixture.codesignStub, to: stubs.appendingPathComponent("codesign"))
    let cask = root.appendingPathComponent("cask.rb")
    try Data("cask \"fixture\" do\n  version \"0.0.0\"\n  sha256 \"old\"\n  app \"Fixture.app\"\nend\n".utf8).write(to: cask)

    let result = try ScriptFixture.bash(
      [scripts.appendingPathComponent("release.sh").path],
      environment: ["SIGN_IDENTITY": "", "ALLOW_UNSIGNED": "1", "TAP_CASK": cask.path], stubs: stubs)
    XCTAssertEqual(result.status, 0, result.standardError)

    let archive = root.appendingPathComponent("SessionLogbook.zip")
    let listing = try ScriptFixture.bash(["-c", #"/usr/bin/zipinfo -1 "$1""#, "list-archive", archive.path])
    XCTAssertEqual(listing.status, 0, listing.standardError)
    let entries = listing.standardOutput.split(separator: "\n").map(String.init)
    XCTAssertTrue(entries.contains("Session Logbook.app/Contents/MacOS/session-logbook-mcp"), "\(entries)")
    XCTAssertTrue(entries.allSatisfy { $0.hasPrefix("Session Logbook.app/") }, "\(entries)")

    let digest = try ScriptFixture.bash(["-c", #"/usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'"#, "digest", archive.path])
    let checksum = digest.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    XCTAssertEqual(checksum.count, 64, digest.standardError)
    XCTAssertEqual(
      try String(contentsOf: cask, encoding: .utf8),
      "cask \"fixture\" do\n  version \"9.8.7\"\n  sha256 \"\(checksum)\"\n  app \"Fixture.app\"\nend\n")
  }
}
