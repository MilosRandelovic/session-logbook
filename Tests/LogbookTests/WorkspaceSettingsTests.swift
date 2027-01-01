import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

@MainActor final class WorkspaceSettingsTests: XCTestCase {
  private var directory = URL(fileURLWithPath: "/")
  private var configuration: ConfigurationStore { ConfigurationStore(fileURL: directory.appendingPathComponent("config.yml")) }

  override func setUp() async throws {
    directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory.appendingPathComponent("code/listed"), withIntermediateDirectories: true)
  }

  override func tearDown() async throws { try FileManager.default.removeItem(at: directory) }

  private var store: LogbookStore {
    LogbookStore(runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"))
  }

  private func makeModel(
    found: [String] = ["listed", "new"], store: LogbookStore? = nil, changed: @escaping @MainActor () async -> Void = {}
  ) -> WorkspaceSettingsModel {
    WorkspaceSettingsModel(store: store ?? self.store, configuration: configuration, findRepositories: { _ in found }, changed: changed)
  }

  private func write(_ text: String) throws { try Data(text.utf8).write(to: configuration.fileURL, options: .atomic) }

  func testAddingAFolderWritesAWorkspaceWithTheRepositoriesFoundInIt() async throws {
    let isNotified = expectation(description: "The app reloads after a change")
    let model = makeModel { isNotified.fulfill() }
    model.load()
    XCTAssertNil(model.selected)
    await model.addWorkspace(directory.appendingPathComponent("code"))
    await fulfillment(of: [isNotified], timeout: 5)
    XCTAssertEqual(model.selected?.repositories.map(\.name), ["listed", "new"])
    XCTAssertEqual(try configuration.read(), model.document)
    let workspace = try XCTUnwrap(model.selected)
    XCTAssertEqual(workspace.repositories.map { model.isMissing($0, in: workspace) }, [false, true])
    await model.addWorkspace(directory.appendingPathComponent("code"))
    XCTAssertEqual(model.workspaces.count, 1, "A folder that is already a workspace is selected, not added again")
    XCTAssertNil(model.errorMessage)
    let unlisted = await makeModel(found: ["listed", "other"]).unlistedRepositories(in: workspace)
    XCTAssertEqual(unlisted, ["other"])

    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("code"))
    try write("version: 1\nworkspaces:\n  - name: linked\n    root: \(link.path)\n")
    let linked = makeModel()
    linked.load()
    await linked.addWorkspace(directory.appendingPathComponent("code"))
    XCTAssertEqual(linked.workspaces.map(\.name), ["linked"], "The folder a linked root leads to is already a workspace")
    XCTAssertEqual(linked.errorMessage, "“code” uses the same folder as another workspace.")
  }

  func testRenamingKeepsTheSelectionAndARefusedChangeSaysWhyAndKeepsTheFile() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n  - name: b\n    root: ~/b\n")
    let model = makeModel()
    model.load()
    model.selectedName = "b"
    let isRenamed = await model.perform(.setWorkspace("b", .name("c"))).value
    XCTAssertTrue(isRenamed)
    XCTAssertEqual(model.selected?.name, "c")
    let saved = try configuration.readText()
    let isNamedLikeAnother = await model.perform(.setWorkspace("c", .name("a"))).value
    XCTAssertFalse(isNamedLikeAnother)
    XCTAssertEqual(model.errorMessage, "Two workspaces are named “a”.")
    XCTAssertEqual(try configuration.readText(), saved)
    let isMoved = await model.perform(.setWorkspace("c", .root("~/c"))).value
    XCTAssertTrue(isMoved)
    XCTAssertNil(model.errorMessage)
  }

  /// A model whose first save waits for the store until the gate is opened.
  private func makeWaitingModel() -> (WorkspaceSettingsModel, StoreConnectionGate) {
    let gate = StoreConnectionGate(runtime: fixtureRuntime)
    gate.arm()
    let store = LogbookStore(
      runtime: fixtureRuntime, databaseURL: directory.appendingPathComponent("logbook.sqlite3"),
      testHooks: LogbookStoreTestHooks(connectionPrepared: { _ in gate.pauseIfArmed() }))
    return (makeModel(store: store), gate)
  }

  func testAChangeMadeWhileAnotherIsSavedIsRefusedInsteadOfUndoingIt() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n    defaults:\n      protected: [main, old, older]\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    let first = model.perform(.setWorkspace("a", .protectedBranches(["main", "older"])))
    try await waitUntil { gate.didEnter }
    let second = model.perform(.setWorkspace("a", .protectedBranches(["main", "old"])))
    gate.resume.signal()
    let results = await [first.value, second.value]
    XCTAssertEqual(results, [true, false])
    XCTAssertEqual(model.selected?.protectedBranches, ["main", "older"])
    XCTAssertEqual(try configuration.read(), model.document)
    XCTAssertTrue(model.errorMessage?.contains("make your change once more") == true, model.errorMessage ?? "no message")
  }

  func testWhatTheUserDoesWhileAChangeIsSavedStays() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n  - name: b\n    root: ~/b\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    model.selectedName = "b"
    let rename = model.perform(.setWorkspace("b", .name("c")))
    try await waitUntil { gate.didEnter }
    model.selectedName = "a"
    model.showCode()
    model.code += "# typed\n"
    let typed = model.code
    gate.resume.signal()
    let isRenamed = await rename.value
    XCTAssertTrue(isRenamed)
    XCTAssertEqual(model.selected?.name, "a")
    XCTAssertEqual(model.code, typed)
    XCTAssertTrue(model.hasUnsavedCode)
  }

  func testTextTypedWhileTheCodeIsSavedStaysUnsaved() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    model.showCode()
    model.code += "# first\n"
    let first = model.code
    let save = model.saveCode()
    let repeated = model.saveCode()
    try await waitUntil { gate.didEnter }
    model.code += "# second\n"
    gate.resume.signal()
    let results = await [save.value, repeated.value]
    XCTAssertEqual(results, [true, true], "Saving the same text twice is not a change made elsewhere")
    XCTAssertEqual(try configuration.readText(), first)
    XCTAssertEqual(model.code, first + "# second\n")
    XCTAssertTrue(model.hasUnsavedCode)
  }

  func testAChangeMadeElsewhereIsLoadedInsteadOfOverwritten() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let model = makeModel()
    model.load()
    try write("version: 1\nworkspaces:\n  - name: elsewhere\n    root: ~/a\n")
    let isSaved = await model.perform(.setWorkspace("a", .root("~/b"))).value
    XCTAssertFalse(isSaved)
    XCTAssertTrue(model.errorMessage?.contains("changed elsewhere") == true)
    XCTAssertEqual(model.workspaces.map(\.name), ["elsewhere"])
  }

  func testAFileThatCannotBeReadOpensAsCodeUntilItIsCorrected() async throws {
    try write("version: 1\nworkspaces: a\n")
    let model = makeModel()
    model.load()
    XCTAssertTrue(model.isEditingCode)
    XCTAssertEqual(model.code, "version: 1\nworkspaces: a\n")
    XCTAssertEqual(model.errorMessage, "Line 2: “workspaces” must be a list.")
    model.showForm()
    XCTAssertTrue(model.isEditingCode)
    model.code = "version: 1\nworkspaces:\n  - name: a\n"
    _ = await model.saveCode().value
    XCTAssertEqual(model.errorMessage, "Line 3: “root” is missing.")
    model.load()
    XCTAssertEqual(model.code, "version: 1\nworkspaces:\n  - name: a\n", "Returning to the window keeps unsaved text")
    model.code += "    root: ~/a\n"
    _ = await model.saveCode().value
    XCTAssertNil(model.errorMessage)
    model.showForm()
    XCTAssertFalse(model.isEditingCode)
    XCTAssertEqual(model.selected?.root, "~/a")
  }

  func testCodeViewRevertsToTheFileAndKeepsTheFormClosedWhileUnsaved() throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let model = makeModel()
    model.load()
    model.showCode()
    let saved = model.code
    XCTAssertEqual(saved, try configuration.readText())
    model.code += "x"
    model.showForm()
    XCTAssertTrue(model.isEditingCode, "Unsaved text must not disappear behind the form")
    model.revertCode()
    XCTAssertEqual(model.code, saved)
    model.showForm()
    XCTAssertFalse(model.isEditingCode)
  }

  func testCodeKeepsWhatWasTypedWhenTheFileChangedElsewhere() async throws {
    let typed = "version: 1\nworkspaces:\n  - name: typed\n    root: ~/a\n"
    let elsewhere = "version: 1\nworkspaces:\n  - name: elsewhere\n    root: ~/a\n"
    for isReplacing in [true, false] {
      try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
      let model = makeModel()
      model.load()
      model.showCode()
      model.code = typed
      try write(elsewhere)
      _ = await model.saveCode().value
      XCTAssertTrue(model.errorMessage?.contains("isn’t saved yet") == true, model.errorMessage ?? "no message")
      XCTAssertEqual(model.code, typed)
      XCTAssertEqual(try configuration.readText(), elsewhere)
      if isReplacing { _ = await model.saveCode().value } else { model.revertCode() }
      XCTAssertNil(model.errorMessage)
      XCTAssertEqual(model.code, isReplacing ? typed : elsewhere)
      XCTAssertEqual(try configuration.readText(), model.code)
    }
  }

  func testAFolderThatCannotBeSearchedIsReportedAndNotAdded() async {
    let model = WorkspaceSettingsModel(
      store: store, configuration: configuration, findRepositories: { _ in throw LogbookError.invalid("Not readable") }, changed: {})
    model.load()
    await model.addWorkspace(directory.appendingPathComponent("code"))
    XCTAssertEqual(model.errorMessage, LogbookError.invalid("Not readable").localizedDescription)
    XCTAssertEqual(model.workspaces, [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.fileURL.path))
  }

  func testFormControlsWriteTheFile() async throws {
    try write(
      """
      version: 1
      workspaces:
        - name: a
          root: \(directory.path)/code
          defaults:
            remote: git@example.invalid:me/{name}.git
            protected: [main, old]
          repositories:
            - listed
            - name: own
              remote: git@example.invalid:other/own.git
              checks: [make test]

      """)
    let model = makeModel()
    model.load()
    NSApplication.shared.finishLaunching()
    let host = NSHostingView(rootView: WorkspaceSettingsView(model: model).environment(\.accessibilityEnabled, true))
    let panel = OffscreenPanel(
      contentRect: NSRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = host
    panel.orderFrontRegardless()
    defer { panel.close() }
    func element(_ label: String, in window: NSWindow? = nil) -> NSObject? {
      accessibilityElements(window ?? panel).first {
        stringValue($0, selector: #selector(NSAccessibilityProtocol.accessibilityLabel)) == label
          || stringValue($0, selector: #selector(NSAccessibilityProtocol.accessibilityTitle)) == label
      }
    }
    func press(_ label: String, in window: NSWindow? = nil) async throws {
      try await waitUntil { element(label, in: window) != nil }
      _ = element(label, in: window)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
    }
    func workspace() throws -> LogbookConfiguration.Workspace { try XCTUnwrap(configuration.read()?.configuration.workspaces.first) }

    try await waitUntil { element("own") != nil }
    XCTAssertNil(element("Repository remote"))
    let row = try XCTUnwrap(element("own"))
    XCTAssertEqual(
      stringValue(row, selector: #selector(NSAccessibilityProtocol.accessibilityValue)), "Collapsed, Not on this Mac · Own remote · Checks")
    try await press("own")
    try await waitUntil { element("Repository remote") != nil && element("Check") != nil }
    try await press("Remove check make test")
    try await waitUntil { (try? workspace().repositories.last?.checks) == [] }
    try await press("Stop protecting old")
    try await waitUntil { (try? workspace().protectedBranches) == ["main"] }

    try await press("Add Repositories")
    try await waitUntil { panel.attachedSheet != nil }
    let sheet = try XCTUnwrap(panel.attachedSheet)
    try await press("Select All", in: sheet)
    try await waitUntil { element("Select None", in: sheet) != nil }
    try await press("Add", in: sheet)
    try await waitUntil { panel.attachedSheet == nil }
    XCTAssertEqual(try workspace().repositories.map(\.name), ["listed", "own", "new"])

    try await press("Edit as Code")
    try await waitUntil { element("Back to Form") != nil }
    XCTAssertEqual(model.code, try configuration.readText())
  }

  private func accessibilityElements(_ object: Any) -> [NSObject] {
    guard let element = object as? NSObject else { return [] }
    // SwiftUI's virtual AX nodes implement getters without advertising the full AppKit protocol.
    let selector = #selector(NSAccessibilityProtocol.accessibilityChildren)
    guard element.responds(to: selector) else { return [element] }
    let children = element.perform(selector)?.takeUnretainedValue() as? [Any] ?? []
    return [element] + children.flatMap(accessibilityElements)
  }

  private func stringValue(_ object: NSObject, selector: Selector) -> String? {
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as? String
  }
}
