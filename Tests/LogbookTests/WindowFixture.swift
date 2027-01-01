import AppKit
import SwiftUI

@testable import Logbook
@testable import LogbookCore

/// The whole window with the Activity tab in front.
@MainActor func activityWindow(model: LogbookModel, preferences: UserDefaults) -> ContentView {
  ContentView(model: model, preferences: preferences, reader: RepositoryReader(runtime: fixtureRuntime), tab: .activity)
}

@MainActor func activityView(model: LogbookModel, preferences: UserDefaults) -> ActivityView {
  ActivityView(model: model, preferences: preferences, collapsed: .constant(CollapsedGroups()))
}

/// A view in a window that nobody sees, driven through what it offers to assistive technology.
@MainActor final class HostedView {
  let panel: OffscreenPanel
  private let accessibilityMode: NSNumber?

  init(_ view: some View, width: CGFloat = 1_280, height: CGFloat = 1_000) {
    let application = NSApplication.shared
    application.finishLaunching()
    // Without it a scrolled list offers none of its rows.
    accessibilityMode = NativeAccessibilityMode.value(in: application)
    NativeAccessibilityMode.set(true, in: application)
    let size = NSSize(width: width, height: height)
    panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = NSHostingView(rootView: view.frame(width: width, height: height).environment(\.accessibilityEnabled, true))
    panel.orderFrontRegardless()
  }

  func close() {
    panel.contentView = nil
    panel.close()
    if let accessibilityMode { NativeAccessibilityMode.set(accessibilityMode, in: NSApplication.shared) }
  }

  /// The first element with this identifier, label, title or text.
  func element(_ name: String) -> NSObject? {
    let names = [
      #selector(NSAccessibilityProtocol.accessibilityIdentifier), #selector(NSAccessibilityProtocol.accessibilityLabel),
      #selector(NSAccessibilityProtocol.accessibilityTitle), #selector(NSAccessibilityProtocol.accessibilityValue),
    ]
    return elements(panel).first { element in names.contains { string(element, $0) == name } }
  }

  /// Everything an element and those inside it say, in reading order.
  func text(of name: String) -> [String] {
    guard let element = element(name) else { return [] }
    return elements(element).flatMap { part in
      [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)].compactMap {
        string(part, $0)
      }
    }.filter { !$0.isEmpty }
  }

  func press(_ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitFor(name, file: file, line: line)
    _ = element(name)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
  }

  /// Chooses from the menu that a secondary click on an element brings up, without showing the menu.
  func choose(_ title: String, from name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    // A row has its menu only after it was laid out.
    try await waitUntil(file: file, line: line) { (self.menu(of: name)?.indexOfItem(withTitle: title) ?? -1) >= 0 }
    guard let menu = menu(of: name) else { return }
    menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
  }

  private func menu(of name: String) -> NSMenu? {
    let selector = NSSelectorFromString("accessibilityFrame")
    guard let content = panel.contentView, let element = element(name) else { return nil }
    let frame = unsafeBitCast(element.method(for: selector), to: (@convention(c) (NSObject, Selector) -> NSRect).self)(element, selector)
    let location = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
    guard
      let click = NSEvent.mouseEvent(
        with: .rightMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
    else { return nil }
    // SwiftUI has the menus of its rows in the view around all of them.
    var view = content.hitTest(content.convert(location, from: nil))
    while let current = view {
      if let menu = current.menu(for: click) { return menu }
      view = current.superview
    }
    return nil
  }

  func waitFor(_ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitUntil(file: file, line: line) { self.element(name) != nil }
  }

  func isSelected(_ name: String) -> Bool {
    let selector = #selector(NSAccessibilityProtocol.isAccessibilitySelected)
    guard let element = element(name), element.responds(to: selector) else { return false }
    // SwiftUI's virtual nodes can't be cast to the protocol.
    return unsafeBitCast(element.method(for: selector), to: (@convention(c) (NSObject, Selector) -> Bool).self)(element, selector)
  }

  /// For a failure that needs to show what was there.
  var outline: String {
    elements(panel).map { element in
      [
        #selector(NSAccessibilityProtocol.accessibilityIdentifier), #selector(NSAccessibilityProtocol.accessibilityLabel),
        #selector(NSAccessibilityProtocol.accessibilityValue),
      ].map { string(element, $0) ?? "-" }.joined(separator: " | ")
    }.joined(separator: "\n")
  }

  private func elements(_ object: Any) -> [NSObject] {
    guard let element = object as? NSObject else { return [] }
    // SwiftUI's virtual nodes implement getters without advertising the full AppKit protocol.
    let selector = #selector(NSAccessibilityProtocol.accessibilityChildren)
    guard element.responds(to: selector) else { return [element] }
    let children = element.perform(selector)?.takeUnretainedValue() as? [Any] ?? []
    return [element] + children.flatMap(elements)
  }

  private func string(_ object: NSObject, _ selector: Selector) -> String? {
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as? String
  }
}
