import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

/// The whole window with the Activity tab in front.
@MainActor func activityWindow(model: LogbookModel, preferences: UserDefaults) -> ContentView {
  ContentView(
    model: model, preferences: preferences,
    tabs: OpenedTabs(
      runtime: briefRuntime, reader: RepositoryReader(runtime: fixtureRuntime), writer: RepositoryWriter(runtime: fixtureRuntime),
      preferences: preferences, selection: .activity))
}

@MainActor func activityView(model: LogbookModel, preferences: UserDefaults) -> ActivityView {
  ActivityView(model: model, preferences: preferences, collapsed: .constant(CollapsedGroups())) { _, _ in }
}

@MainActor func isAccessibilitySelected(_ element: NSObject) -> Bool {
  let selector = #selector(NSAccessibilityProtocol.isAccessibilitySelected)
  guard element.responds(to: selector) else { return false }
  // SwiftUI's virtual nodes can't be cast to the protocol.
  return unsafeBitCast(element.method(for: selector), to: (@convention(c) (NSObject, Selector) -> Bool).self)(element, selector)
}

/// A view in a window that nobody sees, driven through what it offers to assistive technology.
@MainActor final class HostedView {
  let panel: OffscreenPanel
  private let accessibilityMode: NSNumber?

  init(_ view: some View, width: CGFloat = 1_280, height: CGFloat = 1_000, styleMask: NSWindow.StyleMask = [.borderless]) {
    let application = NSApplication.shared
    application.finishLaunching()
    // Without it a scrolled list offers none of its rows.
    accessibilityMode = NativeAccessibilityMode.value(in: application)
    NativeAccessibilityMode.set(true, in: application)
    let size = NSSize(width: width, height: height)
    panel = OffscreenPanel(
      contentRect: NSRect(origin: OffscreenPanel.origin, size: size), styleMask: styleMask, backing: .buffered, defer: false)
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
  func element(_ name: String) -> NSObject? { element(name, in: panel) }
  func element(_ name: String, in window: NSWindow) -> NSObject? {
    let names = [
      #selector(NSAccessibilityProtocol.accessibilityIdentifier), #selector(NSAccessibilityProtocol.accessibilityLabel),
      #selector(NSAccessibilityProtocol.accessibilityTitle), #selector(NSAccessibilityProtocol.accessibilityValue),
    ]
    return elements(window).first { element in names.contains { string(element, $0) == name } }
  }

  /// Everything an element and those inside it say, in reading order.
  func text(of name: String) -> [String] { element(name).map { text(in: $0) } ?? [] }
  func text(in element: NSObject) -> [String] {
    elements(element).flatMap { part in
      [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)].compactMap {
        string(part, $0)
      }
    }.filter { !$0.isEmpty }
  }

  /// A popover is a window of its own. This is the one with an element of this name in it.
  func popover(with name: String) -> NSWindow? {
    NSApplication.shared.windows.first { $0 !== panel && $0.isVisible && element(name, in: $0) != nil }
  }

  func press(_ name: String, in window: NSWindow? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
    let window = window ?? panel
    try await waitUntil(file: file, line: line) { self.element(name, in: window) != nil }
    _ = element(name, in: window)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
  }

  /// Presses a row and waits until its list has the keyboard, which SwiftUI moves when the main thread has nothing else to do. A key sent
  /// before that would still go to another list.
  func moveKeyboard(to name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await press(name, file: file, line: line)
    await settle()
  }

  /// Waits until the main thread has had nothing to do twice, by when SwiftUI has carried out what a change leads to.
  func settle() async {
    for _ in 1...2 {
      await withCheckedContinuation { continuation in
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, .max) { _, _ in
          continuation.resume()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
      }
    }
  }

  /// Scrolls the list that an element is in back to its top.
  func scrollToTop(around name: String) {
    func lists(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(lists) }
    guard let content = panel.contentView, let location = location(of: name) else { return }
    guard let list = lists(content).last(where: { $0.bounds.contains($0.convert(location, from: nil)) }) else { return }
    list.contentView.scroll(to: .zero)
    list.reflectScrolledClipView(list.contentView)
  }

  /// Chooses from the menu that a secondary click on an element brings up, without showing the menu.
  func choose(_ title: String, from name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    // A row has its menu only after it was laid out.
    try await waitUntil(file: file, line: line) { (self.menu(of: name)?.indexOfItem(withTitle: title) ?? -1) >= 0 }
    guard let menu = menu(of: name) else { return }
    menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
  }

