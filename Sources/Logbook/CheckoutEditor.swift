import Foundation
import LogbookCore
import Observation

/// What the user does to the files of each checkout: staging, discarding, committing, and taking that back. The tabs share it, so a message
/// that was begun in one is there in another.
@MainActor @Observable final class CheckoutEditor {
  enum Action: Equatable, Sendable {
    case stage([ChangedFile])
    case unstage([ChangedFile])
    case discard([ChangedFile])
    /// Stages some lines of a hunk, or unstages them when the file is a staged one.
    case moveLines(Set<Int>, of: FileDifference.Hunk, in: ChangedFile)
    case discardLines(Set<Int>, of: FileDifference.Hunk, in: ChangedFile)
    case commit
  }

  struct Step: Identifiable, Equatable {
    let id: Int
    /// As the Edit menu calls it.
    let name: String
    let change: UndoableChange
    /// That of a commit, which is there to edit again when the commit is undone.
    let message: String?
  }

  struct Announcement: Equatable {
    let text: String
    /// Nil for something that can’t be undone.
    let step: Step.ID?
  }

  /// What is going on in one checkout.
  struct Checkout: Equatable {
    var message = ""
    fileprivate(set) var isAmending = false
    fileprivate(set) var isWorking = false
    fileprivate(set) var steps: [Step] = []
    fileprivate(set) var failure: String?
    /// The last thing that was done, when it can’t be seen in the lists.
    fileprivate(set) var announcement: Announcement?
    /// Grows with each change, so that what shows the checkout reads it again.
    fileprivate(set) var revision = 0

    var hasMessage: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  private var checkouts: [String: Checkout] = [:]
  private let reader: RepositoryReader
  private let writer: RepositoryWriter
  @ObservationIgnored private var nextStep = 0
  @ObservationIgnored private var shown: (path: String, workspaces: [WorkspaceRoot])?
  @ObservationIgnored private weak var undoManager: UndoManager?
  /// Called after a change that the rest of the window shows as well.
  @ObservationIgnored var changed: @MainActor () -> Void = {}

  init(reader: RepositoryReader, writer: RepositoryWriter) {
    self.reader = reader
    self.writer = writer
  }

  subscript(path: String) -> Checkout {
    get { checkouts[path] ?? Checkout() }
    set { checkouts[path] = newValue }
  }

  /// Does one thing at a time in a checkout. It goes on when the window closes, because half a commit is of no use.
  @discardableResult func perform(_ action: Action, in path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    let (message, isAmending) = (self[path].message, self[path].isAmending)
    return work(in: path) { [writer] in
      switch action {
      case .stage(let files): try writer.stage(files, at: path, in: workspaces)
      case .unstage(let files): try writer.unstage(files, at: path, in: workspaces)
      case .discard(let files): try writer.discard(files, at: path, in: workspaces)
      case .moveLines(let lines, let hunk, let file): try writer.moveLines(lines, of: hunk, in: file, at: path, in: workspaces)
      case .discardLines(let lines, let hunk, let file): try writer.discardLines(lines, of: hunk, in: file, at: path, in: workspaces)
      case .commit: try writer.commit(message, amending: isAmending, at: path, in: workspaces)
      }
    } then: { change in
      let step = change.map { Step(id: self.nextStep, name: action.name, change: $0, message: action == .commit ? message : nil) }
      self.nextStep += 1
      if let step {
        self[path].steps.append(step)
        self.register(step, in: path)
      } else {
        // Nothing before a merge can be undone after it.
        self.forgetSteps(in: path)
      }
      if action == .commit { (self[path].message, self[path].isAmending) = ("", false) }
      self[path].announcement = action.announcement(message: message, isAmending: isAmending).map { .init(text: $0, step: step?.id) }
      if action.changesCounts { self.changed() }
    }
  }

  /// Takes back what was done last. It stays there to try again when that fails.
  @discardableResult func undo(in path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    guard let step = self[path].steps.last else { return nil }
    return work(in: path) { [writer] in
      try writer.undo(step.change, at: path, in: workspaces)
    } then: {
      self[path].steps.removeAll { $0.id == step.id }
      self[path].announcement = nil
      if let message = step.message, !self[path].hasMessage { self[path].message = message }
      self.changed()
    }
  }

  /// Has the next commit take the place of the last one, whose message is then there to edit.
  @discardableResult func amend(_ isAmending: Bool, last commit: String, in path: String, of workspaces: [WorkspaceRoot]) -> Task<
    Void, Never
  >? {
    self[path].isAmending = isAmending
    guard isAmending, !self[path].hasMessage else { return nil }
    return Task { [reader] in
      let details = try? await ownedBackgroundTask(priority: .userInitiated) { try reader.details(of: commit, at: path, in: workspaces) }
      if let details, self[path].isAmending, !self[path].hasMessage { self[path].message = details.message }
    }
  }

  func dismissFailure(in path: String) { self[path].failure = nil }

  func dismiss(_ announcement: Announcement, in path: String) {
    if self[path].announcement == announcement { self[path].announcement = nil }
  }

  /// Has the Edit menu undo what was done in the checkout that is shown, and in no other.
  func show(_ path: String?, of workspaces: [WorkspaceRoot], undoManager: UndoManager?) {
    self.undoManager?.removeAllActions(withTarget: self)
    self.undoManager = undoManager
    shown = path.map { ($0, workspaces) }
    if let path { for step in self[path].steps { register(step, in: path) } }
  }

  private func register(_ step: Step, in path: String) {
    guard let undoManager, shown?.path == path else { return }
    undoManager.registerUndo(withTarget: self) { editor in
      MainActor.assumeIsolated { if let shown = editor.shown { editor.undo(in: shown.path, of: shown.workspaces) } }
    }
    undoManager.setActionName(step.name)
  }

  private func forgetSteps(in path: String) {
    self[path].steps = []
    if shown?.path == path { undoManager?.removeAllActions(withTarget: self) }
  }

  private func work<Value: Sendable>(
    in path: String, _ body: @escaping @Sendable () throws -> Value, then finish: @escaping @MainActor (_ value: Value) -> Void
  ) -> Task<Void, Never>? {
    guard !self[path].isWorking else { return nil }
    self[path].isWorking = true
    self[path].failure = nil
    return Task {
      do { finish(try await ownedBackgroundTask(priority: .userInitiated, body)) } catch { self[path].failure = error.localizedDescription }
      self[path].isWorking = false
      self[path].revision += 1
    }
  }
}

private extension CheckoutEditor.Action {
  var name: String {
    switch self {
    case .stage: "Stage"
    case .unstage: "Unstage"
    case .moveLines(_, _, let file): file.isStaged ? "Unstage" : "Stage"
    case .discard, .discardLines: "Discard"
    case .commit: "Commit"
    }
  }

  /// Staging moves a file from one list to the other, which is no news to the rest of the window.
  var changesCounts: Bool {
    switch self {
    case .stage, .unstage, .moveLines: false
    case .discard, .discardLines, .commit: true
    }
  }

  func announcement(message: String, isAmending: Bool) -> String? {
    switch self {
    case .stage, .unstage, .moveLines: nil
    case .discard(let files): "Discarded " + (files.count == 1 ? files[0].name : files.count.counted("file"))
    case .discardLines(let lines, let hunk, let file):
      "Discarded \(lines.filter { hunk.lines.indices.contains($0) && hunk.lines[$0].kind != .context }.count.counted("line")) in \(file.name)"
    case .commit:
      isAmending ? "Changed the last commit" : "Committed “\(message.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")”"
    }
  }
}
