import Foundation
import XCTest

final class CoverageGateTests: XCTestCase {
  private func runGate(_ totals: String, floors: [String] = ["90", "80", "75"]) throws -> ScriptResult {
    let directory = try makeTemporaryDirectory(prefix: "CoverageGate")
    defer { try? FileManager.default.removeItem(at: directory) }
    let report = directory.appendingPathComponent("coverage.json")
    try Data("{\"data\": [{\"files\": [], \"totals\": \(totals)}], \"type\": \"llvm.coverage.json.export\", \"version\": \"2.0.1\"}".utf8)
      .write(to: report)
    return try ScriptFixture.bash([ScriptFixture.script("check-coverage.sh").path, "Test", report.path] + floors)
  }

  /// Totals shaped like an `llvm-cov export -summary-only` report, with a distinct covered value for each gated metric.
  private func totals(_ percentages: [String: String], omitting omitted: String? = nil) -> String {
    let covered = ["lines": 11, "functions": 22, "regions": 33]
    let gated = ["lines", "functions", "regions"].filter { $0 != omitted }.map { metric in
      let notCovered = metric == "regions" ? ", \"notcovered\": \(100 - (covered[metric] ?? 0))" : ""
      return
        "\"\(metric)\": {\"count\": 100, \"covered\": \(covered[metric] ?? 0)\(notCovered), \"percent\": \(percentages[metric] ?? "0")}"
    }
    let ungated = [
      "\"branches\": {\"count\": 0, \"covered\": 0, \"notcovered\": 0, \"percent\": 0}",
      "\"instantiations\": {\"count\": 100, \"covered\": 44, \"percent\": 44}",
    ]
    return "{" + (gated + ungated).joined(separator: ", ") + "}"
  }

  func testTwoBelowFloorMetricsReportBothFailures() throws {
    let result = try runGate(totals(["lines": "89.5", "functions": "85.0", "regions": "70.25"]))
    XCTAssertEqual(result.status, 1)
    XCTAssertEqual(
      result.standardError, "error: Test lines coverage 89.50% is below 90%\nerror: Test regions coverage 70.25% is below 75%\n")
  }

  func testReportWithoutRegionsFails() throws {
    let result = try runGate(totals(["lines": "95.0", "functions": "85.0"], omitting: "regions"))
    XCTAssertEqual(result.status, 1)
    XCTAssertTrue(result.standardError.contains("Could not extract value"), result.standardError)
    XCTAssertTrue(result.standardError.contains("data.0.totals.regions.percent"), result.standardError)
    XCTAssertFalse(result.standardOutput.contains("Test:"), result.standardOutput)
  }

  func testEachBelowFloorMetricFailsIndependently() throws {
    for (metric, belowFloor) in [("lines", "89.99"), ("functions", "79.99"), ("regions", "74.99")] {
      var percentages = ["lines": "95.0", "functions": "85.0", "regions": "80.0"]
      percentages[metric] = belowFloor
      let result = try runGate(totals(percentages))
      XCTAssertEqual(result.status, 1, metric)
      XCTAssertEqual(
        result.standardError,
        "error: Test \(metric) coverage \(belowFloor)% is below \(["lines": 90, "functions": 80, "regions": 75][metric] ?? 0)%\n")
      XCTAssertTrue(result.standardOutput.hasPrefix("Test: lines "), result.standardOutput)
    }
  }

  /// Guards the message against rounding: 89.996 fails a floor of 90, and rounded to two places it would print as 90.00%.
  func testBelowFloorPercentIsTruncatedNotRoundedInTheMessage() throws {
    let result = try runGate(totals(["lines": "89.996", "functions": "85.0", "regions": "80.0"]))
    XCTAssertEqual(result.status, 1)
    XCTAssertEqual(result.standardError, "error: Test lines coverage 89.99% is below 90%\n")
    XCTAssertTrue(result.standardOutput.hasPrefix("Test: lines 89.99% "), result.standardOutput)
  }

