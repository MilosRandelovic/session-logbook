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
    let isMadeAgain = await model.perform(.setWorkspace("a", .protectedBranches(["main", "old"]))).value
    XCTAssertTrue(isMadeAgain)
    XCTAssertEqual(try configuration.read()?.configuration.workspaces.first?.protectedBranches, ["main", "old"])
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
    let isSaved = await model.saveCode().value
    XCTAssertFalse(isSaved, "The text was typed on top of the file as it was before the rename")
    XCTAssertTrue(model.errorMessage?.contains("isn’t saved yet") == true, model.errorMessage ?? "no message")
    XCTAssertEqual(try configuration.read()?.configuration.workspaces.map(\.name), ["a", "c"])
    let isReplaced = await model.saveCode().value
    XCTAssertTrue(isReplaced)
    XCTAssertEqual(try configuration.readText(), typed)
  }

  func testCodeThatWasNotTypedInFollowsAChangeSavedMeanwhile() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    let rename = model.perform(.setWorkspace("a", .name("b")))
    try await waitUntil { gate.didEnter }
    model.showCode()
    gate.resume.signal()
    let isRenamed = await rename.value
    XCTAssertTrue(isRenamed)
    XCTAssertEqual(model.code, "version: 1\nworkspaces:\n  - name: b\n    root: ~/a\n")
    XCTAssertFalse(model.hasUnsavedCode)
    model.code += "# typed\n"
    let isSaved = await model.saveCode().value
    XCTAssertTrue(isSaved, model.errorMessage ?? "no message")
  }

  func testARefusedChangeKeepsTypedCodeWithoutLettingItUndoTheOtherChange() async throws {
    let elsewhere = "version: 1\nworkspaces:\n  - name: elsewhere\n    root: ~/a\n"
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    let rename = model.perform(.setWorkspace("a", .name("b")))
    try await waitUntil { gate.didEnter }
    model.showCode()
    model.code += "# typed\n"
    let typed = model.code
    try write(elsewhere)
    gate.resume.signal()
    let results = await [rename.value, model.saveCode().value]
    XCTAssertEqual(results, [false, false])
    XCTAssertEqual(model.code, typed)
    XCTAssertEqual(try configuration.readText(), elsewhere)
  }

  func testTheSameChangeMadeTwiceBeforeItIsSavedIsOneChange() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    let first = model.perform(.setWorkspace("a", .root("~/b")))
    try await waitUntil { gate.didEnter }
    let second = model.perform(.setWorkspace("a", .root("~/b")))
    gate.resume.signal()
    let results = await [first.value, second.value]
    XCTAssertEqual(results, [true, true])
    XCTAssertNil(model.errorMessage)
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    model.load()
    let isSaved = await model.perform(.setWorkspace("a", .root("~/b"))).value
    XCTAssertTrue(isSaved)
    XCTAssertEqual(try configuration.read()?.configuration.workspaces.first?.root, "~/b", "Once saved, the same change can be made again")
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
    let second = model.code
    gate.resume.signal()
    let results = await [save.value, repeated.value]
    XCTAssertEqual(results, [true, true], "Pressing Save twice is one save")
    XCTAssertEqual(try configuration.readText(), first)
    XCTAssertEqual(model.code, second)
    XCTAssertTrue(model.hasUnsavedCode)
    let isSaved = await model.saveCode().value
    XCTAssertTrue(isSaved, "Text typed on top of a save continues it")
    XCTAssertEqual(try configuration.readText(), second)
  }

  func testTheCodeViewOnlyTakesTypingWhileItsTextIsSaved() async throws {
    let original = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n"
    try write(original)
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    model.showCode()
    model.code += "# saved\n"
    let saved = model.code
    let save = model.saveCode()
    try await waitUntil { gate.didEnter }
    XCTAssertTrue(model.isSavingCode)
    model.revertCode()
    XCTAssertEqual(model.code, saved)
    model.code = original
    model.showForm()
    XCTAssertTrue(model.isEditingCode)
    gate.resume.signal()
    var isSaved = await save.value
    XCTAssertTrue(isSaved)
    XCTAssertFalse(model.isSavingCode)
    XCTAssertEqual(try configuration.readText(), saved)
    XCTAssertEqual(model.code, original, "What the user took out again must not come back")
    isSaved = await model.saveCode().value
    XCTAssertTrue(isSaved)
    XCTAssertEqual(try configuration.readText(), original)
  }

  func testTextCorrectedWhileASaveOfItFailsCanBeSaved() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: \(directory.path)/code\n")
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("code"))
    let (model, gate) = makeWaitingModel()
    defer { gate.resume.signal() }
    model.load()
    model.showCode()
    model.code += "  - name: b\n    root: \(link.path)\n"
    let save = model.saveCode()
    try await waitUntil { gate.didEnter }
    model.code = model.code.replacingOccurrences(of: link.path, with: "~/b")
    let corrected = model.code
    gate.resume.signal()
    var isSaved = await save.value
    XCTAssertFalse(isSaved)
    XCTAssertEqual(model.errorMessage, "“b” uses the same folder as another workspace.")
    isSaved = await model.saveCode().value
    XCTAssertTrue(isSaved, model.errorMessage ?? "no message")
    XCTAssertEqual(try configuration.readText(), corrected)
  }

  func testTheFirstConfigurationCanBeTypedAsCode() async throws {
    let model = makeModel()
    model.load()
    model.showCode()
    XCTAssertEqual(model.code, "")
    model.code = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n"
    let isSaved = await model.saveCode().value
    XCTAssertTrue(isSaved, model.errorMessage ?? "no message")
    XCTAssertEqual(try configuration.readText(), model.code)
  }

  func testAChangeMadeElsewhereIsLoadedInsteadOfOverwritten() async throws {
    try write("version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n")
    let model = makeModel()
    model.load()
    try write("version: 1\nworkspaces:\n  - name: elsewhere\n    root: ~/a\n")
    let isSaved = await model.perform(.setWorkspace("a", .root("~/b"))).value
    XCTAssertFalse(isSaved)
    XCTAssertTrue(model.errorMessage?.contains("make your change once more") == true, model.errorMessage ?? "no message")
    XCTAssertEqual(model.workspaces.map(\.name), ["elsewhere"])
    try write("version: 1\nworkspaces: a\n")
    let isSavedOverMistake = await model.perform(.setWorkspace("elsewhere", .root("~/b"))).value
    XCTAssertFalse(isSavedOverMistake)
    XCTAssertEqual(model.errorMessage, "Line 2: “workspaces” must be a list.", "The form can’t show this file, so the code view has to")
    XCTAssertTrue(model.isEditingCode)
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
    XCTAssertNil(model.errorMessage, "The file is still what the text was typed on")
    model.showForm()
    XCTAssertFalse(model.isEditingCode)
    XCTAssertEqual(model.selected?.root, "~/a")
  }

  func testAFileCorrectedInAnotherEditorOpensInTheFormAgain() throws {
    try write("version: 1\nworkspaces: a\n")
    let model = makeModel()
    model.load()
    XCTAssertNotNil(model.errorMessage)
    let corrected = "version: 1\nworkspaces:\n  - name: a\n    root: ~/a\n"
    try write(corrected)
    model.load()
    XCTAssertEqual(model.code, corrected)
    XCTAssertNil(model.errorMessage)
    model.showForm()
    XCTAssertFalse(model.isEditingCode)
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
              checks: [make test, make lint]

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
    func field(_ text: String) -> NSTextField? { textFields(in: host).first { $0.stringValue == text } }
    let check = try XCTUnwrap(field("make test"))
    check.selectText(nil)
    let editor = try XCTUnwrap(check.currentEditor() as? NSTextView)
    editor.insertText("half", replacementRange: editor.selectedRange())
    XCTAssertNotNil(field("half"))
    try await press("Remove check make test")
    // The model follows the file, and the next change is made to what the model shows.
    try await waitUntil { model.selected?.repositories.last?.checks == ["make lint"] }
    // Text typed for a check that was removed must not be saved as the one that took its place.
    try await waitUntil { field("half") == nil }
    panel.makeFirstResponder(nil)
    try await press("Stop protecting old")
    try await waitUntil { model.selected?.protectedBranches == ["main"] }
    XCTAssertEqual(try workspace().protectedBranches, ["main"])
    XCTAssertEqual(try workspace().repositories.last?.checks, ["make lint"])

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

  private func textFields(in view: NSView) -> [NSTextField] {
    view.subviews.flatMap { [$0 as? NSTextField].compactMap { $0 } + textFields(in: $0) }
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
