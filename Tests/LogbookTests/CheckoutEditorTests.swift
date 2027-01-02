import AppKit
import SwiftUI
import XCTest

@testable import Logbook
@testable import LogbookCore

/// Staging and committing in the worktree of `app`, which has the new file `notes.txt`.
@MainActor final class CheckoutEditorTests: RepositoryWindowTestCase {
  private let reader = RepositoryReader(runtime: fixtureRuntime)
  private let undoManager = UndoManager()
  private let viewer = UUID()
  private var editor: CheckoutEditor { tabs.editor }

  override func setUp() async throws {
    try await super.setUp()
    tabs = OpenedTabs(runtime: briefRuntime, reader: reader, writer: RepositoryWriter(runtime: fixtureRuntime), preferences: preferences)
  }

  private func write(_ text: String, to name: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: work + "/" + name)) }
  private func text(_ name: String) -> String? { try? String(contentsOfFile: work + "/" + name, encoding: .utf8) }
  private func status() throws -> [String] {
    String(decoding: try fixtureGit(["status", "--porcelain"], at: URL(fileURLWithPath: work)), as: UTF8.self).split(separator: "\n").map(
      String.init)
  }
  private func subjects() throws -> [String] {
    String(decoding: try fixtureGit(["log", "--format=%s"], at: URL(fileURLWithPath: work)), as: UTF8.self).split(separator: "\n").map(
      String.init)
  }
  private func perform(_ action: CheckoutAction) async { await editor.perform(action, in: work, of: model.workspaces)?.value }
  private func commit() async { await editor.commit(on: "work", protection: nil, in: work, of: model.workspaces)?.value }
  private func amend() async throws {
    await editor.amend(try XCTUnwrap(model.repositories.first?.worktrees.first?.status.head), in: work, of: model.workspaces)?.value
  }
  private func undo() async { await editor.undo(in: work, of: model.workspaces)?.value }
  private func file(_ name: String, isStaged: Bool = false) throws -> ChangedFile {
    try XCTUnwrap(reader.changes(at: work, in: model.workspaces).first { $0.id == .init(path: name, isStaged: isStaged) }, name)
  }
  private func hunk(_ file: ChangedFile) throws -> FileDifference.Hunk {
    guard case .text(let hunks) = try reader.difference(of: file, at: work, in: model.workspaces) else {
      throw LogbookError.invalid("No text")
    }
    return try XCTUnwrap(hunks.first)
  }

  // MARK: What is kept

  func testSaysWhatWasDiscardedAndCommittedAndTakesItBack() async throws {
    var changes = 0
    editor.changed = { changes += 1 }
    try write("changed\n", to: "README.md")
    try write("one\ntwo\nthree\n", to: "notes.txt")

    let notes = try file("notes.txt")
    await perform(.discardLines([0, 2], of: try hunk(notes), in: notes))
    XCTAssertEqual(editor[work].announcement?.text, "Discarded 2 lines in notes.txt")
    XCTAssertEqual(text("notes.txt"), "two\n")
    await perform(.discard([notes]))
    XCTAssertEqual(editor[work].announcement?.text, "Discarded notes.txt")
    await undo()
    XCTAssertNil(editor[work].announcement)
    await perform(.discard(try reader.changes(at: work, in: model.workspaces)))
    XCTAssertEqual(editor[work].announcement?.text, "Discarded 2 files")
    await undo()
    XCTAssertEqual(changes, 5)

    await perform(.stage([try file("README.md")]))
    XCTAssertNil(editor[work].announcement, "It can be seen in the lists")
    XCTAssertEqual(changes, 5, "The rest of the window shows nothing of it")
    editor[work].message = "Subject\n\nBody"
    await commit()
    XCTAssertEqual(editor[work].announcement?.text, "Committed “Subject”")
    XCTAssertEqual(editor[work].message, "")
    XCTAssertEqual(try subjects(), ["Subject", "Initial commit"])
    await undo()
    XCTAssertEqual(editor[work].message, "Subject\n\nBody", "It is there to edit again")
    XCTAssertEqual(try status(), ["M  README.md", "?? notes.txt"])
    await undo()
    await undo()
    XCTAssertEqual(text("notes.txt"), "one\ntwo\nthree\n")
    XCTAssertEqual(try status(), [" M README.md", "?? notes.txt"])
    XCTAssertEqual(editor[work].steps, [])
    await undo()
    XCTAssertNil(editor[work].failure, "Nothing is left to undo")
  }

  func testAMessageThatWasBegunStaysWhenACommitFailsOrIsUndone() async throws {
    editor[work].message = "Too early"
    await commit()
    XCTAssertTrue(editor[work].failure?.contains("nothing added to commit") == true, editor[work].failure ?? "")
    XCTAssertEqual(editor[work].message, "Too early")
    XCTAssertEqual(editor[app], .init(), "Another checkout has its own")
    await perform(.stage([try file("notes.txt")]))
    XCTAssertNil(editor[work].failure)
    await commit()
    editor[work].message = "The next one"
    await undo()
    XCTAssertEqual(editor[work].message, "The next one")
  }

  func testAFailedUndoCanBeTriedAgain() async throws {
    await perform(.discard([try file("notes.txt")]))
    try write("theirs\n", to: "notes.txt")
    await undo()
    XCTAssertEqual(editor[work].failure, "notes.txt has changed since, so this can’t be undone.")
    XCTAssertNotNil(editor[work].announcement)
    try FileManager.default.removeItem(atPath: work + "/notes.txt")
    await undo()
    XCTAssertEqual(text("notes.txt"), "one\ntwo\n")
  }

  func testAmendingBringsTheLastMessageBack() async throws {
    try await amend()
    XCTAssertEqual(editor[work].message, "Initial commit")
    editor.stopAmending(in: work)
    XCTAssertEqual(editor[work].message, "", "It went with its reason")
    try await amend()
    editor[work].message = "Mine"
    editor.stopAmending(in: work)
    try await amend()
    XCTAssertEqual(editor[work].message, "Mine", "A message that was begun stays")
    await commit()
    XCTAssertEqual(try subjects(), ["Mine"])
    XCTAssertEqual(editor[work].announcement?.text, "Changed the last commit")
    XCTAssertFalse(editor[work].isAmending)
  }

  func testOnlyTheCommitThatWasSeenIsAmended() async throws {
    let at = URL(fileURLWithPath: work)
    // The window only finds out about this one with the next scan.
    try runGit(["commit", "-q", "--allow-empty", "-m", "Since the scan"], at: at)
    var changes = 0
    editor.changed = { changes += 1 }
    editor[work].message = "Mine"
    try await amend()
    XCTAssertEqual(editor[work].failure, LogbookError.notLastCommit.localizedDescription, "The user has not seen what it would change")
    XCTAssertFalse(editor[work].isAmending)
    XCTAssertEqual(editor[work].message, "Mine")
    XCTAssertEqual(changes, 1, "The window shows it now")
    editor[work].message = ""
    await model.rescan()
    try await amend()
    XCTAssertEqual(editor[work].message, "Since the scan")
    try runGit(["commit", "-q", "--allow-empty", "-m", "Theirs"], at: at)
    await commit()
    XCTAssertTrue(editor[work].failure?.hasPrefix("There is another commit by now") == true, editor[work].failure ?? "")
    XCTAssertEqual(try subjects(), ["Theirs", "Since the scan", "Initial commit"])
    await perform(.checkOut("work", .here))
    XCTAssertFalse(editor[work].isAmending, "Another commit can be the last one now")
    XCTAssertEqual(editor[work].message, "")
  }

  func testSaysThatTheCommitToAmendCouldNotBeRead() async throws {
    let gone = root.appendingPathComponent("gone").path
    await editor.amend("0123456", in: gone, of: model.workspaces)?.value
    XCTAssertNotNil(editor[gone].failure, "The switch would be on without the message that it is about")
    XCTAssertFalse(editor[gone].isAmending)
  }

  func testAConfirmedActionThatComesTooLateSaysSo() async throws {
    let action = CheckoutAction.commit("Mine", amending: nil, on: "work")
    let confirmation = CheckoutEditor.Confirmation(action: action, question: try XCTUnwrap(action.question(about: .protected("work"))))
    let other = editor.perform(.stage([try file("notes.txt")]), in: work, of: model.workspaces)
    editor[work].confirmation = confirmation
    XCTAssertNil(editor.confirm(confirmation, in: work, of: model.workspaces))
    await other?.value
    let reason = "Commit wasn’t done, because something else was going on in this checkout. Try it again."
    XCTAssertEqual(editor[work].failure, reason)
    XCTAssertNil(editor[work].confirmation)
    await editor.confirm(confirmation, in: work, of: model.workspaces)?.value
    XCTAssertNil(editor[work].failure)
    XCTAssertEqual(try subjects(), ["Mine", "Initial commit"])
  }

  func testACommitFromHereIsAmendedBeforeTheNextScan() async throws {
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "Mine"
    await commit()
    try write("forgotten\n", to: "forgotten.txt")
    await perform(.stage([try file("forgotten.txt")]))
    try await amend()
    XCTAssertNil(editor[work].failure)
    XCTAssertEqual(editor[work].message, "Mine")
    editor[work].message = "Mine, said better"
    await commit()
    XCTAssertNil(editor[work].failure)
    XCTAssertEqual(try subjects(), ["Mine, said better", "Initial commit"])
    try runGit(["commit", "-q", "--allow-empty", "-m", "Theirs"], at: URL(fileURLWithPath: work))
    try await amend()
    XCTAssertEqual(editor[work].failure, LogbookError.notLastCommit.localizedDescription)
  }

  func testTheNextMessageCanBeBegunDuringACommit() async throws {
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "This one"
    let commit = editor.commit(on: "work", protection: nil, in: work, of: model.workspaces)
    editor[work].message = "The next one"
    await commit?.value
    XCTAssertEqual(editor[work].message, "The next one")
    XCTAssertEqual(try subjects(), ["This one", "Initial commit"])
  }

  private func merge(_ message: String) -> UnfinishedMerge { UnfinishedMerge(kind: .merge, source: nil, message: message) }

  func testASuggestedMessageGoesWithItsReason() async throws {
    editor.suggest(merge("Merge branch 'a' into work"), in: work)
    editor.suggest(merge("Merge branch 'b' into work"), in: work)
    XCTAssertEqual(editor[work].message, "Merge branch 'b' into work", "The user didn’t write the first one")
    editor.suggest(merge(""), in: work)
    XCTAssertEqual(editor[work].message, "Merge branch 'b' into work", "Nothing is suggested")
    editor[work].message += ", finally"
    editor.suggest(nil, in: work)
    XCTAssertEqual(editor[work].message, "Merge branch 'b' into work, finally", "The user made it their own")

    editor[work].message = ""
    try await amend()
    editor.suggest(nil, in: work)
    XCTAssertEqual(editor[work].message, "Initial commit", "It has another reason")
    editor.suggest(merge("Merge branch 'a' into work"), in: work)
    editor.stopAmending(in: work)
    XCTAssertEqual(editor[work].message, "Merge branch 'a' into work")

    editor[work].message = ""
    let at = URL(fileURLWithPath: work)
    try runGit(["checkout", "-q", "-b", "side"], at: at)
    try write("side\n", to: "side.txt")
    try runGit(["add", "side.txt"], at: at)
    try runGit(["commit", "-q", "-m", "Side"], at: at)
    try runGit(["checkout", "-q", "work"], at: at)
    await perform(.merge(.init(name: "side"), into: "work", by: .squash))
    XCTAssertEqual(editor[work].message, "Side")
    await undo()
    XCTAssertEqual(editor[work].message, "")
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "Mine"
    await commit()
    await undo()
    editor.suggest(merge("Merge branch 'a' into work"), in: work)
    XCTAssertEqual(editor[work].message, "Mine", "The user wrote it")
  }

  func testWhatDoesNotDependOnCommitsCanStillBeUndoneAfterThem() async throws {
    let at = URL(fileURLWithPath: work)
    let remote = root.appendingPathComponent("remote.git")
    try runGit(["init", "-q", "--bare", remote.path], at: root)
    try runGit(["remote", "add", "origin", remote.path], at: at)
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    try write("changed\n", to: "README.md")
    await perform(.discard([try file("README.md")]))
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "Mine"
    await commit()
    XCTAssertEqual(editor[work].steps.map(\.action.name), ["Discard", "Stage", "Commit"])
    await perform(.push("work", to: nil))
    XCTAssertNil(editor[work].failure)
    XCTAssertEqual(editor[work].steps.map(\.action.name), ["Discard"])
    XCTAssertEqual(undoManager.undoActionName, "Discard")
    await undo()
    XCTAssertEqual(text("README.md"), "changed\n")
  }

  func testNothingBeforeTheEndOfAMergeCanBeUndone() async throws {
    let at = URL(fileURLWithPath: work)
    try write("mine\n", to: "README.md")
    try runGit(["commit", "-q", "-am", "Mine"], at: at)
    try runGit(["checkout", "-q", "-b", "side", "HEAD~1"], at: at)
    try write("theirs\n", to: "README.md")
    try runGit(["commit", "-q", "-am", "Theirs"], at: at)
    XCTAssertThrowsError(try runGit(["merge", "work"], at: at))
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    try write("both\n", to: "README.md")
    await perform(.stage([ChangedFile(path: "README.md", kind: .modified)]))
    XCTAssertTrue(undoManager.canUndo)
    editor[work].message = "Merge"
    await editor.commit(on: "side", protection: nil, in: work, of: model.workspaces)?.value
    XCTAssertEqual(editor[work].announcement, .init(text: "Committed “Merge”", step: nil))
    XCTAssertEqual(editor[work].steps, [])
    XCTAssertFalse(undoManager.canUndo)
  }

  func testOneThingIsDoneAtATime() async throws {
    let first = editor.perform(.stage([try file("notes.txt")]), in: work, of: model.workspaces)
    XCTAssertTrue(editor[work].isWorking)
    XCTAssertNil(editor.commit(on: "work", protection: nil, in: work, of: model.workspaces))
    await first?.value
    XCTAssertFalse(editor[work].isWorking)
  }

  func testTheEditMenuUndoesOnlyWhatIsShown() async throws {
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    await perform(.stage([try file("notes.txt")]))
    XCTAssertEqual(undoManager.undoActionName, "Stage")
    await perform(.unstage([try file("notes.txt", isStaged: true)]))
    XCTAssertEqual(undoManager.undoActionName, "Unstage")
    editor.show(app, of: model.workspaces, in: viewer, undoManager: undoManager)
    XCTAssertFalse(undoManager.canUndo, "Nobody would see what it does")
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    XCTAssertEqual(undoManager.undoActionName, "Unstage")
    undoManager.undo()
    try await waitUntil { self.editor[self.work].steps.count == 1 && !self.editor[self.work].isWorking }
    XCTAssertEqual(try status(), ["A  notes.txt"])
    let next = UUID()
    editor.show(work, of: model.workspaces, in: next, undoManager: undoManager)
    editor.close(viewer)
    XCTAssertTrue(undoManager.canUndo, "The next view appeared before the last one was gone")
    // What is registered in one turn of the run loop stays one step to undo until the turn is over.
    try await waitUntil { self.undoManager.groupingLevel == 0 }
    editor.close(next)
    XCTAssertFalse(undoManager.canUndo)
    editor.show(app, of: model.workspaces, in: viewer, undoManager: undoManager)
    await perform(.unstage([try file("notes.txt", isStaged: true)]))
    XCTAssertFalse(undoManager.canUndo, "It was done where it can’t be seen")
  }

  func testTheEditMenuGoesBackInTheOrderOfWhatWasDone() async throws {
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    await perform(.discard([try file("notes.txt")]))
    try await waitUntil { self.undoManager.groupingLevel == 0 }
    undoManager.registerUndo(withTarget: self) { _ in }
    undoManager.setActionName("Typing")
    await perform(.fetch)
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    XCTAssertEqual(undoManager.undoActionName, "Typing", "It is newer than what was discarded")
    try await waitUntil { self.undoManager.groupingLevel == 0 }
    undoManager.undo()
    XCTAssertEqual(undoManager.undoActionName, "Discard")
    let other = UndoManager()
    editor.show(work, of: model.workspaces, in: viewer, undoManager: other)
    XCTAssertFalse(undoManager.canUndo)
    XCTAssertEqual(other.undoActionName, "Discard")
  }

  /// Presses ⌘Z, and waits until it is there again or nothing is left.
  private func pressUndo(leaving count: Int) async throws {
    undoManager.undo()
    try await waitUntil {
      self.editor[self.work].steps.count == count && !self.editor[self.work].isWorking && self.undoManager.canUndo == (count > 0)
    }
  }

  func testTheEditMenuGoesBackOneStepAtATime() async throws {
    try write("changed\n", to: "README.md")
    await perform(.stage([try file("notes.txt")]))
    await perform(.discard([try file("README.md")]))
    await perform(.unstage([try file("notes.txt", isStaged: true)]))
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    try await waitUntil { self.undoManager.groupingLevel == 0 }
    try await pressUndo(leaving: 2)
    XCTAssertEqual(undoManager.undoActionName, "Discard")
    // The bar takes the next one back.
    await undo()
    XCTAssertEqual(undoManager.undoActionName, "Stage")
    XCTAssertEqual(try status(), [" M README.md", "A  notes.txt"])
    try await pressUndo(leaving: 0)
    XCTAssertEqual(try status(), [" M README.md", "?? notes.txt"])
  }

  func testTheEditMenuKeepsAStepThatItCouldNotUndo() async throws {
    editor.show(work, of: model.workspaces, in: viewer, undoManager: undoManager)
    await perform(.discard([try file("notes.txt")]))
    try write("theirs\n", to: "notes.txt")
    try await pressUndo(leaving: 1)
    XCTAssertEqual(editor[work].failure, "notes.txt has changed since, so this can’t be undone.")
    try FileManager.default.removeItem(atPath: work + "/notes.txt")
    // While something else is done, it does nothing. This one fails, as nothing is followed.
    let other = editor.perform(.pull, in: work, of: model.workspaces)
    try await pressUndo(leaving: 1)
    await other?.value
    XCTAssertNil(text("notes.txt"))
    try await pressUndo(leaving: 0)
    XCTAssertEqual(text("notes.txt"), "one\ntwo\n")
  }

  func testAChangeDuringAScanThatIsGivenUpIsFoundWithTheNextRefresh() async throws {
    let discovery = HeldDiscovery()
    let model = makeModel(discovery: discovery)
    await model.refresh()
    await model.refresh()
    let revision = model.scanRevision
    await discovery.hold()
    let scan = Task { await model.rescan() }
    try await waitUntil { await discovery.isWaiting }
    model.rescanAfterChange()
    scan.cancel()
    await scan.value
    XCTAssertEqual(model.scanRevision, revision)
    await discovery.release()
    await model.refresh()
    XCTAssertEqual(model.scanRevision, revision + 1)
    await model.refresh()
    XCTAssertEqual(model.scanRevision, revision + 1)
  }

  func testAChangeDuringAScanIsFollowedByAnother() async throws {
    let discovery = HeldDiscovery()
    let model = makeModel(discovery: discovery)
    await model.refresh()
    await discovery.hold()
    let scan = Task { await model.rescan() }
    try await waitUntil { await discovery.isWaiting }
    try write("new\n", to: "other.txt")
    model.rescanAfterChange()
    await discovery.release()
    await scan.value
    XCTAssertEqual(model.repositories.first?.worktrees.first?.status.changes?.count, 2)
  }

  func testWorktreesThatWereCleanedUpDuringAScanAreGoneAfterIt() async throws {
    let done = root.appendingPathComponent("done").path
    try runGit(["worktree", "add", "-q", "-b", "done", done], at: URL(fileURLWithPath: app))
    let discovery = HeldDiscovery()
    let model = makeModel(discovery: discovery)
    await model.refresh()
    XCTAssertEqual(model.repositories.first?.worktrees.count, 2)
    model.cleanup.show(.entry(repository: app, branch: "done", worktreePath: path("done")))
    try await waitUntil { !model.cleanup.isPreparing && !model.cleanup.isCheckingMerges }
    await discovery.hold()
    let scan = Task { await model.rescan() }
    try await waitUntil { await discovery.isWaiting }
    model.cleanup.execute(ids: Set(model.cleanup.candidates.map(\.id)))
    try await waitUntil { !model.cleanup.isExecuting }
    XCTAssertEqual(model.cleanup.results.map(\.succeeded), [true, true], "\(model.cleanup.results)")
    await discovery.release()
    await scan.value
    XCTAssertEqual(model.repositories.first?.worktrees.map(\.id), [work])
    await model.cancelActions()
  }

  // MARK: The window

  private func openFileStatus() async throws {
    window = HostedView(ContentView(model: model, preferences: preferences, tabs: tabs))
    try await window.press("worktree-\(work)")
    browser.section = .changes
  }

  func testStagesAndCommitsInTheWindow() async throws {
    try await openFileStatus()
    try await window.press("toggle-file-notes.txt")
    try await window.waitFor("toggle-staged-notes.txt")
    try await waitUntil { self.window.isSelected("staged-notes.txt") }
    XCTAssertEqual(window.text(of: "staged-count"), ["1 of 1 file staged"])
    XCTAssertEqual(try status(), ["A  notes.txt"])
    XCTAssertFalse(window.isEnabled("commit"), "It needs a message")
    editor[work].message = "Add notes"
    try await waitUntil { self.window.pressCommand("\r") }
    try await window.waitFor("Nothing to Commit")
    try await window.waitFor("Committed “Add notes”")
    XCTAssertEqual(try subjects(), ["Add notes", "Initial commit"])
    // The badges come from the scan.
    try await waitUntil { self.model.repositories.first?.worktrees.first?.status.aheadOfDefault == 1 }
    try await window.press("undo")
    try await window.waitFor("staged-notes.txt")
    try await waitUntil { self.editor[self.work].message == "Add notes" }
    try await window.press("unstage-all")
    try await window.waitFor("file-notes.txt")
    XCTAssertEqual(try status(), ["?? notes.txt"])
  }

  func testTheButtonsWaitForWhatTheyNeed() async throws {
    let at = URL(fileURLWithPath: work)
    try runGit(["remote", "add", "origin", root.path], at: at)
    try runGit(["update-ref", "refs/remotes/origin/work", "HEAD"], at: at)
    try runGit(["branch", "--set-upstream-to=origin/work"], at: at)
    await model.rescan()
    try await openFileStatus()
    let isIdle = { [self] in !editor[work].isWorking && editor[work].failure == nil }
    editor[work].message = "Nothing is staged"
    await window.settle()
    try await window.press("commit")
    XCTAssertTrue(isIdle())
    await perform(.stage([try file("notes.txt")]))
    try await waitUntil { self.window.isEnabled("commit") }
    editor[work].message = " "
    // It has no message.
    try await waitUntil { !self.window.isEnabled("commit") }
    try await window.press("commit")
    XCTAssertTrue(isIdle())
    try await window.press("amend")
    XCTAssertFalse(editor[work].isAmending, "The last commit is on the remote")
  }

  func testAFileStaysSelectedWhenItChangesSides() async throws {
    try write("before\n", to: "a.txt")
    try await openFileStatus()
    try await window.press("toggle-file-a.txt")
    try await window.waitFor("staged-a.txt")
    try await waitUntil { !self.editor[self.work].isWorking }
    try await window.press("file-notes.txt")
    try await window.press("toggle-file-notes.txt")
    try await waitUntil { self.window.isSelected("staged-notes.txt") }
    try await waitUntil { !self.editor[self.work].isWorking }
    let lock = String(
      decoding: try fixtureGit(["rev-parse", "--path-format=absolute", "--git-path", "index.lock"], at: URL(fileURLWithPath: work)),
      as: UTF8.self
    ).trimmingCharacters(in: .newlines)
    try Data().write(to: URL(fileURLWithPath: lock))
    try await window.press("toggle-staged-notes.txt")
    try await window.waitFor("edit-failure")
    XCTAssertTrue(window.isSelected("staged-notes.txt"), "It is still there")
  }

  func testLinesArePickedAndFilesDiscardedWithTheKeyboard() async throws {
    try write("one\ntwo\nthree\n", to: "notes.txt")
    try await openFileStatus()
    try await window.moveKeyboard(to: "line-0-0")
    window.press(.downArrow)
    window.press(.downArrow)
    await window.settle()
    window.type(" ")
    try await window.press("Stage 2 Lines")
    try await window.waitFor("staged-notes.txt")
    XCTAssertEqual(String(decoding: try fixtureGit(["show", ":notes.txt"], at: URL(fileURLWithPath: work)), as: UTF8.self), "one\nthree\n")
    try await waitUntil { !self.editor[self.work].isWorking }
    try await window.moveKeyboard(to: "staged-notes.txt")
    window.press(.delete)
    await window.settle()
    XCTAssertEqual(text("notes.txt"), "one\ntwo\nthree\n", "What is staged is unstaged first")
    try await window.moveKeyboard(to: "file-notes.txt")
    window.press(.delete)
    try await window.waitFor("Discarded notes.txt")
    XCTAssertEqual(text("notes.txt"), "one\nthree\n")
  }

  func testTheFileThatTakesThePlaceOfADiscardedOneStays() async throws {
    try write("another\n", to: "other.txt")
    try await openFileStatus()
    try await window.moveKeyboard(to: "file-notes.txt")
    window.press(.delete)
    try await window.waitFor("Discarded notes.txt")
    try await waitUntil { self.window.isSelected("file-other.txt") && !self.editor[self.work].isWorking }
    window.press(.delete)
    await window.settle()
    XCTAssertFalse(editor[work].isWorking)
    XCTAssertEqual(text("other.txt"), "another\n")
    try await window.moveKeyboard(to: "file-other.txt")
    window.press(.delete)
    try await window.waitFor("Discarded other.txt")
  }

  func testNothingIsCommittedBehindTheSearch() async throws {
    try await openFileStatus()
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "Mine"
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("window-search-open")
    try await waitUntil { !self.window.isEnabled("commit") }
    _ = window.pressCommand("\r")
    await window.settle()
    XCTAssertFalse(editor[work].isWorking)
    XCTAssertEqual(try subjects(), ["Initial commit"])
  }

  func testTheKeyboardPassesOverLinesThatDidNotChange() async throws {
    try write("1\n2\n3\n", to: "notes.txt")
    try runGit(["add", "notes.txt"], at: URL(fileURLWithPath: work))
    try runGit(["commit", "-q", "-m", "Numbers"], at: URL(fileURLWithPath: work))
    try write("one\n2\nthree\n", to: "notes.txt")
    try await openFileStatus()
    try await window.moveKeyboard(to: "line-0-1")
    window.press(.downArrow)
    await window.settle()
    window.type(" ")
    try await window.press("Stage 2 Lines")
    try await window.waitFor("staged-notes.txt")
    XCTAssertEqual(String(decoding: try fixtureGit(["show", ":notes.txt"], at: URL(fileURLWithPath: work)), as: UTF8.self), "one\n1\n2\n")
  }

  func testTheEditMenuForgetsACheckoutThatIsNoLongerShown() async throws {
    try await openFileStatus()
    await perform(.stage([try file("notes.txt")]))
    try await waitUntil { self.window.panel.undoManager?.canUndo == true }
    browser.section = .history
    await window.settle()
    XCTAssertEqual(window.panel.undoManager?.canUndo, true, "It is the same checkout")
    tabs.selection = .activity
    try await waitUntil { self.window.panel.undoManager?.canUndo == false }
  }

  func testStagesAndDiscardsLinesInTheWindow() async throws {
    try await openFileStatus()
    try await window.press("file-notes.txt")
    try await window.press("line-0-1")
    try await window.waitFor("Discard 1 Line")
    try await window.press("Stage 1 Line")
    try await window.waitFor("staged-notes.txt")
    XCTAssertEqual(try status(), ["AM notes.txt"])
    XCTAssertEqual(window.text(of: "staged-count"), ["1 of 1 file staged, 1 only in part"])
    // What is left of the difference starts without picked lines.
    try await window.waitFor("Stage Hunk")
    try await window.press("staged-notes.txt")
    try await window.waitFor("Unstage Hunk")
    XCTAssertNil(window.element("discard-hunk-0"), "What is staged is unstaged first")
    try await window.press("file-notes.txt")
    try await window.press("discard-hunk-0")
    try await window.waitFor("Discarded 1 line in notes.txt")
    XCTAssertEqual(text("notes.txt"), "two\n")
  }

  func testAFileWithoutLinesHasButtonsOfItsOwn() async throws {
    try Data([0, 1, 2]).write(to: URL(fileURLWithPath: work + "/notes.txt"))
    try await openFileStatus()
    try await window.press("stage-file")
    try await window.waitFor("staged-notes.txt")
    try await waitUntil { self.window.element("stage-file") != nil && self.window.element("discard-file") == nil }
    try await window.press("stage-file")
    try await window.waitFor("file-notes.txt")
    try await window.press("discard-file")
    try await window.waitFor("Nothing to Commit")
    try await window.press("undo")
    try await window.waitFor("file-notes.txt")
  }

  func testTheMenuOfAFileAndTheSpaceBar() async throws {
    try await openFileStatus()
    try await window.moveKeyboard(to: "file-notes.txt")
    window.type(" ")
    try await window.waitFor("staged-notes.txt")
    try await waitUntil { !self.editor[self.work].isWorking }
    try await window.choose("Unstage", from: "staged-notes.txt")
    try await window.choose("Discard New File", from: "file-notes.txt")
    try await window.waitFor("Discarded notes.txt")
    XCTAssertNil(text("notes.txt"))
  }

  func testAConflictIsNotStagedByAccident() async throws {
    let at = URL(fileURLWithPath: work)
    for (branch, text) in [("work", "mine\n"), ("side", "theirs\n")] {
      try runGit(["checkout", "-q", "-B", branch, "main"], at: at)
      try write(text, to: "README.md")
      try runGit(["commit", "-q", "-am", branch], at: at)
    }
    XCTAssertThrowsError(try runGit(["merge", "work"], at: at))
    await model.rescan()
    try await openFileStatus()
    try await window.moveKeyboard(to: "file-README.md")
    try await window.waitFor("theirs-0")
    XCTAssertNil(window.element("toggle-file-README.md"))
    window.type(" ")
    await window.settle()
    try await window.press("stage-all")
    try await window.waitFor("staged-notes.txt")
    XCTAssertEqual(try status(), ["UU README.md", "A  notes.txt"])
  }

  func testAFailureIsShownUntilItIsDismissedAndTheLastCommitCanBeAmended() async throws {
    try await openFileStatus()
    XCTAssertFalse(window.isEnabled("amend"), "It is on main as well")
    try write("own\n", to: "README.md")
    try runGit(["commit", "-q", "-am", "Own commit"], at: URL(fileURLWithPath: work))
    await model.rescan()
    try await waitUntil { self.window.isEnabled("amend") }
    editor[work].message = "Empty"
    await commit()
    try await window.waitFor("edit-failure")
    try await window.press("dismiss-failure")
    try await waitUntil { self.window.element("edit-failure") == nil }
    editor[work].message = ""
    try await window.press("amend")
    try await waitUntil { self.editor[self.work].message == "Own commit" }
    editor[work].message = "First"
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("commit")
    try await window.waitFor("Changed the last commit")
    XCTAssertEqual(try subjects(), ["First", "Initial commit"])
  }

  func testTheMessageOfTheLastCommitCanBeAmendedWithoutAChange() async throws {
    await perform(.discard([try file("notes.txt")]))
    await model.rescan()
    try await openFileStatus()
    try await window.waitFor("Nothing to Commit")
    XCTAssertNil(window.element("commit"), "The last commit is on main as well")
    try write("own\n", to: "README.md")
    try runGit(["commit", "-q", "-am", "Own commit"], at: URL(fileURLWithPath: work))
    await model.rescan()
    try await window.press("amend")
    try await waitUntil { self.editor[self.work].message == "Own commit" }
    editor[work].message = "Better"
    try await waitUntil { self.window.isEnabled("commit") }
    try await window.press("commit")
    try await window.waitFor("Changed the last commit")
    XCTAssertEqual(try subjects(), ["Better", "Initial commit"])
  }

  func testARebaseGoesOnWithACommandAndNotWithACommit() {
    let status = CheckoutStatus(path: "/a", branch: "a", head: "h")
    for (kind, canCommit) in [(UnfinishedMerge.Kind.rebase, false), (.merge, true), (.squash, true)] {
      let contents = ChangesBrowser.Contents(
        files: [.init(path: "a", kind: .modified, isStaged: true)], unfinished: .init(kind: kind, source: nil, message: ""))
      XCTAssertEqual(contents.canCommit(in: status), canCommit, "\(kind)")
    }
  }

  func testACommitOfAnUpstreamThatIsGoneCanBeAmended() {
    let canAmend = { (upstream: CheckoutStatus.Upstream?, ahead: Int?) in
      CheckoutStatus(path: "/a", branch: "side", head: "1", upstream: upstream, aheadOfDefault: ahead).canAmend
    }
    XCTAssertTrue(canAmend(.init(name: "origin/side", isGone: true), nil))
    XCTAssertTrue(canAmend(.init(name: "origin/side", ahead: 1), nil))
    XCTAssertFalse(canAmend(.init(name: "origin/side"), nil))
    XCTAssertTrue(canAmend(nil, 1))
    XCTAssertFalse(canAmend(nil, 0))
    let explanation = { (head: String) in CheckoutStatus(path: "/a", branch: "side", head: head, aheadOfDefault: 0).amendExplanation }
    XCTAssertEqual(explanation("000"), "There is no commit yet")
    XCTAssertTrue(explanation("1").hasPrefix("A remote or the default branch has"))
  }

  func testSaysWhyACommitCannotBeUndoneWhenNothingIsLeftToCommit() async throws {
    await perform(.stage([try file("notes.txt")]))
    editor[work].message = "Add notes"
    await commit()
    try runGit(["update-ref", "refs/remotes/origin/work", "HEAD"], at: URL(fileURLWithPath: work))
    try await openFileStatus()
    try await window.waitFor("Nothing to Commit")
    try await window.press("undo")
    try await window.waitFor("The commit is on a remote already, so others can have it.")
  }

  func testUncommittedChangesAreStagedAndDiscardedInTheHistoryOfAnotherCheckout() async throws {
    window = HostedView(ContentView(model: model, preferences: preferences, tabs: tabs))
    try await window.press(row("app"))
    try await window.press("history-uncommitted:\(work)")
    try await window.press("toggle-file-notes.txt")
    try await window.waitFor("toggle-staged-notes.txt")
    XCTAssertEqual(try status(), ["A  notes.txt"])
    XCTAssertNil(window.element("commit-message"), "That is in File Status")
    try await window.press("stage-hunk-0")
    try await waitUntil { (try? self.status()) == ["?? notes.txt"] }
    try await waitUntil { self.window.isEnabled("discard-hunk-0") }
    try await window.press("discard-hunk-0")
    try await window.waitFor("Discarded 2 lines in notes.txt")
    try await window.press("undo")
    try await waitUntil { (try? self.status()) == ["?? notes.txt"] }
    XCTAssertEqual(model.repositories.first { $0.path == app }?.main?.id, browser.subject?.place, "The main checkout stays picked")
  }

  func testTheEditMenuUndoesWhatWasDoneLastInWhatIsShown() async throws {
    let (inner, library) = (UUID(), path("library"))
    editor.show(app, of: model.workspaces, in: viewer, undoManager: undoManager)
    editor.show(work, of: model.workspaces, in: inner, undoManager: undoManager)
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: app + "/new.txt"))
    await editor.perform(.stage([.init(path: "notes.txt", kind: .untracked)]), in: work, of: model.workspaces)?.value
    await editor.perform(.discard([.init(path: "new.txt", kind: .untracked)]), in: app, of: model.workspaces)?.value
    XCTAssertEqual(undoManager.undoActionName, "Discard", "It is the newer one, whichever appeared last")
    try Data("new\n".utf8).write(to: URL(fileURLWithPath: library + "/new.txt"))
    await editor.perform(.stage([.init(path: "new.txt", kind: .untracked)]), in: library, of: model.workspaces)?.value
    XCTAssertEqual(undoManager.undoActionName, "Discard", "Nobody sees the other repository")
    editor.close(viewer)
    try await waitUntil { self.undoManager.undoActionName == "Stage" }
    editor.show(app, of: model.workspaces, in: viewer, undoManager: undoManager)
    XCTAssertEqual(undoManager.undoActionName, "Discard")
    try await waitUntil { self.undoManager.groupingLevel == 0 }
    for id in [viewer, inner] { editor.close(id) }
    XCTAssertFalse(undoManager.canUndo)
  }

  func testWhatIsLookedForInFileStatusIsFoundInTheHistory() async throws {
    try await openFileStatus()
    try await window.waitFor("toggle-file-notes.txt")
    let prompt = "Message, author, path or contents"
    window.panel.makeFirstResponder(try window.field(prompt))
    window.type("in")
    try await waitUntil { self.browser.section == .history && self.browser.searchedText == "in" }
    window.type("i")
    try await waitUntil { self.browser.searchedText == "ini" }
    try await window.waitFor("Initial commit")
    try await waitUntil { self.window.element("commit-message") == nil }
    browser.section = .changes
    try await window.waitFor("toggle-file-notes.txt")
    // What is shown here isn’t searched.
    try await waitUntil { (try? self.window.field(prompt).stringValue) == "" }
    XCTAssertEqual(browser.searchedText, "ini", "It is there again in the history")
  }
}

