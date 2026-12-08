import Foundation
import XCTest

@testable import LogbookCore

final class ValidationWiringTests: XCTestCase {
  private struct CoverageFixture {
    let root: URL
    let scripts: URL
    let stubs: URL
    let coverage: URL
    let swiftArguments: URL
  }

  private static let buildDirectory = ".build/debug"
  private static let targetTestBinary = buildDirectory + "/SessionLogbookTests.xctest/Contents/MacOS/SessionLogbookTests"
  private static let packageTestBinary = buildDirectory + "/SessionLogbookPackageTests.xctest/Contents/MacOS/SessionLogbookPackageTests"
  private static let mcpBinary = buildDirectory + "/session-logbook-mcp"

  /// Copies the repository's coverage.sh into a temporary root and installs a stub `swift` that records its argv, prints a coverage
  /// path under `.build/debug`, and ends the test run with `SWIFT_TEST_STATUS`. The caller removes `root`.
  private func makeCoverageFixture(prefix: String) throws -> CoverageFixture {
    let root = try makeTemporaryDirectory(prefix: prefix)
    let scripts = root.appendingPathComponent("scripts")
    let stubs = root.appendingPathComponent("bin")
    for path in [scripts, stubs] { try ScriptFixture.makeDirectory(path) }
    let coverage = scripts.appendingPathComponent("coverage.sh")
    try FileManager.default.copyItem(at: ScriptFixture.script("coverage.sh"), to: coverage)
    try ScriptFixture.writeExecutable(
      """
      #!/bin/sh
      printf '%s\\0' "$#" "$@" >> "$SWIFT_ARGUMENTS"
      if [ "$#" -eq 2 ] && [ "$1" = test ] && [ "$2" = --show-codecov-path ]; then
        echo coverage-preparation-ran >&2
        echo \(Self.buildDirectory)/codecov/fixture.json
      elif [ "$#" -eq 5 ] && [ "$1" = test ] && [ "$2" = --parallel ] && [ "$3" = --enable-code-coverage ] && [ "$4" = --explicit-target-dependency-import-check ] && [ "$5" = error ]; then
        echo swift-ran
        exit "${SWIFT_TEST_STATUS:-0}"
      else
        echo unexpected-swift-argv >&2
        exit 64
      fi

      """, to: stubs.appendingPathComponent("swift"))
    return CoverageFixture(
      root: root, scripts: scripts, stubs: stubs, coverage: coverage, swiftArguments: root.appendingPathComponent("swift-arguments"))
  }

  private func runCoverage(_ fixture: CoverageFixture, environment: [String: String] = [:]) throws -> ScriptResult {
    try ScriptFixture.bash(
      [fixture.coverage.path], environment: environment.merging(["SWIFT_ARGUMENTS": fixture.swiftArguments.path]) { _, new in new },
      stubs: fixture.stubs, timeout: 5, maximumOutputBytes: 64 * 1_024)
  }

  func testCoverageRunsSwiftTestsWithExactArgumentsBeforeReadingCoverage() throws {
    let fixture = try makeCoverageFixture(prefix: "CoverageWiring")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let preparation = try ScriptFixture.bash(
      [fixture.stubs.appendingPathComponent("swift").path, "test", "--show-codecov-path"],
      environment: ["SWIFT_ARGUMENTS": fixture.swiftArguments.path], timeout: 5, maximumOutputBytes: 64 * 1_024)
    XCTAssertEqual(preparation.status, 0)
    XCTAssertTrue(preparation.standardError.contains("coverage-preparation-ran"))
    XCTAssertEqual(try Data(contentsOf: fixture.swiftArguments), Data("2\0test\0--show-codecov-path\0".utf8))
    // The fixture deliberately provides no profile, so the script stops at its input check once the order is proven.
    let result = try runCoverage(fixture)
    XCTAssertEqual(result.status, 1)
    XCTAssertEqual(
      try Data(contentsOf: fixture.swiftArguments),
      Data("2\0test\0--show-codecov-path\0".utf8)
        + Data("5\0test\0--parallel\0--enable-code-coverage\0--explicit-target-dependency-import-check\0error\0".utf8)
        + Data("2\0test\0--show-codecov-path\0".utf8), "The test run must use exact argv and come before the coverage path is read")
    XCTAssertTrue(result.standardOutput.contains("swift-ran"))
    XCTAssertTrue(result.standardError.contains("coverage-preparation-ran"), result.standardError)
    XCTAssertTrue(result.standardError.contains("error: coverage input is missing: "), result.standardError)
    XCTAssertFalse(result.standardError.contains("unexpected-swift-argv"), result.standardError)
  }