  func testExactFloorPassesAndReportsEveryMeasurement() throws {
    let result = try runGate(totals(["lines": "90", "functions": "80", "regions": "75"]))
    XCTAssertEqual(result.status, 0, result.standardError)
    XCTAssertEqual(
      result.standardOutput,
      "Test: lines 90.00% (11/100, minimum 90%); functions 80.00% (22/100, minimum 80%); regions 75.00% (33/100, minimum 75%)\n")
    XCTAssertEqual(result.standardError, "")
  }

  func testWrongArgumentsReportUsage() throws {
    for arguments in [[], ["Test", "/nonexistent/coverage.json", "90", "80", "75", "extra"]] {
      let result = try ScriptFixture.bash([ScriptFixture.script("check-coverage.sh").path] + arguments)
      XCTAssertEqual(result.status, 2, "\(arguments)")
      XCTAssertTrue(result.standardError.contains("usage:"), result.standardError)
    }
  }

  /// Guards the gate against a floor that is not a non-negative decimal number: without the check, `abc` is read as zero and
  /// passes whatever the coverage.
  func testFloorThatIsNotANonNegativeDecimalNumberReportsUsage() throws {
    let belowEveryFloor = totals(["lines": "1", "functions": "1", "regions": "1"])
    for floors in [
      ["abc", "80", "75"], ["90", "abc", "75"], ["90", "80", "abc"], ["-1", "80", "75"], ["", "80", "75"], ["90.", "80", "75"],
    ] {
      let result = try runGate(belowEveryFloor, floors: floors)
      XCTAssertEqual(result.status, 2, "\(floors)")
      XCTAssertTrue(result.standardError.contains("usage: check-coverage.sh LABEL REPORT LINES FUNCTIONS REGIONS"), result.standardError)
      XCTAssertEqual(result.standardOutput, "", "\(floors)")
    }
  }

  func testDecimalFloorIsComparedAsANumber() throws {
    let atFloor = try runGate(totals(["lines": "90.5", "functions": "85.0", "regions": "80.0"]), floors: ["90.5", "80", "75"])
    XCTAssertEqual(atFloor.status, 0, atFloor.standardError)
    XCTAssertTrue(atFloor.standardOutput.hasPrefix("Test: lines 90.50% (11/100, minimum 90.5%); "), atFloor.standardOutput)
    let belowFloor = try runGate(totals(["lines": "90.49", "functions": "85.0", "regions": "80.0"]), floors: ["90.5", "80", "75"])
    XCTAssertEqual(belowFloor.status, 1)
    XCTAssertEqual(belowFloor.standardError, "error: Test lines coverage 90.49% is below 90.5%\n")
    // A comparison of the text instead of the numbers gives the opposite answer in both of these.
    let belowLongerFloor = try runGate(totals(["lines": "96.0", "functions": "85.0", "regions": "80.0"]), floors: ["100", "80", "75"])
    XCTAssertEqual(belowLongerFloor.status, 1)
    XCTAssertEqual(belowLongerFloor.standardError, "error: Test lines coverage 96.00% is below 100%\n")
    let aboveShorterFloor = try runGate(totals(["lines": "10.0", "functions": "85.0", "regions": "80.0"]), floors: ["9.5", "80", "75"])
    XCTAssertEqual(aboveShorterFloor.status, 0, aboveShorterFloor.standardError)
  }

  func testUnreadableReportFails() throws {
    let result = try ScriptFixture.bash([
      ScriptFixture.script("check-coverage.sh").path, "Test", "/nonexistent/coverage.json", "90", "80", "75",
    ])
    XCTAssertEqual(result.status, 1)
    XCTAssertTrue(result.standardError.contains("/nonexistent/coverage.json"), result.standardError)
    XCTAssertEqual(result.standardOutput, "")
  }
}
