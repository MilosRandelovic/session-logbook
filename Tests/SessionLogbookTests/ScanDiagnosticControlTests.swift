import AppKit
import SwiftUI
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

// A lock owns the invocation count shared by off-main scan workers and the native-control test.
private final class RetryDiagnosticDiscovery: WorkDiscovering, @unchecked Sendable {
  private let lock = NSLock()
  private var invocations = 0
  let initialIssues: [ScanDiagnostic]
  let secondGate: StoreConnectionGate?
  init(issues: [ScanDiagnostic], secondGate: StoreConnectionGate? = nil) {
    initialIssues = issues
    self.secondGate = secondGate
  }
  var count: Int { lock.withLock { invocations } }
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let issues = lock.withLock {
      invocations += 1
      return invocations == 1 ? initialIssues : []
    }
    if count == 2 { secondGate?.pauseIfArmed() }
    return DiscoveryScan(items: [], issues: issues)
  }
}

private struct EmptyDiagnosticHarness: HarnessActivityDiscovering {
  func scan(in _: [WorkspaceRoot], since _: Date) -> DiscoveryScan<DetectedHarnessActivity> { DiscoveryScan(items: []) }
}

@MainActor final class ScanDiagnosticControlTests: XCTestCase {
  func testWarningsAreNativeButtonsButReadyStatusIsNotAnAction() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ScanDiagnosticControls")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    _ = try store.addWorkspace(path: fixture.directory.resolvingSymlinksInPath().path)
    for (issues, title, isButton) in [
      ([], "Ready", false), ([ScanDiagnostic(message: "Inventory unavailable")], "Scan incomplete", true),
      ([ScanDiagnostic(message: "Activity unavailable", kind: .activity)], "Activity limited", true),
    ] {
      let discovery = RetryDiagnosticDiscovery(issues: issues)
      let model = LogbookModel(
        runtime: fixtureRuntime, store: store, discovery: discovery, harnessActivityDiscovery: EmptyDiagnosticHarness())
      await model.refresh()
      let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
      let panel = host(ContentView(model: model, preferences: defaults).defaultAppStorage(defaults))
      defer {
        panel.contentView = nil;
        panel.close()
      }
      let element = try await element(identifier: "sidebar-scan-status", in: panel)
      let role = stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityRole))
      let label =
        stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityLabel))
        ?? stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityValue))
      XCTAssertTrue(try XCTUnwrap(label).contains(title))
      XCTAssertEqual(role == NSAccessibility.Role.button.rawValue, isButton)
      if isButton {
        let help = try XCTUnwrap(stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityHelp)))
        XCTAssertTrue(help.contains("Show scan details"))
        XCTAssertTrue(help.contains(try XCTUnwrap(issues.first).message))
      }
    }
  }

  func testProductionWarningPopoverRendersGroupedEffectsAndDismissesBeforeOwnedRetry() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "ScanDiagnosticReload")
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: fixture.directory.appendingPathComponent("logbook.sqlite3"))
    let workspace = try store.addWorkspace(path: fixture.directory.resolvingSymlinksInPath().path)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.directory.appendingPathComponent("preferences").path))
    for kind in [ScanDiagnostic.Kind.inventory, .activity] {
      let repository = URL(fileURLWithPath: workspace.path).appendingPathComponent("repo").path
      let issues = [
        ScanDiagnostic(message: "Repository evidence unavailable", kind: kind, scope: .repository(repository)),
        ScanDiagnostic(message: "Workspace evidence unavailable", kind: kind, scope: .workspace(workspace.path)),
      ]
      let gate = StoreConnectionGate(runtime: fixtureRuntime, cancelOnRelease: false, observeCancellationWhileHeld: true)
      gate.arm()
      let discovery = RetryDiagnosticDiscovery(issues: issues, secondGate: gate)
      let model = LogbookModel(
        runtime: fixtureRuntime.replacingNow({ Date(timeIntervalSince1970: 2_000_000_000) }), store: store, discovery: discovery,
        harnessActivityDiscovery: EmptyDiagnosticHarness())
      await model.refresh()
      let priorWindows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
      let panel = host(ContentView(model: model, preferences: defaults).defaultAppStorage(defaults))
      var popover: NSWindow?
      defer {
        gate.resume.signal()
        popover?.close()
        panel.contentView = nil
        panel.close()
      }
      let warning = try await element(identifier: "sidebar-scan-status", in: panel)
      XCTAssertEqual(
        stringValue(warning, selector: #selector(NSAccessibilityProtocol.accessibilityRole)), NSAccessibility.Role.button.rawValue)
      press(warning)
      try await waitUntil {
        popover = NSApplication.shared.windows.first { window in
          window !== panel && !priorWindows.contains(ObjectIdentifier(window)) && window.isVisible
            && self.elements(window).contains {
              self.stringValue($0, selector: #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "scan-diagnostics-reload"
            }
        }
        return popover != nil
      }
      let details = try XCTUnwrap(popover)
      XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(details.frame) }, "Popover placed at \(details.frame)")
      XCTAssertFalse(details.isKeyWindow)
      BackgroundHosting.assertBackground()
      let rendered = elements(details).compactMap { element in
        stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityValue))
          ?? stringValue(element, selector: #selector(NSAccessibilityProtocol.accessibilityLabel))
      }
      for expected in [
        "Scan details", "Repository · repo", "Workspace · \(workspace.name)", canonicalPath(fixture.directory) + "/repo",
        canonicalPath(fixture.directory), "Repository evidence unavailable", "Workspace evidence unavailable",
        kind == .inventory ? "Inventory" : "Activity",
        kind == .inventory
          ? "Some repositories, branches or worktrees could not be inspected. Saved claims remain available; missing discoveries are not proof that no work exists."
          : "Branch inventory is available, but some activity evidence could not be verified. Stale and Drifted may miss recent work.",
      ] { XCTAssertTrue(rendered.contains(expected), "Missing rendered details: \(expected); actual: \(rendered)") }
      let reload = try XCTUnwrap(
        elements(details).first {
          stringValue($0, selector: #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == "scan-diagnostics-reload"
        })
      press(reload)
      try await waitUntil { gate.didEnter && !details.isVisible }
      XCTAssertFalse(details.isVisible, "Production Reload must dismiss the actual popover")
      var joined = false
      let cleanup = Task {
        await model.cancelActions();
        joined = true
      }
      try await waitUntil { gate.wasCancelled || joined }
      XCTAssertTrue(gate.wasCancelled, "Production retry must be model-owned")
      XCTAssertFalse(joined, "Owned retry must join the held worker")
      gate.resume.signal()
      await cleanup.value
      try await waitUntil { !model.isDiscovering }
      XCTAssertEqual(model.currentScanIssues, issues)
      XCTAssertNil(model.errorMessage)
      model.reloadScan()
      try await waitUntil { discovery.count == 3 && model.sidebarScanStatus == .ready }
      await model.cancelActions()
      XCTAssertTrue(model.currentScanIssues.isEmpty)
      XCTAssertEqual(try store.snapshot().workspaces.first?.lastScannedAt, model.lastDiscoveryAt)
    }
  }

  private func press(_ button: NSObject) {
    let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
    XCTAssertTrue(button.responds(to: action))
    typealias PressAction = @convention(c) (_ object: AnyObject, _ selector: Selector) -> Bool
    let press = unsafeBitCast(button.method(for: action), to: PressAction.self)
    XCTAssertTrue(press(button, action))
  }

  private func host<Content: View>(_ view: Content) -> NSPanel {
    let application = NSApplication.shared
    application.finishLaunching()
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 1200, height: 900)), styleMask: [.titled, .resizable],
      backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.contentView = NSHostingView(rootView: view.frame(width: 1200, height: 900).environment(\.accessibilityEnabled, true))
    panel.orderFrontRegardless()
    XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    panel.alphaValue = 1
    panel.contentView?.layoutSubtreeIfNeeded()
    panel.contentView?.displayIfNeeded()
    panel.displayIfNeeded()
    return panel
  }

  private func element(identifier: String, in panel: NSPanel) async throws -> NSObject {
    let selector = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
    var found: NSObject?
    try await waitUntil {
      found = self.elements(panel).first { self.stringValue($0, selector: selector) == identifier }
      return found != nil
    }
    return try XCTUnwrap(found)
  }

  private func elements(_ object: Any) -> [NSObject] {
    guard let element = object as? NSObject else { return [] }
    let selector = #selector(NSAccessibilityProtocol.accessibilityChildren)
    guard element.responds(to: selector) else { return [element] }
    let children = element.perform(selector)?.takeUnretainedValue() as? [Any] ?? []
    return [element] + children.flatMap(elements)
  }

  private func stringValue(_ object: NSObject, selector: Selector) -> String? {
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as? String
  }
}