  func testCoverageStopsWhenTheTestRunFails() throws {
    let fixture = try makeCoverageFixture(prefix: "CoverageWiringFailure")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let result = try runCoverage(fixture, environment: ["SWIFT_TEST_STATUS": "7"])
    XCTAssertEqual(result.status, 7)
    XCTAssertEqual(
      try Data(contentsOf: fixture.swiftArguments),
      Data("5\0test\0--parallel\0--enable-code-coverage\0--explicit-target-dependency-import-check\0error\0".utf8))
  }

  /// The lines the recording check-coverage.sh stub in `runGates` appends per gate call: the argument count, then the label, the report
  /// path and the lines, functions and regions floors, then the report's contents. The log's final newline leaves one more, empty entry.
  private static let gateLogLinesPerCall = 7
  /// Where the report path sits among one call's lines.
  private static let gateLogReportOffset = 2

  /// Runs coverage.sh past its input check with the given test bundles, each at its modification date, a stub `xcrun` whose report
  /// names the binary it exported, and a recording check-coverage.sh beside the copied script that exits 1 for `failingLabel`.
  /// Returns the script's result, what each `llvm-cov export` call received, the recorded gate lines and the temporary directory.
  private func runGates(bundles: [String: Date], failingLabel: String = "") throws -> (
    result: ScriptResult, exports: [String], checks: [String], temporary: URL
  ) {
    let fixture = try makeCoverageFixture(prefix: "CoverageWiringGates")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let files = FileManager.default
    let codecov = fixture.root.appendingPathComponent(Self.buildDirectory + "/codecov")
    try ScriptFixture.makeDirectory(codecov)
    try Data().write(to: codecov.appendingPathComponent("default.profdata"))
    try Data().write(to: fixture.root.appendingPathComponent(Self.mcpBinary))
    for (bundle, modified) in bundles {
      let binary = fixture.root.appendingPathComponent(bundle)
      try ScriptFixture.makeDirectory(binary.deletingLastPathComponent())
      try Data().write(to: binary)
      try files.setAttributes([.modificationDate: modified], ofItemAtPath: binary.path)
    }
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      printf '%s\n' "$1 $2 $3" >> "$XCRUN_LOG"
      printf '{"binary": "%s"}\n' "$3"

      """#, to: fixture.stubs.appendingPathComponent("xcrun"))
    try ScriptFixture.writeExecutable(
      #"""
      #!/bin/sh
      printf '%s\n' "$#" "$@" "$(cat "$2")" >> "$CHECK_LOG"
      if [ "$1" = "$FAILING_LABEL" ]; then exit 1; fi

      """#, to: fixture.scripts.appendingPathComponent("check-coverage.sh"))
    let temporary = fixture.root.appendingPathComponent("tmp")
    try ScriptFixture.makeDirectory(temporary)
    let xcrunLog = fixture.root.appendingPathComponent("xcrun.log")
    let checkLog = fixture.root.appendingPathComponent("check.log")
    let result = try runCoverage(
      fixture,
      environment: ["XCRUN_LOG": xcrunLog.path, "CHECK_LOG": checkLog.path, "TMPDIR": temporary.path, "FAILING_LABEL": failingLabel])
    let exports = try String(contentsOf: xcrunLog, encoding: .utf8).split(separator: "\n").map(String.init)
    let checks = try String(contentsOf: checkLog, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    return (result, exports, checks, temporary)
  }

  /// Runs coverage.sh through both gates with the given test bundles, asserts the exact argv of both gate calls and returns what
  /// each `llvm-cov export` call received.
  private func runCoverageThroughGates(bundles: [String: Date], file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
    let (result, exports, checks, temporary) = try runGates(bundles: bundles)
    XCTAssertEqual(result.status, 0, result.standardError, file: file, line: line)
    guard exports.count == 2, checks.count == 2 * Self.gateLogLinesPerCall + 1 else {
      XCTFail("Unexpected gate calls: \(exports) \(checks)", file: file, line: line)
      return exports
    }
    let logicReport = checks[Self.gateLogReportOffset], mcpReport = checks[Self.gateLogLinesPerCall + Self.gateLogReportOffset]
    for (report, name) in [(logicReport, "logic.json"), (mcpReport, "mcp.json")] {
      XCTAssertTrue(report.hasPrefix(temporary.path + "/session-logbook-coverage."), report, file: file, line: line)
      XCTAssertTrue(report.hasSuffix("/" + name), report, file: file, line: line)
    }
    let testBinary = String(exports[0].dropFirst("llvm-cov export ".count))
    XCTAssertEqual(
      checks,
      [
        "5", "Core and application model", logicReport, "90", "90", "90", #"{"binary": "\#(testBinary)"}"#, "5", "MCP server", mcpReport,
        "90", "90", "90", #"{"binary": "\#(Self.mcpBinary)"}"#, "",
      ], file: file, line: line)
    return exports
  }

  func testCoverageGatesUseThePackageNamedBundleWhenItIsTheOnlyOne() throws {
    XCTAssertEqual(
      try runCoverageThroughGates(bundles: [Self.packageTestBinary: Date(timeIntervalSince1970: 1_000_000)]),
      ["llvm-cov export " + Self.packageTestBinary, "llvm-cov export " + Self.mcpBinary])
  }

  func testCoverageGatesUseTheTargetNamedBundleWhenItIsTheOnlyOne() throws {
    XCTAssertEqual(
      try runCoverageThroughGates(bundles: [Self.targetTestBinary: Date(timeIntervalSince1970: 1_000_000)]),
      ["llvm-cov export " + Self.targetTestBinary, "llvm-cov export " + Self.mcpBinary])
  }

  func testCoverageGatesUseThePackageNamedBundleWhenBothExistAndItIsNewer() throws {
    XCTAssertEqual(
      try runCoverageThroughGates(bundles: [
        Self.targetTestBinary: Date(timeIntervalSince1970: 1_000_000), Self.packageTestBinary: Date(timeIntervalSince1970: 2_000_000),
      ]), ["llvm-cov export " + Self.packageTestBinary, "llvm-cov export " + Self.mcpBinary], "A stale target-named bundle must not win")
  }

  func testCoverageGatesUseTheTargetNamedBundleWhenBothExistAndItIsNewer() throws {
    XCTAssertEqual(
      try runCoverageThroughGates(bundles: [
        Self.targetTestBinary: Date(timeIntervalSince1970: 2_000_000), Self.packageTestBinary: Date(timeIntervalSince1970: 1_000_000),
      ]), ["llvm-cov export " + Self.targetTestBinary, "llvm-cov export " + Self.mcpBinary], "A stale package-named bundle must not win")
  }

  /// With `-nt` false both ways, coverage.sh keeps the target-named bundle it started from.
  func testCoverageGatesUseTheTargetNamedBundleWhenBothExistWithTheSameModificationTime() throws {
    XCTAssertEqual(
      try runCoverageThroughGates(bundles: [
        Self.targetTestBinary: Date(timeIntervalSince1970: 1_000_000), Self.packageTestBinary: Date(timeIntervalSince1970: 1_000_000),
      ]), ["llvm-cov export " + Self.targetTestBinary, "llvm-cov export " + Self.mcpBinary])
  }

  func testCoverageFailsAndStopsWhenTheFirstGateFails() throws {
    let (result, _, checks, _) = try runGates(
      bundles: [Self.targetTestBinary: Date(timeIntervalSince1970: 1_000_000)], failingLabel: "Core and application model")
    XCTAssertNotEqual(result.status, 0)
    XCTAssertEqual(checks.count, Self.gateLogLinesPerCall + 1, "\(checks)")
    XCTAssertEqual(checks.dropFirst().first, "Core and application model")
    XCTAssertFalse(checks.contains("MCP server"), "\(checks)")
  }

  /// The script's status is its last gate's: a failing MCP server gate must fail the run after both gates were checked.
  func testCoverageFailsWhenTheSecondGateFails() throws {
    let (result, _, checks, _) = try runGates(
      bundles: [Self.targetTestBinary: Date(timeIntervalSince1970: 1_000_000)], failingLabel: "MCP server")
    XCTAssertNotEqual(result.status, 0)
    XCTAssertEqual(checks.count, 2 * Self.gateLogLinesPerCall + 1, "\(checks)")
    XCTAssertEqual(checks.dropFirst().first, "Core and application model")
    XCTAssertEqual(checks.dropFirst(Self.gateLogLinesPerCall + 1).first, "MCP server", "\(checks)")
  }

  func testMakeTestLintAndFormatRecipesAndFormatPathsAreExact() throws {
    let makefile = try String(contentsOf: ScriptFixture.repository.appendingPathComponent("Makefile"), encoding: .utf8)
    let lines = makefile.components(separatedBy: "\n")
    func recipe(_ target: String) throws -> [String] {
      let start = try XCTUnwrap(lines.firstIndex(of: target + ":"), "The Makefile has no \(target) target")
      return Array(lines[(start + 1)...].prefix { $0.hasPrefix("\t") })
    }
    XCTAssertEqual(try recipe("test"), ["\tswift test --parallel --explicit-target-dependency-import-check error"])
    XCTAssertEqual(try recipe("lint"), ["\tswift format lint --strict --recursive $(FORMAT_PATHS)"])
    XCTAssertEqual(try recipe("format"), ["\tswift format --in-place --recursive $(FORMAT_PATHS)"])
    XCTAssertEqual(lines.filter { $0.hasPrefix("FORMAT_PATHS") }, ["FORMAT_PATHS = Package.swift Sources Tests"])
    XCTAssertEqual(try recipe("clean"), ["\trm -rf .build ./*.app SessionLogbook.zip"])
  }
}
