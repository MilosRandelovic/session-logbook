import Foundation
import XCTest

@testable import LogbookCore

struct ScriptResult {
  let status: Int32
  let standardOutput: String
  let standardError: String
}

enum ScriptFixture {
  static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()

  static func script(_ name: String) -> URL { repository.appendingPathComponent("scripts").appendingPathComponent(name) }

  /// A `codesign` stand-in that succeeds only when its last argument is an existing path, so a bundle path split at a space fails.
  static let codesignStub = "#!/bin/sh\nfor last; do :; done\n[ -e \"$last\" ]\n"

  static func bash(
    _ arguments: [String], environment: [String: String] = [:], stubs: URL? = nil, timeout: TimeInterval = 60,
    maximumOutputBytes: Int = 8 * 1_024 * 1_024
  ) throws -> ScriptResult {
    var merged = fixtureRuntime.environment.merging(environment) { _, new in new }
    if let stubs { merged["PATH"] = stubs.path + ":" + (merged["PATH"] ?? "/usr/bin:/bin") }
    let output = try SubprocessCapture(runtime: fixtureRuntime).run(
      executable: URL(fileURLWithPath: "/bin/bash"), arguments: arguments, timeout: timeout, maximumOutputBytes: maximumOutputBytes,
      environment: merged, afterLaunch: nil)
    return ScriptResult(
      status: output.status, standardOutput: String(decoding: output.standardOutput, as: UTF8.self),
      standardError: String(decoding: output.standardError, as: UTF8.self))
  }

  static func writeExecutable(_ contents: String, to url: URL) throws {
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }

  static func makeDirectory(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
}

struct BundleFixtureError: Error, CustomStringConvertible { let description: String }

enum BundleFixture {
  /// Assembles the app bundle in `root` with the repository's own scripts and stubbed build tools, and returns its `Contents` directory.
  static func assemble(at root: URL, failIntermediate: Bool = false) throws -> URL {
    let files = FileManager.default
    let scripts = root.appendingPathComponent("scripts")
    try ScriptFixture.makeDirectory(scripts)
    let common = try String(contentsOf: ScriptFixture.script("common.sh"), encoding: .utf8) + "\nSHORT_VERSION=\"9.8.7\"\n"
    try Data(common.utf8).write(to: scripts.appendingPathComponent("common.sh"))
    try files.copyItem(at: ScriptFixture.script("build-app.sh"), to: scripts.appendingPathComponent("build-app.sh"))
    try files.copyItem(at: ScriptFixture.repository.appendingPathComponent("Integrations"), to: root.appendingPathComponent("Integrations"))
    let icon = root.appendingPathComponent("Assets/AppIcon.icon")
    try ScriptFixture.makeDirectory(icon)
    try Data("fixture".utf8).write(to: icon.appendingPathComponent("icon.json"))
    let binaries = root.appendingPathComponent("bin")
    try ScriptFixture.makeDirectory(binaries)
    for name in ["SessionLogbook", "session-logbook-mcp"] {
      try ScriptFixture.writeExecutable("#!/bin/sh\n", to: binaries.appendingPathComponent(name))
    }
    let stubs = root.appendingPathComponent("stubs")
    try ScriptFixture.makeDirectory(stubs)
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      if [ "$FAIL_SWIFT_BUILD" = 1 ] && [ "$1" = build ] && [ "$4" != --show-bin-path ]; then echo "SWIFT_BUILD_FAILURE_SENTINEL" >&2; exit 9; fi
      if [ "$1" = build ] && [ "$4" = --show-bin-path ]; then echo "$FAKE_BIN"; fi

      """#, to: stubs.appendingPathComponent("swift"))
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      if [ "$1" = --sdk ] && [ "$2" = macosx ] && [ "$3" = --show-sdk-version ]; then echo 15.0; exit 0; fi
      if [ "$1" != actool ]; then exit 2; fi
      if [ "$2" != "$ICON_SOURCE" ] || [ ! -d "$2" ] || [ ! -f "$2/icon.json" ]; then exit 2; fi
      while [ "$#" -gt 0 ]; do
        if [ "$1" = --compile ]; then shift; target="$1"; fi
        shift
      done
      touch "$target/AppIcon.icns" "$target/Assets.car"

      """#, to: stubs.appendingPathComponent("xcrun"))
    try ScriptFixture.writeExecutable(ScriptFixture.codesignStub, to: stubs.appendingPathComponent("codesign"))
    let result = try ScriptFixture.bash(
      [scripts.appendingPathComponent("build-app.sh").path],
      environment: ["FAKE_BIN": binaries.path, "FAIL_SWIFT_BUILD": failIntermediate ? "1" : "0", "ICON_SOURCE": icon.path], stubs: stubs)
    guard result.status == 0 else {
      throw BundleFixtureError(description: "assemble_bundle failed: \(result.standardOutput)\n\(result.standardError)")
    }
    return root.appendingPathComponent("Session Logbook.app/Contents")
  }
}
