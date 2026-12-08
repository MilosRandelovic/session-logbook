import Foundation
import XCTest

final class IconPackagingTests: XCTestCase {
  private struct IconAssembly {
    let icnsExists: Bool
    let catalogExists: Bool
    let sipsCalls: [[String]]
    let source: String
    let members: [String]
    let standardOutput: String
    let actoolArguments: [String]
    let status: Int32
    let iconutilCalled: Bool
  }

  private func lines(_ url: URL) -> [String] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
  }

  private func assemble(actoolStatus: Int, sipsFailureAt: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws
    -> IconAssembly
  {
    let files = FileManager.default
    let root = try makeTemporaryDirectory(prefix: "IconPackaging")
    defer { try? files.removeItem(at: root) }
    let assets = root.appendingPathComponent("Assets")
    try ScriptFixture.makeDirectory(assets)
    try files.copyItem(
      at: ScriptFixture.repository.appendingPathComponent("Assets/AppIcon.icon"), to: assets.appendingPathComponent("AppIcon.icon"))
    try Data("fixture".utf8).write(to: assets.appendingPathComponent("AppIcon.png"))
    let contents = root.appendingPathComponent("Session Logbook.app/Contents")
    try ScriptFixture.makeDirectory(contents.appendingPathComponent("Resources"))
    let stubs = root.appendingPathComponent("bin")
    try ScriptFixture.makeDirectory(stubs)
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      if [ "$1" != actool ]; then exit 2; fi
      printf '%s\n' "$@" > "$ACTOOL_LOG"
      if [ "$2" != "$ICON_SOURCE" ] || [ ! -d "$2" ] || [ ! -f "$2/icon.json" ]; then exit 2; fi
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --compile ]; then shift; target="$1"; fi
        shift
      done
      if [ "$ICON_ACTOOL_STATUS" != 0 ]; then exit "$ICON_ACTOOL_STATUS"; fi
      touch "$target/AppIcon.icns" "$target/Assets.car"

      """#, to: stubs.appendingPathComponent("xcrun"))
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      printf '%s\n' "$*" >> "$SIPS_LOG"
      if [ "$(wc -l < "$SIPS_LOG")" -eq "$ICON_SIPS_FAIL_AT" ]; then exit 19; fi
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --out ]; then shift; touch "$1"; fi
        shift
      done

      """#, to: stubs.appendingPathComponent("sips"))
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      printf '%s\n' "$@" > "$ICONUTIL_LOG"
      if [ "$#" -ne 5 ] || [ "$1" != -c ] || [ "$2" != icns ] || [ "$3" != "$ICONSET" ] || [ "$4" != -o ] || [ "$5" != "$ICON_OUTPUT" ]; then exit 2; fi
      test -d "$3" || exit 3
      touch "$5"

      """#, to: stubs.appendingPathComponent("iconutil"))
    let sipsLog = root.appendingPathComponent("sips.log")
    let actoolLog = root.appendingPathComponent("actool.log")
    let iconutilLog = root.appendingPathComponent("iconutil.log")
    let iconset = root.appendingPathComponent(".build/SessionLogbook.iconset")
    let result = try ScriptFixture.bash(
      [
        "-c", #"set -euo pipefail; source "$1"; assemble_icon "$2" "$3""#, "icon-test", ScriptFixture.script("common.sh").path, root.path,
        contents.path,
      ],
      environment: [
        "ICON_ACTOOL_STATUS": String(actoolStatus), "ICON_SIPS_FAIL_AT": String(sipsFailureAt), "SIPS_LOG": sipsLog.path,
        "ACTOOL_LOG": actoolLog.path, "ICONUTIL_LOG": iconutilLog.path, "ICON_SOURCE": assets.appendingPathComponent("AppIcon.icon").path,
        "ICONSET": iconset.path, "ICON_OUTPUT": contents.appendingPathComponent("Resources/AppIcon.icns").path,
      ], stubs: stubs)
    if sipsFailureAt != 0 {
      XCTAssertNotEqual(result.status, 0, result.standardError, file: file, line: line)
    } else {
      XCTAssertEqual(result.status, 0, result.standardError, file: file, line: line)
    }
    let members = ((try? files.contentsOfDirectory(atPath: iconset.path)) ?? []).filter { $0.hasSuffix(".png") }.sorted()
    return IconAssembly(
      icnsExists: files.fileExists(atPath: contents.appendingPathComponent("Resources/AppIcon.icns").path),
      catalogExists: files.fileExists(atPath: contents.appendingPathComponent("Resources/Assets.car").path),
      sipsCalls: lines(sipsLog).map { $0.split(separator: " ").map(String.init) },
      source: assets.appendingPathComponent("AppIcon.png").path, members: members, standardOutput: result.standardOutput,
      actoolArguments: lines(actoolLog), status: result.status, iconutilCalled: files.fileExists(atPath: iconutilLog.path))
  }

  func testCompiledIconPath() throws {
    let result = try assemble(actoolStatus: 0)
    let assets = URL(fileURLWithPath: result.source).deletingLastPathComponent()
    let compiled = assets.deletingLastPathComponent().appendingPathComponent(".build/SessionLogbook-icon-assets").path
    XCTAssertEqual(
      result.actoolArguments,
      [
        "actool", assets.appendingPathComponent("AppIcon.icon").path, "--compile", compiled, "--platform", "macosx",
        "--minimum-deployment-target", "14.0", "--app-icon", "AppIcon", "--output-partial-info-plist", compiled + "/partial.plist",
        "--standalone-icon-behavior", "all",
      ])
    XCTAssertTrue(result.icnsExists)
    XCTAssertTrue(result.catalogExists)
    XCTAssertEqual(result.sipsCalls, [])
    XCTAssertEqual(result.members, [])
  }

  func testRenderedFallbackPath() throws {
    let result = try assemble(actoolStatus: 1)
    XCTAssertTrue(result.icnsExists)
    XCTAssertFalse(result.catalogExists)
    let expected = [
      (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"), (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"), (128, "icon_128x128.png"),
      (256, "icon_128x128@2x.png"), (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"), (512, "icon_512x512.png"),
      (1024, "icon_512x512@2x.png"),
    ]
    let iconset = URL(fileURLWithPath: result.source).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
      ".build/SessionLogbook.iconset")
    XCTAssertEqual(
      result.sipsCalls,
      expected.map { size, name in ["-z", String(size), String(size), result.source, "--out", iconset.appendingPathComponent(name).path] })
    XCTAssertEqual(result.members, expected.map(\.1).sorted())
    XCTAssertTrue(result.standardOutput.contains("fallback icon"), result.standardOutput)
  }

  func testAssembleBundleInvokesIconPackaging() throws {
    let files = FileManager.default
    let root = try makeTemporaryDirectory(prefix: "BundleFixture")
    defer { try? files.removeItem(at: root) }
    let contents = try BundleFixture.assemble(at: root)
    for path in ["MacOS/SessionLogbook", "MacOS/session-logbook-mcp", "Resources/AppIcon.icns", "Resources/Assets.car"] {
      var isFileDirectory: ObjCBool = true
      XCTAssertTrue(files.fileExists(atPath: contents.appendingPathComponent(path).path, isDirectory: &isFileDirectory), path)
      XCTAssertFalse(isFileDirectory.boolValue, path)
    }
    let integrations = contents.appendingPathComponent("Resources/Integrations")
    func object(_ url: URL) throws -> [String: Any] {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], url.path)
    }
    let grok = integrations.appendingPathComponent("Grok/plugins/session-logbook")
    XCTAssertEqual(try object(grok.appendingPathComponent(".claude-plugin/plugin.json"))["version"] as? String, "9.8.7")
    let hooks = try XCTUnwrap(try object(grok.appendingPathComponent("hooks/hooks.json"))["hooks"] as? [String: Any])
    let postToolUse = try XCTUnwrap((hooks["PostToolUse"] as? [[String: Any]])?.first)
    XCTAssertEqual((postToolUse["hooks"] as? [[String: Any]])?.first?["type"] as? String, "command")
    let servers = try XCTUnwrap(try object(grok.appendingPathComponent(".mcp.json"))["mcpServers"] as? [String: Any])
    XCTAssertEqual((servers["session-logbook"] as? [String: Any])?["env"] as? [String: String], ["SESSIONLOGBOOK_HARNESS": "grok"])
    var isDirectory: ObjCBool = true
    XCTAssertTrue(files.fileExists(atPath: grok.appendingPathComponent("skills/session-logbook/SKILL.md").path, isDirectory: &isDirectory))
    XCTAssertFalse(isDirectory.boolValue)
    for (harness, marketplace, manifest) in [
      ("Codex", ".agents/plugins/marketplace.json", ".codex-plugin/plugin.json"),
      ("ClaudeCode", ".claude-plugin/marketplace.json", ".claude-plugin/plugin.json"),
    ] {
      let harnessRoot = integrations.appendingPathComponent(harness)
      let plugin = harnessRoot.appendingPathComponent("plugins/session-logbook")
      for url in [
        harnessRoot.appendingPathComponent(marketplace), plugin.appendingPathComponent(manifest),
        plugin.appendingPathComponent("hooks/hooks.json"), plugin.appendingPathComponent(".mcp.json"),
      ] { XCTAssertNoThrow(try object(url), url.path) }
    }
  }

  func testDirectIconStopsAfterIntermediateSipsFailure() throws {
    let result = try assemble(actoolStatus: 1, sipsFailureAt: 3)
    XCTAssertNotEqual(result.status, 0)
    XCTAssertEqual(result.sipsCalls.count, 3)
    XCTAssertFalse(result.iconutilCalled)
    XCTAssertFalse(result.icnsExists)
    XCTAssertFalse(result.catalogExists)
  }

  func testBundleFixtureStopsAfterIntermediateFailure() throws {
    let root = try makeTemporaryDirectory(prefix: "BundleFixtureFailure")
    defer { try? FileManager.default.removeItem(at: root) }
    XCTAssertThrowsError(try BundleFixture.assemble(at: root, failIntermediate: true)) { error in
      let message = String(describing: error)
      XCTAssertTrue(message.contains("SWIFT_BUILD_FAILURE_SENTINEL"), message)
      XCTAssertEqual(message.components(separatedBy: "==>").count - 1, 1, message)
      XCTAssertFalse(message.contains("Icon Composer unavailable"), message)
    }
    let bundles = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".app") }
    XCTAssertEqual(bundles, [], "A failed build left a bundle behind")
  }
}