  /// The field with this prompt.
  func field(_ prompt: String) throws -> NSTextField { try XCTUnwrap(fields.first { $0.placeholderString == prompt }) }

  var fields: [NSTextField] {
    func fields(_ view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
    return panel.contentView.map(fields) ?? []
  }

  /// Types over what a field holds, without ending to edit it.
  func replaceText(of field: NSTextField, with text: String) throws {
    field.selectText(nil)
    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
    editor.insertText(text, replacementRange: editor.selectedRange())
  }

  /// Chooses from the menu of a button, or from a menu in it, without showing it.
  func choose(_ title: String, fromMenu name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitUntil(file: file, line: line) { self.item(title, ofMenu: name) != nil }
    guard let item = item(title, ofMenu: name) else { return }
    item.menu?.performActionForItem(at: item.menu?.index(of: item) ?? 0)
  }

  func item(_ title: String, ofMenu name: String) -> NSMenuItem? {
    // SwiftUI fills a menu only when it is about to open.
    func items(_ menu: NSMenu) -> [NSMenuItem] {
      menu.delegate?.menuNeedsUpdate?(menu)
      menu.delegate?.menuWillOpen?(menu)
      return menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
    }
    return (element(name) as? NSPopUpButtonCell)?.menu.map(items)?.first { $0.title == title }
  }

  /// The middle of an element in the window.
  func location(of name: String) -> NSPoint? {
    let selector = NSSelectorFromString("accessibilityFrame")
    guard let element = element(name) else { return nil }
    let frame = unsafeBitCast(element.method(for: selector), to: (@convention(c) (NSObject, Selector) -> NSRect).self)(element, selector)
    return panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
  }

  /// Clicks twice in a row, and tries that again when it did nothing: on a busy Mac the second click can come too late to belong to the first.
  func doubleClick(_ name: String, until isDone: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitFor(name, file: file, line: line)
    for _ in 1...3 where !isDone() {
      await clickTwice(name)
      for _ in 1...100 where !isDone() { try await Task.sleep(for: .milliseconds(20)) }
    }
    XCTAssertTrue(isDone(), file: file, line: line)
  }

  private func clickTwice(_ name: String) async {
    guard let location = location(of: name) else { return }
    for clickCount in [1, 2] {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard
          let event = NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, eventNumber: clickCount, clickCount: clickCount, pressure: 1)
        else { continue }
        panel.sendEvent(event)
        // SwiftUI takes each event up before it expects the next one.
        await Task.yield()
      }
    }
  }

  /// Presses a key with the Command key. False when nothing in the window takes it.
  func pressCommand(_ key: String) -> Bool {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: panel.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
    ).map(panel.performKeyEquivalent) ?? false
  }

  enum Key: UInt16 {
    case returnKey = 36
    case delete = 51
    case escape = 53
    case downArrow = 125
    case upArrow = 126

    var characters: String {
      switch self {
      case .returnKey: "\r"
      case .delete: "\u{7F}"
      case .escape: "\u{1B}"
      case .downArrow: "\u{F701}"
      case .upArrow: "\u{F700}"
      }
    }
  }

  func press(_ key: Key) { send(key.characters, keyCode: key.rawValue) }

  /// Once only, so that a key that gets lost is noticed.
  func press(_ key: Key, until isDone: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    press(key)
    try await waitUntil(file: file, line: line) { isDone() }
  }
  func type(_ text: String) { type(text, into: panel) }
  func type(_ text: String, into window: NSWindow) { for character in text { send(String(character), keyCode: 0, to: window) } }

  private func send(_ characters: String, keyCode: UInt16, to window: NSWindow? = nil) {
    let window = window ?? panel
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
      keyCode: keyCode)
    if let event { window.sendEvent(event) }
  }

  /// What a secondary click on an element brings up, without showing it.
  func menu(of name: String) -> NSMenu? {
    guard let content = panel.contentView, let location = location(of: name) else { return nil }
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

  func isSelected(_ name: String) -> Bool { element(name).map(isAccessibilitySelected) ?? false }

  func isEnabled(_ name: String) -> Bool { isEnabled(name, in: panel) }
  /// A button that can be pressed. False while it isn’t there.
  func isEnabled(_ name: String, in window: NSWindow) -> Bool {
    let selector = #selector(NSAccessibilityProtocol.isAccessibilityEnabled)
    guard let element = element(name, in: window), element.responds(to: selector) else { return false }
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

/// The window over a workspace with the repositories `app`, which has a worktree with work in it, and `library`, which is clean.
@MainActor class RepositoryWindowTestCase: XCTestCase {
  var model: LogbookModel!
  var store: LogbookStore!
  var root: URL!
  var preferences: UserDefaults!
  var tabs: OpenedTabs!
  var browser: RepositoryBrowser { tabs.browser }
  var window: HostedView!
  private var models: [LogbookModel] = []
  /// The path the model has for a folder of the workspace.
  func path(_ name: String) -> String { (model.workspaces.first?.path ?? "") + "/" + name }
  func entry(_ name: String) -> RepositoryEntry { RepositoryEntry(workspaceID: model.workspaces.first?.id ?? "", path: path(name)) }
  func row(_ name: String) -> String { "repository-\(entry(name).id)" }
  var app: String { path("app") }
  var work: String { canonicalWorkspacePath(path("app-work")) }

  override func setUp() async throws {
    let (store, directory) = try makeTemporaryStore(now: fixtureRuntime.now)
    addTeardownBlock { @MainActor [self] in
      window?.close()
      window = nil
      for model in models { await model.cancelActions() }
      try? FileManager.default.removeItem(at: directory)
    }
    self.store = store
    root = URL(fileURLWithPath: canonicalPath(directory)).appendingPathComponent("workspace")
    for name in ["app", "library"] { try initializeRepository(at: root.appendingPathComponent(name)) }
    let work = root.appendingPathComponent("app-work")
    try runGit(["worktree", "add", "-q", "-b", "work", work.path], at: root.appendingPathComponent("app"))
    try Data("one\ntwo\n".utf8).write(to: work.appendingPathComponent("notes.txt"))
    let workspace = LogbookConfiguration.Workspace(
      name: "personal", root: root.path, repositories: [.init(name: "app"), .init(name: "library")])
    let text = try LogbookConfiguration.editing("", with: .addWorkspace(workspace)).text
    try Data(text.utf8).write(to: store.fixtureConfiguration.fileURL)
    try store.fixtureConfiguration.synchronize(store)
    _ = try registerWork(in: store, repositoryPath: root.appendingPathComponent("app").path, branch: "work", worktreePath: work.path)
    preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    model = makeModel()
    await model.refresh()
  }

  /// One that hasn’t read anything yet.
  func makeModel(
    discovery: any WorkDiscovering = GitDiscovery(runtime: fixtureRuntime),
    queueCodex: @escaping @Sendable (_ sessionID: String, _ notice: String) throws -> Bool = { _, _ in false }
  ) -> LogbookModel {
    let model = LogbookModel(
      runtime: briefRuntime, store: store, discovery: discovery, harnessActivityDiscovery: FixtureEmptyHarnessDiscovery(),
      queueCodex: queueCodex)
    models.append(model)
    return model
  }

  /// Afterwards the window refreshes the model itself, so a test makes its changes before.
  func open(reader: RepositoryReader = RepositoryReader(runtime: fixtureRuntime), styleMask: NSWindow.StyleMask = [.borderless]) {
    tabs = OpenedTabs(runtime: briefRuntime, reader: reader, writer: RepositoryWriter(runtime: fixtureRuntime), preferences: preferences)
    window = HostedView(ContentView(model: model, preferences: preferences, tabs: tabs), styleMask: styleMask)
  }
}

/// Finds what was there when a scan began, and can hold the scan at that point. Cancelling the scan lets it go as well, so that a test that
/// fails in between can end.
actor HeldDiscovery: WorkDiscovering {
  private var isHeld = false
  private(set) var isWaiting = false
  private var waiting: CheckedContinuation<Void, Never>?

  func hold() { isHeld = true }

  func release() {
    isHeld = false
    waiting?.resume()
    waiting = nil
  }

  func scan(in workspaces: [WorkspaceRoot]) async -> DiscoveryScan<DiscoveredWork> {
    let result = await GitDiscovery(runtime: fixtureRuntime).scan(in: workspaces)
    if isHeld {
      await withTaskCancellationHandler {
        await withCheckedContinuation {
          waiting = $0
          isWaiting = true
        }
      } onCancel: {
        Task { await release() }
      }
    }
    return result
  }
}
