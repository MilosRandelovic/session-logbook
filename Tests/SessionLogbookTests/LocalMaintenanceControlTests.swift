import AppKit
import SwiftUI
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

private struct EmptyMaintenanceDiscovery: WorkDiscovering {
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: []) }
}

private struct EmptyMaintenanceHarness: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

@MainActor final class LocalMaintenanceControlTests: XCTestCase {
  // Public native dismissal experiments do not discriminate this platform modifier;
  // this gate proves unconditional construction only, not every platform gesture or Escape.
  func testCleanupSheetBodyConstructsUnconditionalInteractiveDismissalBarrier() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("Sources/SessionLogbook/LocalMaintenanceViews.swift"), encoding: .utf8)
    let modifier = ".interactiveDismissDisabled()"
    XCTAssertTrue(try hasUnconditionalCleanupDismissal(source))
    let removed = source.replacingOccurrences(of: modifier, with: "")
    XCTAssertFalse(try hasUnconditionalCleanupDismissal(removed))
    XCTAssertFalse(
      try hasUnconditionalCleanupDismissal(
        source.replacingOccurrences(of: modifier, with: ".interactiveDismissDisabled(model.isExecutingCleanup)")))
    XCTAssertFalse(
      try hasUnconditionalCleanupDismissal(
        source.replacingOccurrences(of: modifier, with: ".interactiveDismissDisabled(\nmodel.isExecutingCleanup\n)")))
    XCTAssertFalse(try hasUnconditionalCleanupDismissal(removed + "\n// " + modifier))
    XCTAssertFalse(try hasUnconditionalCleanupDismissal(removed + "\n/* " + modifier + " */"))
    let rootStack = "VStack(alignment: .leading, spacing: 16) {"
    let counterfeit = "}.padding(24).frame(width: 760, height: 560)" + modifier + ".accessibilityElement(children: .contain)"
    XCTAssertFalse(
      try hasUnconditionalCleanupDismissal(removed.replacingOccurrences(of: rootStack, with: rootStack + "\n/* " + counterfeit + " */")),
      "An in-body block-comment counterfeit must not satisfy the root modifier chain")
    XCTAssertFalse(
      try hasUnconditionalCleanupDismissal(removed + "\nstruct Decoy: View { var body: some View { Text(\"decoy\")" + modifier + " } }"))
    XCTAssertFalse(
      try hasUnconditionalCleanupDismissal(
        removed.replacingOccurrences(of: rootStack, with: rootStack + "\nText(\"" + counterfeit + "\")")),
      "An in-body string counterfeit must not satisfy the root modifier chain")
    XCTAssertTrue(try hasUnconditionalCleanupDismissal(source.replacingOccurrences(of: modifier, with: ".interactiveDismissDisabled(\n)")))
  }

  private func hasUnconditionalCleanupDismissal(_ source: String) throws -> Bool {
    let ignored = try NSRegularExpression(pattern: #"//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*""#)
    let stripped = ignored.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: " ")
    guard let sheet = stripped.range(of: "struct CleanupSheet: View"),
      let bodyStart = stripped.range(of: "var body: some View {", range: sheet.upperBound..<stripped.endIndex)
    else { return false }
    let opening = stripped.index(before: bodyStart.upperBound)
    var depth = 0
    var closing: String.Index?
    for index in stripped[opening...].indices {
      if stripped[index] == "{" { depth += 1 }
      if stripped[index] == "}" {
        depth -= 1
        if depth == 0 {
          closing = index;
          break
        }
      }
    }
    guard let closing else { return false }
    let body = String(stripped[bodyStart.upperBound..<closing])
    let chain = try NSRegularExpression(
      pattern:
        #"\}\s*\.padding\(24\)\s*\.frame\(width:\s*760,\s*height:\s*560\)\s*\.interactiveDismissDisabled\(\s*\)\s*\.accessibilityElement\("#
    )
    let matches = chain.matches(in: body, range: NSRange(body.startIndex..., in: body))
    guard matches.count == 1, let match = matches.first, let range = Range(match.range, in: body) else { return false }
    let prefix = body[..<range.lowerBound]
    return prefix.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("VStack(")
      && prefix.reduce(0) { $0 + ($1 == "{" ? 1 : $1 == "}" ? -1 : 0) } == 1
  }

  func testHeldExecutionRejectsIndependentShowDismissAndSecondExecute() async throws {
    for attempt in ["show", "dismiss", "execute"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      let model = LogbookModel(
        runtime: fixtureRuntime, store: fixture.store, discovery: EmptyMaintenanceDiscovery(),
        harnessActivityDiscovery: EmptyMaintenanceHarness())
      let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false)
      gate.arm()
      let invocations = TestDateProvider(Date(timeIntervalSince1970: 0))
      model.maintenance.beforeMutation = { _ in
        invocations.set(invocations().addingTimeInterval(1))
        gate.pauseIfArmed()
      }
      var pendingError: Error?
      do {
        model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished"))
        try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
        let presentation = try XCTUnwrap(model.cleanupPresentation)
        let ids = model.cleanupCandidates.map(\.id)
        model.executeCleanup(ids: Set(ids))
        try await waitUntil { gate.didEnter }
        XCTAssertTrue(model.isExecutingCleanup)
        switch attempt {
        case "show": model.showCleanup(.repository(fixture.repository.path))
        case "dismiss": model.dismissCleanup()
        default: model.executeCleanup(ids: Set(ids))
        }
        XCTAssertEqual(model.cleanupPresentation?.id, presentation.id, attempt)
        XCTAssertEqual(model.cleanupCandidates.map(\.id), ids, attempt)
        XCTAssertEqual(invocations().timeIntervalSince1970, 1, attempt)
      } catch { pendingError = error }
      gate.resume.signal()
      let tasks = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
      for task in tasks.values { await task.value }
      await model.cancelActions()
      if let pendingError { throw pendingError }
      XCTAssertEqual(invocations().timeIntervalSince1970, 1, attempt)
      XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true], attempt)
      XCTAssertFalse(try fixture.branchExists())
    }
  }

  func testOlderInspectionCannotClearIndependentlyHeldNewerPreparation() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    try runGit(["branch", "feature/new"], at: fixture.repository)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: EmptyMaintenanceDiscovery(),
      harnessActivityDiscovery: EmptyMaintenanceHarness())
    let older = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
    let newer = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false)
    older.arm()
    newer.arm()
    defer {
      older.resume.signal();
      newer.resume.signal()
    }
    let native = model.maintenance.capture
    model.maintenance.capture = { query in
      older.pauseIfArmed();
      return try native(query)
    }
    model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil { older.didEnter }
    model.maintenance.capture = { query in
      newer.pauseIfArmed();
      return try native(query)
    }
    model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/new"))
    try await waitUntil { newer.didEnter && older.wasCancelled }
    func ownedActions() -> Int {
      let records = Mirror(reflecting: model).children.first { $0.label == "_actionTasks" || $0.label == "actionTasks" }
      return records.map { Mirror(reflecting: $0.value).children.count } ?? -1
    }
    XCTAssertEqual(ownedActions(), 2)
    older.resume.signal()
    try await waitUntil { ownedActions() == 1 }
    XCTAssertTrue(model.isPreparingCleanup)
    XCTAssertTrue(model.cleanupCandidates.isEmpty)
    XCTAssertNil(model.cleanupError)
    newer.resume.signal()
    try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
    XCTAssertEqual(model.cleanupCandidates.map(\.branch), ["feature/new"])
    XCTAssertEqual(model.cleanupCandidates.map(\.kind), [.branch])
    XCTAssertEqual(model.cleanupPresentation?.scope, .entry(repository: fixture.repository.path, branch: "feature/new"))
    await model.cancelActions()
    XCTAssertEqual(ownedActions(), 0)
  }

  func testDismissalReleasesActualPreviewCapabilityAndOldInspectionCannotRepublish() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: EmptyMaintenanceDiscovery(),
      harnessActivityDiscovery: EmptyMaintenanceHarness())
    model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
    await model.cancelActions()
    weak var capability: OwnedDirectory?
    capability = model.cleanupCandidates.first?.repository
    let descriptor = try XCTUnwrap(capability?.descriptor)
    XCTAssertNotEqual(fcntl(descriptor, F_GETFD), -1)
    model.dismissCleanup()
    XCTAssertTrue(model.cleanupCandidates.isEmpty)
    XCTAssertNil(capability)
    XCTAssertEqual(fcntl(descriptor, F_GETFD), -1)
    XCTAssertEqual(errno, EBADF)
    let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
    gate.arm()
    defer { gate.resume.signal() }
    let native = model.maintenance.capture
    model.maintenance.capture = { query in
      gate.pauseIfArmed();
      return try native(query)
    }
    model.showCleanup(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil { gate.didEnter }
    model.dismissCleanup()
    var joined = false
    let join = Task {
      await model.cancelActions();
      joined = true
    }
    try await waitUntil { gate.wasCancelled }
    XCTAssertFalse(joined)
    gate.resume.signal()
    await join.value
    XCTAssertTrue(joined)
    XCTAssertNil(model.cleanupPresentation)
    XCTAssertTrue(model.cleanupCandidates.isEmpty)
    XCTAssertNil(model.cleanupError)
    XCTAssertTrue(try fixture.branchExists())
  }

  func testNativeResultsRenderRepositoryIdentityForSameBranchSuccessAndRefusal() async throws {
    let first = try MaintenanceFixture()
    let second = try MaintenanceFixture()
    defer {
      first.clean();
      second.clean()
    }
    _ = try first.store.addWorkspace(path: second.directory.path)
    let owner = try registerWork(in: first.store, theme: "Shared", repositoryPath: first.repository.path, branch: "feature/finished")
    _ = try registerWork(
      in: first.store, sessionID: "second", theme: "Shared", repositoryPath: second.repository.path, branch: owner.branch)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: first.store, discovery: EmptyMaintenanceDiscovery(),
      harnessActivityDiscovery: EmptyMaintenanceHarness())
    let observed = TestDateProvider(Date(timeIntervalSince1970: 0))
    model.maintenance.beforeMutation = { candidate in
      if macOSRootAlias(candidate.repositoryPath) == macOSRootAlias(second.repository.path) {
        observed.set(Date(timeIntervalSince1970: 1))
        _ = try registerWork(in: first.store, sessionID: "new", repositoryPath: second.repository.path, branch: owner.branch)
      }
    }
    model.showCleanup(.theme("Shared"))
    try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
    let presentation = try XCTUnwrap(model.cleanupPresentation)
    model.executeCleanup(ids: Set(model.cleanupCandidates.map(\.id)))
    try await waitUntil(timeout: .seconds(10)) { model.cleanupResults.count == 2 }
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertEqual(Set(model.cleanupResults.map(\.repositoryPath)), [canonicalPath(first.repository), canonicalPath(second.repository)])
    XCTAssertEqual(model.cleanupResults.first { $0.repositoryPath == canonicalPath(first.repository) }?.succeeded, true)
    XCTAssertEqual(model.cleanupResults.first { $0.repositoryPath == canonicalPath(second.repository) }?.succeeded, false)
    XCTAssertEqual(
      model.cleanupResults.first { $0.repositoryPath == canonicalPath(second.repository) }?.message,
      "Local state changed or is blocked; reopen Clean Up to review it.")
    XCTAssertFalse(try first.branchExists())
    XCTAssertTrue(try second.branchExists())
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 800, height: 600)), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.contentView = NSHostingView(
      rootView: CleanupSheet(model: model, presentation: presentation).environment(\.accessibilityEnabled, true))
    panel.orderFrontRegardless()
    defer {
      panel.contentView = nil;
      panel.close()
    }
    for path in [canonicalPath(first.repository), canonicalPath(second.repository)] {
      try await waitUntil { self.nativeElements(panel).contains { self.label($0) == path } }
    }
    XCTAssertFalse(try first.branchExists())
    XCTAssertTrue(try second.branchExists())
    await model.cancelActions()
  }

  func testNativeCleanupHasNoDefaultSelectionAndBlockedTargetsCannotBeSelected() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "CleanupControls")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/finished"], at: repository)
    try runGit(["branch", "feature/retained"], at: repository)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    let owner = try registerWork(in: store, repositoryPath: repository.path, branch: "feature/finished", summary: "Recorded cleanup owner")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: EmptyMaintenanceDiscovery(), harnessActivityDiscovery: EmptyMaintenanceHarness())
    model.showCleanup(.repository(repository.path))
    try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
    let presentation = try XCTUnwrap(model.cleanupPresentation)
    let allowed = try XCTUnwrap(model.cleanupCandidates.first { $0.branch == "feature/finished" })
    let blocked = try XCTUnwrap(model.cleanupCandidates.first { $0.branch == "main" })
    let application = NSApplication.shared
    let priorMode = try XCTUnwrap(NativeAccessibilityMode.value(in: application))
    XCTAssertEqual(application.activationPolicy(), .prohibited)
    let originallyVisible = Set(application.windows.filter(\.isVisible).map(ObjectIdentifier.init))
    NativeAccessibilityMode.set(true, in: application)
    defer { NativeAccessibilityMode.set(priorMode, in: application) }
    let host = NSHostingView(
      rootView: CleanupSheet(model: model, presentation: presentation).frame(width: 800, height: 600).environment(
        \.accessibilityEnabled, true))
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 800, height: 600)), styleMask: [.borderless],
      backing: .buffered, defer: true)
    panel.contentView = host
    defer {
      panel.contentView = nil
      panel.close()
    }
    func assertNeverOrdered() {
      XCTAssertFalse(panel.isVisible)
      XCTAssertFalse(application.isActive)
      XCTAssertEqual(application.activationPolicy(), .prohibited)
      XCTAssertEqual(Set(application.windows.filter(\.isVisible).map(ObjectIdentifier.init)), originallyVisible)
    }
    var pendingError: Error?
    do {
      let confirm = try await element("cleanup-confirm", in: panel)
      XCTAssertFalse(enabled(confirm))
      let blockedToggle = try await element("cleanup-select-" + blocked.id, in: panel)
      XCTAssertFalse(enabled(blockedToggle))
      let allowedToggle = try await element("cleanup-select-" + allowed.id, in: panel)
      XCTAssertTrue(enabled(allowedToggle))
      XCTAssertEqual(allowed.owners, [owner])
      XCTAssertTrue(nativeElements(panel).contains { label($0) == "Recorded cleanup owner" })
      XCTAssertTrue(nativeElements(panel).contains { label($0) == "Default/base branches cannot be deleted." })
      XCTAssertTrue(nativeElements(panel).contains { label($0) == canonicalPath(repository) })
      press(allowedToggle)
      try await waitUntil { self.enabled("cleanup-confirm", in: panel) }
      XCTAssertTrue(model.cleanupResults.isEmpty)
      XCTAssertTrue(FileManager.default.fileExists(atPath: repository.path))
      press(try await element("cleanup-confirm", in: panel))
      let back = try await element("cleanup-confirmation-back", in: panel)
      XCTAssertTrue(model.cleanupResults.isEmpty)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/finished"], at: repository).isEmpty)
      assertNeverOrdered()
      press(back)
      _ = try await element("cleanup-confirm", in: panel)
      XCTAssertFalse(nativeElements(panel).contains { label($0) == "Remove Selected Resources" })
      XCTAssertTrue(model.cleanupResults.isEmpty)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/finished"], at: repository).isEmpty)
      press(try await element("cleanup-confirm", in: panel))
      press(try await element("cleanup-confirmation-remove", in: panel))
      try await waitUntil(timeout: .seconds(10)) { model.cleanupResults.count == 1 }
      XCTAssertEqual(model.cleanupResults.map(\.succeeded), [true])
      let owned = try OwnedDirectory.open(path: repository.path)
      XCTAssertEqual(try captureFixtureGit(["show-ref", "--verify", "--quiet", "refs/heads/feature/finished"], directory: owned).status, 1)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/retained"], at: repository).isEmpty)
      let done = try await element("cleanup-dismiss", in: panel)
      XCTAssertEqual(label(done), "Done")
      let completedConfirm = try await element("cleanup-confirm", in: panel)
      XCTAssertFalse(enabled(completedConfirm))
      press(try await element("cleanup-dismiss", in: panel))
      XCTAssertNil(model.cleanupPresentation)
      assertNeverOrdered()
    } catch { pendingError = error }
    await model.cancelActions()
    if let pendingError { throw pendingError }
  }

  func testNativeAssociationTitlesAndPathsForEveryKind() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "AssociationLabels")
    defer { fixture.clean() }
    let associations: [CheckoutAssociation] = [
      .worktree(["/selected/linked"]), .worktree(["/selected/a", "/selected/b"]), .mainCheckout("/selected/main"), .notCheckedOut,
      .missingWorktree("/selected/missing"), .unknown,
    ]
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 800, height: 600)), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.contentView = NSHostingView(
      rootView: VStack {
        ForEach(Array(associations.enumerated()), id: \.offset) { _, association in CheckoutIndicator(association: association) }
      }.environment(\.accessibilityEnabled, true))
    panel.orderFrontRegardless()
    defer {
      panel.contentView = nil;
      panel.close()
    }
    for (association, expected) in zip(
      associations,
      [
        "Worktree, /selected/linked", "Worktrees, /selected/a, /selected/b", "Main checkout, /selected/main", "Not checked out",
        "Missing worktree, /selected/missing", "Checkout unknown",
      ])
    {
      try await waitUntil { self.nativeElements(panel).contains { self.label($0) == expected } }
      XCTAssertEqual(([association.title] + association.paths).joined(separator: ", "), expected)
    }
  }

  func testOwnedInspectionCancellationDismissalAndReplacementCannotPublishLateResults() async throws {
    for scenario in ["cancel", "dismiss", "replace"] {
      let fixture = try NativeOwnershipFixture(prefix: "HeldCleanup")
      defer { fixture.clean() }
      let repository = fixture.directory.appendingPathComponent("repo")
      try initializeRepository(at: repository)
      try runGit(["branch", "feature/old"], at: repository)
      try runGit(["branch", "feature/new"], at: repository)
      let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
      _ = try store.addWorkspace(path: fixture.directory.path)
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: EmptyMaintenanceDiscovery(), harnessActivityDiscovery: EmptyMaintenanceHarness())
      let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
      gate.arm()
      defer { gate.resume.signal() }
      let finished = expectation(description: "Actual owned inspection returns")
      model.cleanupInspectionFinished = { finished.fulfill() }
      let native = model.maintenance.capture
      model.maintenance.capture = { query in
        gate.pauseIfArmed()
        return try native(query)
      }
      model.showCleanup(.entry(repository: repository.path, branch: "feature/old"))
      try await waitUntil { gate.didEnter }
      if scenario == "dismiss" { model.dismissCleanup() }
      if scenario == "replace" {
        model.cleanupInspectionFinished = nil
        model.showCleanup(.entry(repository: repository.path, branch: "feature/new"))
        try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
        XCTAssertEqual(model.cleanupCandidates.compactMap(\.branch), ["feature/new"])
      }
      var joined = false
      let join = Task {
        await model.cancelActions();
        joined = true
      }
      try await waitUntil { gate.wasCancelled }
      XCTAssertFalse(joined, "cancelActions must join the held native worker")
      gate.resume.signal()
      await join.value
      await fulfillment(of: [finished], timeout: 3)
      XCTAssertTrue(joined)
      XCTAssertNil(model.cleanupError)
      if scenario == "replace" {
        XCTAssertEqual(model.cleanupCandidates.compactMap(\.branch), ["feature/new"])
        XCTAssertEqual(model.cleanupPresentation?.scope, .entry(repository: repository.path, branch: "feature/new"))
      } else {
        XCTAssertTrue(model.cleanupCandidates.isEmpty)
        if scenario == "dismiss" { XCTAssertNil(model.cleanupPresentation) }
      }
      XCTAssertFalse(model.isPreparingCleanup)
    }
  }

  private func label(_ object: NSObject) -> String? {
    for selector in [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)] {
      if object.responds(to: selector), let value = object.perform(selector)?.takeUnretainedValue() as? String, !value.isEmpty {
        return value
      }
    }
    return nil
  }

  func testSelectionCancellationStillPreservesBranch() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "CleanupCancel")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    try runGit(["branch", "feature/finished"], at: repository)
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: EmptyMaintenanceDiscovery(), harnessActivityDiscovery: EmptyMaintenanceHarness())
    model.showCleanup(.repository(repository.path))
    try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
    model.dismissCleanup()
    await model.cancelActions()
    XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/finished"], at: repository).isEmpty)
  }

  func testThemeAndEntryCleanupScopesDoNotIncludeOtherBranchesAndCancellationJoins() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "CleanupScopes")
    defer { fixture.clean() }
    let repository = fixture.directory.appendingPathComponent("repo")
    try initializeRepository(at: repository)
    for branch in ["feature/one", "feature/two"] { try runGit(["branch", branch], at: repository) }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.path)
    _ = try registerWork(in: store, theme: "Theme One", repositoryPath: repository.path, branch: "feature/one")
    _ = try registerWork(in: store, theme: "Theme Two", repositoryPath: repository.path, branch: "feature/two")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: EmptyMaintenanceDiscovery(), harnessActivityDiscovery: EmptyMaintenanceHarness())
    for scope in [CleanupScope.theme("Theme One"), .entry(repository: repository.path, branch: "feature/one")] {
      model.showCleanup(scope)
      try await waitUntil(timeout: .seconds(10)) { !model.isPreparingCleanup }
      XCTAssertEqual(model.cleanupCandidates.compactMap(\.branch), ["feature/one"])
      model.dismissCleanup()
    }
    model.showCleanup(.repository(repository.path))
    await model.cancelActions()
    XCTAssertFalse(model.isPreparingCleanup)
    XCTAssertTrue(model.cleanupCandidates.isEmpty, "Cancelled inspection must not publish late candidates")
  }

  private func element(_ identifier: String, in panel: NSPanel) async throws -> NSObject {
    var found: NSObject?
    try await waitUntil {
      found = self.nativeElements(panel).first { object in
        let selector = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
        return object.responds(to: selector) && object.perform(selector)?.takeUnretainedValue() as? String == identifier
      }
      return found != nil
    }
    let identifiers = nativeElements(panel).compactMap { object -> String? in
      let selector = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
      return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() as? String : nil
    }
    return try XCTUnwrap(found, "Missing \(identifier); native identifiers: \(identifiers)")
  }
  private func elements(_ object: Any) -> [NSObject] {
    var visited: Set<ObjectIdentifier> = []
    func visit(_ value: Any) -> [NSObject] {
      guard let object = value as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return [] }
      let children = [#selector(NSAccessibilityProtocol.accessibilityChildren), #selector(NSAccessibilityProtocol.accessibilityContents)]
        .flatMap { selector -> [Any] in object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() as? [Any] ?? [] : []
        }
      return [object] + children.flatMap(visit)
    }
    return visit(object)
  }
  private func nativeElements(_ panel: NSPanel) -> [NSObject] {
    func views(_ view: NSView) -> [NSObject] {
      var result = elements(view)
      if let table = view as? NSTableView {
        for row in 0..<table.numberOfRows {
          for column in 0..<table.numberOfColumns {
            if let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) { result += elements(cell) }
          }
        }
      }
      return result + view.subviews.flatMap(views)
    }
    panel.contentView?.layoutSubtreeIfNeeded()
    return elements(panel) + (panel.contentView.map(views) ?? [])
  }
  private func enabled(_ object: NSObject) -> Bool {
    let selector = #selector(NSAccessibilityProtocol.isAccessibilityEnabled)
    guard object.responds(to: selector) else {
      XCTFail("Missing native enabled state");
      return false
    }
    typealias Read = @convention(c) (_ object: AnyObject, _ selector: Selector) -> Bool
    return unsafeBitCast(object.method(for: selector), to: Read.self)(object, selector)
  }
  private func enabled(_ identifier: String, in panel: NSPanel) -> Bool {
    let selector = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
    guard
      let object = nativeElements(panel).first(where: {
        $0.responds(to: selector) && $0.perform(selector)?.takeUnretainedValue() as? String == identifier
      })
    else { return false }
    return enabled(object)
  }
  private func press(_ object: NSObject) {
    let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
    guard object.responds(to: selector) else {
      XCTFail("Missing native press action");
      return
    }
    typealias Press = @convention(c) (_ object: AnyObject, _ selector: Selector) -> Bool
    _ = unsafeBitCast(object.method(for: selector), to: Press.self)(object, selector)
  }
}
