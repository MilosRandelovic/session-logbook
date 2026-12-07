import Darwin
import Foundation
import XCTest

@testable import LogbookCore

final class UnicodeHarnessProducerTests: XCTestCase {
  func testCodexProducerRetainsByteDistinctOwnersAndNewestLiteralTranscript() throws { try assertProducer(harness: "codex") }

  func testClaudeProducerRetainsByteDistinctOwnersAndNewestLiteralTranscript() throws { try assertProducer(harness: "claude-code") }

  func testSingleScanRetainsIndependentHarnessClocksForIdenticalLiteralSessionID() throws {
    try assertProducer(harness: "codex", includeClaude: true)
  }

  func testClaudeProducerAndReconcilerPreserveUnicodeLineSeparatorBranchAndRefuseASCIILookalike() throws {
    try assertProducer(harness: "claude-code", branch: "feature/transcripts\u{2028}", transcriptBranch: "feature/transcripts\u{2028}")
    try assertProducer(harness: "claude-code", branch: "feature/transcripts", transcriptBranch: "feature/transcripts\u{2028}")
  }

  private func assertProducer(
    harness: String, includeClaude: Bool = false, branch: String = "feature/transcripts", transcriptBranch: String = "feature/transcripts",
    file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let fixture = try makeOwnedDirectoryFixture()
    defer { removeOwnedDirectoryFixture(fixture, file: file, line: line) }
    let directory = fixture.url
    let root = URL(fileURLWithPath: canonicalPath(directory))
    let workspaceURL = root.appendingPathComponent("workspace")
    let repository = workspaceURL.appendingPathComponent("repo")
    try initializeRepository(at: repository, branch: branch)
    let codex = root.appendingPathComponent("codex/sessions")
    let claude = root.appendingPathComponent("claude/projects")
    for storeURL in [codex, claude] { try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true) }
    let heartbeatAt = Date(timeIntervalSince1970: 100)
    let store = LogbookStore(
      runtime: fixtureRuntime.replacingNow({ heartbeatAt }), databaseURL: root.appendingPathComponent("claims.sqlite3"))
    let workspace = try store.addWorkspace(path: workspaceURL.path)
    let composed = "owner-\u{00E9}"
    let decomposed = "owner-e\u{0301}"
    XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8), file: file, line: line)
    let identities = [(composed, harness), (decomposed, harness)] + (includeClaude ? [(composed, "claude-code")] : [])
    let owners = try identities.map { sessionID, ownerHarness in
      let registered = try registerWork(
        in: store, sessionID: sessionID, harness: ownerHarness, repositoryPath: repository.path, branch: branch)
      XCTAssertEqual(Data(registered.branch.utf8), Data(branch.utf8), "Registration preserves the literal branch", file: file, line: line)
      return try store.item(id: registered.id)
    }
    XCTAssertNotEqual(owners[0].id, owners[1].id, file: file, line: line)
    let proof = try XCTUnwrap(
      GitCheckoutDiscovery(runtime: fixtureRuntime).activityCheckout(
        at: repository.path, inside: workspace.path,
        budget: ObservationBudget(timeSource: fixtureRuntime.monotonicNow, busyWait: fixtureRuntime.wait)), file: file, line: line)
    let headChangedAt = try XCTUnwrap(proof.headChangedAt, file: file, line: line)
    let intervalEnd = try XCTUnwrap(proof.verifiedAt, file: file, line: line)
    guard intervalEnd.timeIntervalSince(headChangedAt) >= 0.004 else {
      return XCTFail("Injected verification interval must fit distinct filesystem dates", file: file, line: line)
    }
    var dates: [Date] = []
    let entries =
      [("ascii-old.jsonl", composed, harness), ("ascii-other.jsonl", decomposed, harness), ("ascii-new.jsonl", composed, harness)]
      + (includeClaude ? [("ascii-claude.jsonl", composed, "claude-code")] : [])
    for (index, entry) in entries.enumerated() {
      let (name, sessionID, transcriptHarness) = entry
      let transcriptRoot = transcriptHarness == "codex" ? codex : claude
      let metadata: [String: Any] =
        transcriptHarness == "codex"
        ? ["type": "session_meta", "payload": ["id": sessionID, "cwd": repository.path]]
        : ["sessionId": sessionID, "cwd": repository.path, "gitBranch": transcriptBranch]
      var content = try JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys)
      content.append(0x0A)
      let transcript = transcriptRoot.appendingPathComponent(name)
      try content.write(to: transcript)
      let assigned = headChangedAt.addingTimeInterval(
        intervalEnd.timeIntervalSince(headChangedAt) * Double(index + 1) / Double(entries.count + 1))
      try FileManager.default.setAttributes([.modificationDate: assigned], ofItemAtPath: transcript.path)
      var information = stat()
      guard stat(transcript.path, &information) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      dates.append(OwnedDirectory.modificationDate(information))
      XCTAssertEqual(dates[index].timeIntervalSince1970, assigned.timeIntervalSince1970, accuracy: 0.000001, file: file, line: line)
      XCTAssertGreaterThan(dates[index], headChangedAt, file: file, line: line)
      XCTAssertLessThan(dates[index], intervalEnd, file: file, line: line)
    }
    XCTAssertLessThan(dates[0], dates[1], file: file, line: line)
    XCTAssertLessThan(dates[1], dates[2], file: file, line: line)
    if includeClaude { XCTAssertLessThan(dates[2], dates[3], file: file, line: line) }
    let scan = HarnessActivityDiscovery(runtime: fixtureRuntime, codexSessionsURL: codex, claudeProjectsURL: claude).scan(
      in: [workspace], since: .distantPast)
    XCTAssertTrue(scan.diagnostics.isEmpty, "\(scan.diagnostics)", file: file, line: line)
    XCTAssertEqual(
      scan.items.map { Data($0.sessionID.utf8) },
      (includeClaude ? [Data(composed.utf8)] : []) + [Data(composed.utf8), Data(decomposed.utf8)],
      "Producer must retain both literal identities and sort their independent newest dates", file: file, line: line)
    XCTAssertEqual(
      scan.items.map(\.activityAt), (includeClaude ? [dates[3]] : []) + [dates[2], dates[1]],
      "Each harness and literal session keeps its independent newest clock", file: file, line: line)
    XCTAssertEqual(scan.items.map(\.harness), (includeClaude ? ["claude-code"] : []) + [harness, harness], file: file, line: line)
    for activity in scan.items {
      XCTAssertEqual(activity.workingDirectory, repository.path, file: file, line: line)
      if activity.harness == "claude-code" { XCTAssertEqual(activity.branch.map { Data($0.utf8) }, Data(transcriptBranch.utf8)) }
      let checkout = try XCTUnwrap(activity.verifiedCheckout, file: file, line: line)
      XCTAssertEqual(canonicalPath(URL(fileURLWithPath: checkout.path)), canonicalPath(repository), file: file, line: line)
      XCTAssertEqual(Data(checkout.branch.utf8), Data(branch.utf8), file: file, line: line)
      XCTAssertLessThanOrEqual(try XCTUnwrap(checkout.headChangedAt, file: file, line: line), activity.activityAt, file: file, line: line)
      XCTAssertGreaterThanOrEqual(try XCTUnwrap(checkout.verifiedAt, file: file, line: line), activity.activityAt, file: file, line: line)
    }
    let reconciled = ActivityReconciler().merge(
      items: owners, discoveries: [], harnessActivity: scan.items, workspaces: [workspace], evaluatedAt: fixtureRuntime.now())
    XCTAssertEqual(reconciled.map { Data($0.sessionID.utf8) }, owners.map { Data($0.sessionID.utf8) }, file: file, line: line)
    XCTAssertEqual(
      reconciled.map(\.observedActivityAt),
      Data(branch.utf8) == Data(transcriptBranch.utf8) ? [dates[2], dates[1]] + (includeClaude ? [dates[3]] : []) : [nil, nil],
      "Each harness and literal owner gets only its exact clock", file: file, line: line)
    XCTAssertEqual(reconciled.map(\.heartbeatAt), owners.map { _ in heartbeatAt }, file: file, line: line)
    XCTAssertTrue(reconciled.allSatisfy { $0.harnessActivityAt == nil }, file: file, line: line)
    for owner in owners {
      XCTAssertNil(try store.item(id: owner.id).observedActivityAt, file: file, line: line)
      XCTAssertNil(try store.item(id: owner.id).harnessActivityAt, file: file, line: line)
    }
  }
}