final class LineSelectionTests: XCTestCase {
  private let lines: [FileDifference.Line] = "-+ ++- ".map { .init(kind: $0 == "+" ? .added : $0 == "-" ? .removed : .context, text: "") }

  private func picked(_ clicks: (Int, LineSelection.Extent)..., in hunk: Int = 0) -> Set<Int> {
    var selection = LineSelection()
    for (index, extent) in clicks { selection.pick(index, in: hunk, of: lines, extent) }
    return selection.lines(in: hunk)
  }

  func testClicksPickChangedLinesOnly() {
    XCTAssertEqual(picked((1, .only)), [1])
    XCTAssertEqual(picked((1, .only), (3, .only)), [3])
    XCTAssertEqual(picked((1, .only), (1, .only)), [], "A second click takes it back")
    XCTAssertEqual(picked((2, .only)), [])
    XCTAssertEqual(picked((1, .only), (2, .only)), [], "A click beside them lets go of all")
    XCTAssertEqual(picked((1, .only), (2, .also)), [1])
    XCTAssertEqual(picked((1, .also), (4, .also)), [1, 4])
    XCTAssertEqual(picked((1, .also), (4, .also), (1, .also)), [4])
    XCTAssertEqual(picked((9, .only)), [])
  }

  func testARangeRunsFromTheLastLineThatWasClicked() {
    XCTAssertEqual(picked((1, .only), (4, .through)), [1, 3, 4])
    XCTAssertEqual(picked((4, .only), (0, .through)), [0, 1, 3, 4])
    XCTAssertEqual(picked((4, .only), (0, .through), (5, .through)), [4, 5])
    XCTAssertEqual(picked((3, .through)), [3])
    XCTAssertEqual(picked((3, .through), (5, .through)), [3, 4, 5])
  }

  func testLinesArePickedInOneHunkAtATime() {
    var selection = LineSelection()
    selection.pick(1, in: 0, of: lines, .only)
    selection.pick(4, in: 1, of: lines, .through)
    XCTAssertEqual(selection.lines(in: 0), [])
    XCTAssertEqual(selection.lines(in: 1), [4])
  }
}
