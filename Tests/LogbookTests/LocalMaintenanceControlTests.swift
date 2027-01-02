import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

private struct EmptyMaintenanceDiscovery: WorkDiscovering {
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: []) }
}

private struct EmptyMaintenanceHarness: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

@MainActor final class LocalMaintenanceControlTests: XCTestCase {
  // No public API reads interactive dismissal back from a hosted sheet, so this checks that the cleanup sheet's source contains its
  // root view's frame chain with the modifier taking no condition; with no condition, no state lets the sheet be dismissed mid-cleanup.
  func testCleanupSheetBodyConstructsUnconditionalInteractiveDismissalBarrier() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("Sources/Logbook/LocalMaintenanceViews.swift"), encoding: .utf8)
    XCTAssertTrue(source.contains("}.padding(24).frame(width: 760, height: 560).interactiveDismissDisabled().accessibilityElement("))
  }

  func testHeldExecutionRejectsIndependentShowDismissAndSecondExecute() async throws {
    for attempt in ["show", "dismiss", "execute"] {
      let fixture = try MaintenanceFixture()
      defer { fixture.clean() }
      let model = LogbookModel(
        runtime: fixtureRuntime, store: fixture.store, discovery: EmptyMaintenanceDiscovery(),
        harnessActivityDiscovery: EmptyMaintenanceHarness())
      let gate = StoreConnectionGate(runtime: fixtureRuntime)
      gate.arm()
      let invocations = TestDateProvider(Date(timeIntervalSince1970: 0))
      model.cleanup.maintenance.beforeMutation = { _ in
        invocations.set(invocations().addingTimeInterval(1))
        gate.pauseIfArmed()
      }
      var pendingError: Error?
      do {
        await model.refresh()
        model.cleanup.show(.entry(repository: fixture.repository.path, branch: "feature/finished"))
        try await waitUntil { !model.cleanup.isPreparing }
        let presentation = try XCTUnwrap(model.cleanup.presentation)
        let ids = model.cleanup.candidates.map(\.id)
        model.cleanup.execute(ids: Set(ids))
        try await waitUntil { gate.didEnter }
        XCTAssertTrue(model.cleanup.isExecuting)
        switch attempt {
        case "show": model.cleanup.show(.repository(fixture.repository.path))
        case "dismiss": model.cleanup.dismiss()
        default: model.cleanup.execute(ids: Set(ids))
        }
        XCTAssertEqual(model.cleanup.presentation?.id, presentation.id, attempt)
        XCTAssertEqual(model.cleanup.candidates.map(\.id), ids, attempt)
        XCTAssertEqual(invocations().timeIntervalSince1970, 1, attempt)
      } catch { pendingError = error }
      gate.resume.signal()
      let tasks = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "actionTasks" }?.value as? [UUID: Task<Void, Never>])
      for task in tasks.values { await task.value }
      await model.cancelActions()
      if let pendingError { throw pendingError }
      XCTAssertEqual(invocations().timeIntervalSince1970, 1, attempt)
      XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true], attempt)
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
    let older = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
    let newer = StoreConnectionGate(runtime: fixtureRuntime)
    older.arm()
    newer.arm()
    defer {
      older.resume.signal();
      newer.resume.signal()
    }
    let native = model.cleanup.maintenance.capture
    model.cleanup.maintenance.capture = { query in
      older.pauseIfArmed();
      return try native(query)
    }
    model.cleanup.show(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil { older.didEnter }
    model.cleanup.maintenance.capture = { query in
      newer.pauseIfArmed();
      return try native(query)
    }
    model.cleanup.show(.entry(repository: fixture.repository.path, branch: "feature/new"))
    try await waitUntil { newer.didEnter && older.wasCancelled }
    func ownedActions() -> Int {
      let records = Mirror(reflecting: model).children.first { $0.label == "_actionTasks" || $0.label == "actionTasks" }
      return records.map { Mirror(reflecting: $0.value).children.count } ?? -1
    }
    XCTAssertEqual(ownedActions(), 2)
    older.resume.signal()
    try await waitUntil { ownedActions() == 1 }
    XCTAssertTrue(model.cleanup.isPreparing)
    XCTAssertTrue(model.cleanup.candidates.isEmpty)
    XCTAssertNil(model.cleanup.error)
    newer.resume.signal()
    try await waitUntil { !model.cleanup.isPreparing }
    XCTAssertEqual(model.cleanup.candidates.map(\.branch), ["feature/new"])
    XCTAssertEqual(model.cleanup.candidates.map(\.kind), [.branch])
    XCTAssertEqual(model.cleanup.presentation?.scope, .entry(repository: fixture.repository.path, branch: "feature/new"))
    await model.cancelActions()
    XCTAssertEqual(ownedActions(), 0)
  }

  func testDismissalReleasesActualPreviewCapabilityAndOldInspectionCannotRepublish() async throws {
    let fixture = try MaintenanceFixture()
    defer { fixture.clean() }
    let model = LogbookModel(
      runtime: fixtureRuntime, store: fixture.store, discovery: EmptyMaintenanceDiscovery(),
      harnessActivityDiscovery: EmptyMaintenanceHarness())
    model.cleanup.show(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil { !model.cleanup.isPreparing }
    await model.cancelActions()
    weak var capability: OwnedDirectory?
    capability = model.cleanup.candidates.first?.repository
    let descriptor = try XCTUnwrap(capability?.descriptor)
    XCTAssertNotEqual(fcntl(descriptor, F_GETFD), -1)
    model.cleanup.dismiss()
    XCTAssertTrue(model.cleanup.candidates.isEmpty)
    XCTAssertNil(capability)
    XCTAssertEqual(fcntl(descriptor, F_GETFD), -1)
    XCTAssertEqual(errno, EBADF)
    let gate = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
    gate.arm()
    defer { gate.resume.signal() }
    let native = model.cleanup.maintenance.capture
    model.cleanup.maintenance.capture = { query in
      gate.pauseIfArmed();
      return try native(query)
    }
    model.cleanup.show(.entry(repository: fixture.repository.path, branch: "feature/finished"))
    try await waitUntil { gate.didEnter }
    model.cleanup.dismiss()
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
    XCTAssertNil(model.cleanup.presentation)
    XCTAssertTrue(model.cleanup.candidates.isEmpty)
    XCTAssertNil(model.cleanup.error)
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
    model.cleanup.maintenance.beforeMutation = { candidate in
      if macOSRootAlias(candidate.repositoryPath) == macOSRootAlias(second.repository.path) {
        observed.set(Date(timeIntervalSince1970: 1))
        _ = try registerWork(in: first.store, sessionID: "new", repositoryPath: second.repository.path, branch: owner.branch)
      }
    }
    await model.refresh()
    model.cleanup.show(.theme("Shared"))
    try await waitUntil { !model.cleanup.isPreparing }
    let presentation = try XCTUnwrap(model.cleanup.presentation)
    model.cleanup.execute(ids: Set(model.cleanup.candidates.map(\.id)))
    try await waitUntil { model.cleanup.results.count == 2 }
    XCTAssertEqual(observed().timeIntervalSince1970, 1)
    XCTAssertEqual(Set(model.cleanup.results.map(\.repositoryPath)), [canonicalPath(first.repository), canonicalPath(second.repository)])
    XCTAssertEqual(model.cleanup.results.first { $0.repositoryPath == canonicalPath(first.repository) }?.succeeded, true)
    XCTAssertEqual(model.cleanup.results.first { $0.repositoryPath == canonicalPath(second.repository) }?.succeeded, false)
    XCTAssertEqual(
      model.cleanup.results.first { $0.repositoryPath == canonicalPath(second.repository) }?.message,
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
    await model.refresh()
    model.cleanup.show(.repository(repository.path))
    try await waitUntil { !model.cleanup.isPreparing }
    let presentation = try XCTUnwrap(model.cleanup.presentation)
    let allowed = try XCTUnwrap(model.cleanup.candidates.first { $0.branch == "feature/finished" })
    let blocked = try XCTUnwrap(model.cleanup.candidates.first { $0.branch == "main" })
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
      XCTAssertTrue(model.cleanup.results.isEmpty)
      XCTAssertTrue(FileManager.default.fileExists(atPath: repository.path))
      press(try await element("cleanup-confirm", in: panel))
      let back = try await element("cleanup-confirmation-back", in: panel)
      XCTAssertTrue(model.cleanup.results.isEmpty)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/finished"], at: repository).isEmpty)
      assertNeverOrdered()
      press(back)
      _ = try await element("cleanup-confirm", in: panel)
      XCTAssertFalse(nativeElements(panel).contains { label($0) == "Remove Selected Resources" })
      XCTAssertTrue(model.cleanup.results.isEmpty)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/finished"], at: repository).isEmpty)
      press(try await element("cleanup-confirm", in: panel))
      press(try await element("cleanup-confirmation-remove", in: panel))
      try await waitUntil { model.cleanup.results.count == 1 }
      XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true])
      let owned = try OwnedDirectory.open(path: repository.path)
      XCTAssertEqual(try captureFixtureGit(["show-ref", "--verify", "--quiet", "refs/heads/feature/finished"], directory: owned).status, 1)
      XCTAssertFalse(try fixtureGit(["show-ref", "--verify", "refs/heads/feature/retained"], at: repository).isEmpty)
      let done = try await element("cleanup-dismiss", in: panel)
      XCTAssertEqual(label(done), "Done")
      let completedConfirm = try await element("cleanup-confirm", in: panel)
      XCTAssertFalse(enabled(completedConfirm))
      press(try await element("cleanup-dismiss", in: panel))
      XCTAssertNil(model.cleanup.presentation)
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
      let gate = StoreConnectionGate(runtime: fixtureRuntime, observeCancellationWhileHeld: true)
      gate.arm()
      defer { gate.resume.signal() }
      let finished = expectation(description: "Actual owned inspection returns")
      model.cleanup.inspectionFinished = { finished.fulfill() }
      let native = model.cleanup.maintenance.capture
      model.cleanup.maintenance.capture = { query in
        gate.pauseIfArmed()
        return try native(query)
      }
      model.cleanup.show(.entry(repository: repository.path, branch: "feature/old"))
      try await waitUntil { gate.didEnter }
      if scenario == "dismiss" { model.cleanup.dismiss() }
      if scenario == "replace" {
        model.cleanup.inspectionFinished = nil
        model.cleanup.show(.entry(repository: repository.path, branch: "feature/new"))
        try await waitUntil { !model.cleanup.isPreparing }
        XCTAssertEqual(model.cleanup.candidates.compactMap(\.branch), ["feature/new"])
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
      XCTAssertNil(model.cleanup.error)
      if scenario == "replace" {
        XCTAssertEqual(model.cleanup.candidates.compactMap(\.branch), ["feature/new"])
        XCTAssertEqual(model.cleanup.presentation?.scope, .entry(repository: repository.path, branch: "feature/new"))
      } else {
        XCTAssertTrue(model.cleanup.candidates.isEmpty)
        if scenario == "dismiss" { XCTAssertNil(model.cleanup.presentation) }
      }
      XCTAssertFalse(model.cleanup.isPreparing)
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
    model.cleanup.show(.repository(repository.path))
    try await waitUntil { !model.cleanup.isPreparing }
    model.cleanup.dismiss()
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
      model.cleanup.show(scope)
      try await waitUntil { !model.cleanup.isPreparing }
      XCTAssertEqual(model.cleanup.candidates.compactMap(\.branch), ["feature/one"])
      model.cleanup.dismiss()
    }
    model.cleanup.show(.repository(repository.path))
    await model.cancelActions()
    XCTAssertFalse(model.cleanup.isPreparing)
    XCTAssertTrue(model.cleanup.candidates.isEmpty, "Cancelled inspection must not publish late candidates")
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
