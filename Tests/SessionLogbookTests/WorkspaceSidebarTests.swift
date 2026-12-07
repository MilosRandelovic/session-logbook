import AppKit
import SwiftUI
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

private struct IncompleteSidebarDiscovery: WorkDiscovering {
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    DiscoveryScan(items: [], diagnostics: ["Git inspection failed in a repository"])
  }
}

private struct CountSidebarDiscovery: WorkDiscovering {
  let items: [DiscoveredWork]
  func scan(in _: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> { DiscoveryScan(items: items) }
}

@MainActor final class WorkspaceSidebarTests: XCTestCase {
  func testActualSidebarBindsClaimInclusiveCountsForAllAndSelectedWorkspace() async throws {
    NSApplication.shared.finishLaunching()
    let fixture = try NativeOwnershipFixture(prefix: "WorkspaceSidebarTests")
    let directory = fixture.directory
    defer { fixture.clean() }
    let store = LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
    let rootA = directory.appendingPathComponent("root-a")
    let rootB = directory.appendingPathComponent("root-b")
    try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
    let workspaceA = try store.addWorkspace(path: rootA.path)
    let workspaceB = try store.addWorkspace(path: rootB.path)
    let claimedA = rootA.appendingPathComponent("claimed")
    let unclaimedA = rootA.appendingPathComponent("unclaimed")
    let claimedB = rootB.appendingPathComponent("claimed")
    for path in [claimedA, unclaimedA, claimedB] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    _ = try registerWork(in: store, repositoryPath: claimedA.path, branch: "feature/claimed-a")
    _ = try registerWork(in: store, repositoryPath: claimedB.path, branch: "feature/claimed-b")
    let discovery = DiscoveredWork(
      workspaceID: workspaceA.id, repositoryPath: unclaimedA.path, repositoryName: "unclaimed", branch: "feature/unclaimed",
      lastCommitSubject: "Work")
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: CountSidebarDiscovery(items: [discovery]),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("empty-codex"),
        claudeProjectsURL: directory.appendingPathComponent("empty-claude")))
    await model.refresh()
    XCTAssertEqual(model.allWorkspaceWorkCount, 3)
    XCTAssertEqual(model.workCount(in: workspaceA), 2)
    XCTAssertEqual(model.workCount(in: workspaceB), 1)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    var host: NSView! = NSHostingView(
      rootView: ContentView(model: model, preferences: defaults).frame(width: 1200, height: 900).environment(\.accessibilityEnabled, true))
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 1200, height: 900)), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.contentView = host
    panel.orderFrontRegardless()
    defer {
      panel.contentView = nil
      panel.close()
      host = nil
    }
    XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    panel.alphaValue = 1
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    panel.displayIfNeeded()
    let identifier = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
    let label = #selector(NSAccessibilityProtocol.accessibilityLabel)
    let value = #selector(NSAccessibilityProtocol.accessibilityValue)
    let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(2))
    var elements = accessibilityElements(panel)
    while !elements.contains(where: { stringValue($0, selector: identifier) == "workspace-all" }), fixtureRuntime.monotonicNow() < deadline
    {
      try await Task.sleep(for: .milliseconds(10))
      elements = accessibilityElements(panel)
    }
    let outline = try XCTUnwrap(nativeOutlineView(in: host))
    let rowGeometry = (0..<outline.numberOfRows).map { row in
      "\(row): \(NSStringFromRect(outline.rect(ofRow: row))) view=\(outline.view(atColumn: 0, row: row, makeIfNecessary: true).map { NSStringFromClass(type(of: $0)) } ?? "nil")"
    }
    elements += (0..<outline.numberOfRows).flatMap { row in
      outline.view(atColumn: 0, row: row, makeIfNecessary: true).map(accessibilityElements) ?? []
    }
    let descriptions = elements.map {
      "\(NSStringFromClass(type(of: $0))) frame=\(($0 as? NSView).map { NSStringFromRect($0.frame) } ?? "virtual") id=\(stringValue($0, selector: identifier) ?? "nil") label=\(stringValue($0, selector: label) ?? "nil") value=\(stringValue($0, selector: value) ?? "nil")"
    }
    for (rowID, expectedCount, expectedPath) in [
      ("workspace-all", "3", nil as String?),
      ("workspace-\(workspaceA.id)", "2", (workspaceA.path as NSString).abbreviatingWithTildeInPath),
      ("workspace-\(workspaceB.id)", "1", (workspaceB.path as NSString).abbreviatingWithTildeInPath),
    ] {
      let matching = elements.filter { stringValue($0, selector: identifier) == rowID }
      XCTAssertEqual(matching.count, 1, "Native tree: \(descriptions); rows: \(rowGeometry)")
      let row = try XCTUnwrap(matching.first)
      let rowText = try XCTUnwrap(stringValue(row, selector: label) ?? stringValue(row, selector: value))
      if let expectedPath { XCTAssertTrue(rowText.contains(expectedPath), "\(rowID): \(rowText)") }
      XCTAssertEqual(rowText.split(separator: ",").last?.trimmingCharacters(in: .whitespaces), expectedCount, "\(rowID): \(rowText)")
    }
  }
  func testContentViewSidebarStatusShowsModelDiagnosticInNativeAccessibility() async throws {
    NSApplication.shared.finishLaunching()
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addWorkspace(path: directory.path)
    let model = LogbookModel(
      runtime: fixtureRuntime, store: store, discovery: IncompleteSidebarDiscovery(),
      harnessActivityDiscovery: HarnessActivityDiscovery(
        runtime: fixtureRuntime, codexSessionsURL: directory.appendingPathComponent("empty-codex"),
        claudeProjectsURL: directory.appendingPathComponent("empty-claude")))
    await model.refresh()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    let host = NSHostingView(
      rootView: ContentView(model: model, preferences: defaults).sidebarStatus.padding(8).environment(\.accessibilityEnabled, true))
    let panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 320, height: 64)), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.contentView = host
    panel.orderFrontRegardless()
    defer { panel.close() }
    XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
    panel.alphaValue = 1
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    panel.displayIfNeeded()
    let identifier = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
    let labelSelector = #selector(NSAccessibilityProtocol.accessibilityLabel)
    let valueSelector = #selector(NSAccessibilityProtocol.accessibilityValue)
    let helpSelector = #selector(NSAccessibilityProtocol.accessibilityHelp)
    let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(2))
    var elements = accessibilityElements(panel)
    while !elements.contains(where: { stringValue($0, selector: identifier) == "sidebar-scan-status" }),
      fixtureRuntime.monotonicNow() < deadline
    {
      try await Task.sleep(for: .milliseconds(10))
      elements = accessibilityElements(panel)
    }
    let element = try XCTUnwrap(elements.first { stringValue($0, selector: identifier) == "sidebar-scan-status" })
    let displayedTitle = stringValue(element, selector: labelSelector) ?? stringValue(element, selector: valueSelector)
    XCTAssertTrue(try XCTUnwrap(displayedTitle).contains("Scan incomplete"))
    XCTAssertTrue(try XCTUnwrap(stringValue(element, selector: helpSelector)).contains("Git inspection failed in a repository"))
  }

  func testLegacyRootWarningAndNormalWorkspaceAccessibility() throws {
    let directory = try makeTemporaryDirectory(prefix: "WorkspaceSidebar")
    defer { try? FileManager.default.removeItem(at: directory) }
    NSApplication.shared.finishLaunching()

    let missing = directory.appendingPathComponent("missing")
    let redirected = directory.appendingPathComponent("redirected")
    let outside = directory.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: outside)
    for (path, requiresReselection) in [
      ("/", false), (directory.path, true), (directory.path, false), (missing.path, false), (redirected.path, false),
    ] {
      let workspace = WorkspaceRoot(
        id: "fixture", path: path, name: "Project", addedAt: .distantPast, requiresReselection: requiresReselection)
      let row = WorkspaceSidebarButton(
        workspace: workspace, count: 0, selected: false, workspaceIDs: [workspace.id], draggedWorkspaceID: .constant(nil), action: {},
        remove: {}, move: { _, _ in false })
      let host = NSHostingView(rootView: row.padding(8).environment(\.accessibilityEnabled, true))
      let panel = OffscreenPanel(
        contentRect: NSRect(origin: OffscreenPanel.origin, size: NSSize(width: 320, height: 64)), styleMask: [.borderless],
        backing: .buffered, defer: false)
      panel.alphaValue = 0
      panel.contentView = host
      panel.orderFrontRegardless()
      defer { panel.close() }
      XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
      panel.alphaValue = 1
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      panel.displayIfNeeded()
      let identifier = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
      let labelSelector = #selector(NSAccessibilityProtocol.accessibilityLabel)
      let helpSelector = #selector(NSAccessibilityProtocol.accessibilityHelp)
      let deadline = fixtureRuntime.monotonicNow().advanced(by: .seconds(2))
      var elements = accessibilityElements(panel)
      while !elements.contains(where: { stringValue($0, selector: identifier) == "workspace-fixture" }),
        fixtureRuntime.monotonicNow() < deadline
      {
        let nativeNow: () -> Date = { Date() }
        RunLoop.main.run(until: nativeNow().addingTimeInterval(0.01))
        elements = accessibilityElements(panel)
      }
      let descriptions = elements.map {
        "\(stringValue($0, selector: identifier) ?? "nil"): \(stringValue($0, selector: labelSelector) ?? "nil")"
      }
      let element = try XCTUnwrap(
        elements.first { stringValue($0, selector: identifier) == "workspace-fixture" }, "Native tree: \(descriptions)")
      let label = try XCTUnwrap(stringValue(element, selector: labelSelector))
      let help = try XCTUnwrap(stringValue(element, selector: helpSelector))
      if path == "/" {
        XCTAssertTrue(label.contains("Needs Reselection"), label)
        XCTAssertEqual(help, "This legacy workspace resolves to the filesystem root. Remove it and add a narrower folder.")
      } else if requiresReselection {
        XCTAssertTrue(label.contains("Needs Reselection"), label)
        XCTAssertEqual(help, "This workspace needs authorization. Add the folder again to reselect it, or remove it.")
      } else if path == missing.path || path == redirected.path {
        XCTAssertTrue(label.contains("Project"), label)
        XCTAssertTrue(label.contains("Unavailable"), label)
        XCTAssertEqual(
          help,
          "This selected folder is unavailable or no longer at its authorized path. Restore the original folder or connection; reselect it only to authorize a different target."
        )
      } else {
        XCTAssertTrue(label.contains("Project"), label)
        XCTAssertFalse(label.contains("Needs Reselection"), label)
        XCTAssertEqual(help, "Drag to reorder")
      }
    }
    try FileManager.default.removeItem(at: redirected)
    try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
    XCTAssertTrue(WorkspaceRoot(id: "missing", path: missing.path, name: "Project", addedAt: .distantPast).hasStablePath)
    XCTAssertTrue(WorkspaceRoot(id: "redirected", path: redirected.path, name: "Project", addedAt: .distantPast).hasStablePath)
  }

  private func accessibilityElements(_ object: Any) -> [NSObject] {
    guard let element = object as? NSObject else { return [] }
    // SwiftUI's virtual AX nodes implement getters without advertising the full AppKit protocol.
    let selector = #selector(NSAccessibilityProtocol.accessibilityChildren)
    guard element.responds(to: selector) else { return [element] }
    let children = element.perform(selector)?.takeUnretainedValue() as? [Any] ?? []
    return [element] + children.flatMap(accessibilityElements)
  }

  private func nativeOutlineView(in view: NSView) -> NSOutlineView? {
    if let outline = view as? NSOutlineView { return outline }
    return view.subviews.lazy.compactMap(nativeOutlineView).first
  }

  private func stringValue(_ object: NSObject, selector: Selector) -> String? {
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as? String
  }
}
