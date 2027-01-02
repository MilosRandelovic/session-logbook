import Foundation
import LogbookCore
import Observation

/// Carries out what the user does to each checkout, and keeps what was begun there and what can be undone. The tabs share it, so a message
/// that was begun in one is there in another.
@MainActor @Observable final class CheckoutEditor {
  struct Step: Identifiable, Equatable {
    let id: Int
    let action: CheckoutAction
    let change: UndoableChange
  }

  struct Announcement: Equatable {
    let text: String
    /// Nil for something that can’t be undone.
    let step: Step.ID?
    var tagOnlyHere: TagOnlyHere?
  }

  /// A tag that a push has left here, which is easily forgotten.
  struct TagOnlyHere: Equatable {
    let tag: Tag.Reference
    let remote: String
    /// How many more there are.
    let others: Int
  }

  enum MergeRequest: Equatable {
    case defaultBranch
    /// The form starts with the branch that is most likely meant, and the user can pick another.
    case anyBranch
    case branch(Branch.Reference)
  }

  struct Confirmation: Equatable {
    let action: CheckoutAction
    let question: CheckoutAction.Question
  }

  enum Work: Equatable {
    case action(CheckoutAction)
    case undo
  }

  struct Suggestion: Equatable {
    enum Reason {
      case amending
      /// A merge, or something like it, waits to be committed.
      case unfinished
    }

    let text: String
    let reason: Reason
  }

  /// What is going on in one checkout.
  struct Checkout: Equatable {
    var message = ""
    /// What the user is asked about merging.
    var merge: MergeRequest?
    /// What the user has to confirm first.
    var confirmation: Confirmation?
    /// The last commit, when the next one is to replace it.
    fileprivate(set) var amended: String?
    /// The message that Logbook put there, which goes again with its reason unless the user made it their own.
    fileprivate var suggestion: Suggestion?
    /// Nil while nothing is being done.
    fileprivate(set) var work: Work?
    fileprivate(set) var steps: [Step] = []
    fileprivate(set) var failure: String?
    /// The last thing that was done, when it can’t be seen in the lists.
    fileprivate(set) var announcement: Announcement?
    /// Grows with each change, so that what shows the checkout reads it again.
    fileprivate(set) var revision = 0

    var isWorking: Bool { work != nil }
    var isAmending: Bool { amended != nil }
    var hasMessage: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isMessageOpen: Bool { !hasMessage || message == suggestion?.text }

    /// A commit message to start from. It never replaces one that the user has begun.
    fileprivate mutating func suggest(_ text: String, for reason: Suggestion.Reason) {
      guard isMessageOpen, !text.isEmpty else { return }
      (message, suggestion) = (text, Suggestion(text: text, reason: reason))
    }

    /// It is committed. The user can have begun the next one meanwhile, because a hook can take long.
    fileprivate mutating func clear(_ text: String) {
      if message == text { message = "" }
      suggestion = nil
    }

    fileprivate mutating func withdrawSuggestion(for reason: Suggestion.Reason) {
      guard let suggestion, suggestion.reason == reason else { return }
      if message == suggestion.text { message = "" }
      self.suggestion = nil
    }

    /// The user wrote this one, for a commit that is undone now.
    fileprivate mutating func bringBack(_ text: String) {
      if isMessageOpen { message = text }
      suggestion = nil
    }

    fileprivate mutating func stopAmending() {
      guard isAmending else { return }
      amended = nil
      withdrawSuggestion(for: .amending)
    }
  }

  /// What can be done in many checkouts at once, because it takes nothing away from any of them.
  enum SharedAction {
    case fetch, pull

    var checkoutAction: CheckoutAction {
      switch self {
      case .fetch: .fetch
      case .pull: .pull
      }
    }
  }

  /// The same action in several checkouts of a workspace.
  struct Round: Equatable {
    /// What it does in one repository, one checkout after another. Git refuses when two of them get the same branch of a remote at once.
    struct Turn: Equatable {
      let checkouts: [String]
      /// All that the repository has. The user can have begun something in any of them.
      let repository: [String]
    }

    let action: SharedAction
    let count: Int
    fileprivate var waiting: [Turn]
    /// Where it didn’t work. Each of them says why.
    fileprivate(set) var failed: [String] = []
    fileprivate(set) var isOver = false
  }

  private var checkouts: [String: Checkout] = [:]
  /// By the workspace.
  private(set) var rounds: [String: Round] = [:]
  private let runtime: LogbookRuntime
  private let reader: RepositoryReader
  private let writer: RepositoryWriter
  @ObservationIgnored private var nextStep = 0
  /// What is being done in each checkout.
  @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
  /// Each view that shows a checkout. One can be inside another, or appear before the last one is gone.
  @ObservationIgnored private var viewers: [(id: UUID, path: String, workspaces: [WorkspaceRoot])] = []
  @ObservationIgnored private weak var undoManager: UndoManager?
  @ObservationIgnored private var registeredStep: Step.ID?
  /// Called after a change that the rest of the window shows as well.
  @ObservationIgnored var changed: @MainActor () -> Void = {}

  init(runtime: LogbookRuntime, reader: RepositoryReader, writer: RepositoryWriter) {
    self.runtime = runtime
    self.reader = reader
    self.writer = writer
  }

  subscript(path: String) -> Checkout {
    get { checkouts[path] ?? Checkout() }
    set { checkouts[path] = newValue }
  }

  /// Commits what is staged with the message that was written. `branch` is the one that the user sees.
  @discardableResult func commit(on branch: String?, protection: BranchProtection?, in path: String, of workspaces: [WorkspaceRoot])
    -> Task<Void, Never>?
  { request(.commit(self[path].message, amending: self[path].amended, on: branch), protection: protection, in: path, of: workspaces) }

  /// Does it, unless it is something to ask about first. `protection` is the one of the branch that is checked out.
  @discardableResult func request(_ action: CheckoutAction, protection: BranchProtection?, in path: String, of workspaces: [WorkspaceRoot])
    -> Task<Void, Never>?
  {
    guard let question = action.question(about: protection) else { return perform(action, in: path, of: workspaces) }
    self[path].confirmation = Confirmation(action: action, question: question)
    return nil
  }

  /// Does what the user was asked about. Something else can have begun there in the meantime, and then it says that this wasn’t done.
  @discardableResult func confirm(_ confirmation: Confirmation, in path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    self[path].confirmation = nil
    let task = perform(confirmation.action, in: path, of: workspaces)
    if task == nil {
      self[path].failure = "\(confirmation.action.name) wasn’t done, because something else was going on in this checkout. Try it again."
    }
    return task
  }

  /// Does one thing at a time in a checkout. It goes on when the window closes, because half a commit is of no use. `succeeded` is called with
  /// what it has led to.
  @discardableResult func perform(
    _ action: CheckoutAction, in path: String, of workspaces: [WorkspaceRoot],
    succeeded: @escaping @MainActor (_ outcome: CheckoutAction.Outcome) -> Void = { _ in }
  ) -> Task<Void, Never>? {
    var next: CheckoutAction?
    return work(.action(action), in: path) { [writer] in
      try action.carryOut(with: writer, at: path, in: workspaces)
    } then: { outcome in
      next = outcome.next
      if outcome.endsSteps { self[path].steps.removeAll { !$0.change.isApartFromCommits } }
      // Others can have it from now on.
      if case .pushTag(let tag, _) = action { self[path].steps.removeAll { $0.change.createdTag == tag } }
      let step = outcome.change.map { Step(id: self.nextStep, action: action, change: $0) }
      if let step {
        self.nextStep += 1
        self[path].steps.append(step)
      }
      self.registerLastStep()
      if case .commit(let message, _, _) = action { self[path].clear(message) }
      if action.movesBranch { self[path].stopAmending() }
      if case .cancel = action { self[path].withdrawSuggestion(for: .unfinished) }
      if let message = outcome.message { self[path].suggest(message, for: .unfinished) }
      self[path].announcement = outcome.text.map { .init(text: $0, step: step?.id, tagOnlyHere: outcome.tagOnlyHere) }
      if let merge = outcome.merge { self[path].merge = merge }
      if action.changesCounts { self.changed() }
      succeeded(outcome)
    } finally: {
      if let next { self.perform(next, in: path, of: workspaces) }
    }
  }

  /// Does the same in several checkouts, a few at a time, because a server only takes a few connections at once. What needs an answer is left to
  /// the user.
  @discardableResult func perform(_ action: SharedAction, in turns: [Round.Turn], of workspace: WorkspaceRoot, workspaces: [WorkspaceRoot])
    -> Task<Void, Never>?
  {
    let id = workspace.id
    guard !turns.isEmpty, rounds[id].map(\.isOver) ?? true else { return nil }
    rounds[id] = Round(action: action, count: turns.map(\.checkouts.count).reduce(0, +), waiting: turns.reversed())
    return Task {
      await withTaskGroup(of: Void.self) { group in for _ in 0..<4 { group.addTask { await self.continueRound(in: id, of: workspaces) } } }
      self.rounds[id]?.isOver = true
      if self.rounds[id]?.failed.isEmpty == true { self.rounds[id] = nil }
    }
  }

  private func continueRound(in workspace: String, of workspaces: [WorkspaceRoot]) async {
    while let turn = rounds[workspace]?.waiting.popLast(), let action = rounds[workspace]?.action.checkoutAction {
      for path in turn.checkouts {
        while let task = turn.repository.lazy.compactMap({ self.tasks[$0] }).first { await task.value }
        await perform(action, in: path, of: workspaces) { outcome in
          // Nobody is looking at most of them.
          self[path].announcement = nil
          guard outcome.merge != nil else { return }
          self[path].merge = nil
          self[path].failure = "Both sides have new commits. Choose \(action.name) to see how they can be merged."
        }?.value
        if self[path].failure != nil { rounds[workspace]?.failed.append(path) }
      }
    }
  }

  func dismissRound(in workspace: WorkspaceRoot) { if rounds[workspace.id]?.isOver == true { rounds[workspace.id] = nil } }

  @discardableResult func clone(_ address: String, to path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    perform(.clone(address), in: path, of: workspaces)
  }

  /// A clone can take long, and leaves nothing behind when it is stopped. Everything else goes on.
  func cancelClone(to path: String) { if case .action(.clone) = self[path].work { tasks[path]?.cancel() } }

  /// Takes back what was done last. It stays there to try again when that fails.
  @discardableResult func undo(in path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    guard let step = self[path].steps.last else { return nil }
    return work(.undo, in: path) { [writer] in
      try writer.undo(step.change, at: path, in: workspaces)
    } then: {
      self[path].steps.removeAll { $0.id == step.id }
      self[path].announcement = nil
      if step.action.movesBranch { self[path].stopAmending() }
      switch step.action {
      case .commit(let message, _, _): self[path].bringBack(message)
      case .merge: self[path].withdrawSuggestion(for: .unfinished)
      default: break
      }
      self.changed()
    } finally: {
      self.registerLastStep()
    }
  }

  /// Has the next commit take the place of the last one, whose message is then there to edit. `commit` is the one that the user sees. Somebody
  /// can have added another since, which the user has to see first, unless it is their own from here.
  @discardableResult func amend(_ commit: String, in path: String, of workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    self[path].amended = commit
    return Task { [reader] in
      let last = await Result(catching: {
        try await ownedBackgroundTask(priority: .userInitiated) { try reader.lastCommit(at: path, in: workspaces) }
      })
      guard self[path].amended == commit else { return }
      do {
        guard let last = try last.get(), last.id == commit || self[path].steps.contains(where: { $0.change.createdCommit == last.id })
        else { throw LogbookError.notLastCommit }
        self[path].amended = last.id
        self[path].suggest(last.message, for: .amending)
      } catch {
        self[path].stopAmending()
        self[path].failure = error.localizedDescription
        changed()
      }
    }
  }

  func stopAmending(in path: String) { self[path].stopAmending() }

  /// Suggests the message that Git prepared for an unfinished merge, cherry-pick or revert, or takes it away once that is finished.
  func suggest(_ unfinished: UnfinishedMerge?, in path: String) {
    if let unfinished { self[path].suggest(unfinished.message, for: .unfinished) } else { self[path].withdrawSuggestion(for: .unfinished) }
  }

  func dismissFailure(in path: String) { self[path].failure = nil }

  /// Takes it away again once it was there for a while. ⌘Z still undoes what it says.
  func dismissLater(_ announcement: Announcement, in path: String) async {
    guard (try? await runtime.sleep(.seconds(12))) != nil, !Task.isCancelled else { return }
    if self[path].announcement == announcement { self[path].announcement = nil }
  }

  /// Has the Edit menu undo what was done last in the checkouts that are shown, and in no other.
  func show(_ path: String, of workspaces: [WorkspaceRoot], in viewer: UUID, undoManager: UndoManager?) {
    if self.undoManager !== undoManager {
      self.undoManager?.removeAllActions(withTarget: self)
      (self.undoManager, registeredStep) = (undoManager, nil)
    }
    viewers.removeAll { $0.id == viewer }
    viewers.append((viewer, path, workspaces))
    registerLastStep()
  }

  /// The view is gone.
  func close(_ viewer: UUID) {
    viewers.removeAll { $0.id == viewer }
    guard lastShown?.step.id != registeredStep else { return }
    undoManager?.removeAllActions(withTarget: self)
    registeredStep = nil
    // Another checkout can close in the same turn of the run loop. An undo that is registered and removed in one turn leaves an Undo command
    // behind that does nothing.
    Task { registerLastStep() }
  }

  private var lastShown: (path: String, workspaces: [WorkspaceRoot], step: Step)? {
    viewers.compactMap { viewer in self[viewer.path].steps.last.map { (viewer.path, viewer.workspaces, $0) } }.max { $0.2.id < $1.2.id }
  }

  /// The Edit menu only ever has the last step, and gets the one before it once that is undone. It would take several that it gets at once for
  /// a single one, and forget a step that couldn’t be undone. One that is there already keeps its place among what was typed since.
  private func registerLastStep() {
    guard let undoManager, lastShown?.step.id != registeredStep else { return }
    undoManager.removeAllActions(withTarget: self)
    registeredStep = lastShown?.step.id
    guard let (path, workspaces, step) = lastShown else { return }
    undoManager.registerUndo(withTarget: self) { editor in
      MainActor.assumeIsolated {
        editor.registeredStep = nil
        // It can’t register anything before this is over, except as something to redo.
        Task { if editor.undo(in: path, of: workspaces) == nil { editor.registerLastStep() } }
      }
    }
    undoManager.setActionName(step.action.name)
  }

  private func work<Value: Sendable>(
    _ work: Work, in path: String, _ body: @escaping @Sendable () throws -> Value,
    then finish: @escaping @MainActor (_ value: Value) -> Void, finally: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never>? {
    guard !self[path].isWorking else { return nil }
    self[path].work = work
    self[path].failure = nil
    let task = Task {
      do { finish(try await ownedBackgroundTask(priority: .userInitiated, body)) } catch is CancellationError {} catch {
        self[path].failure = error.localizedDescription
      }
      (self[path].work, tasks[path]) = (nil, nil)
      self[path].revision += 1
      finally()
    }
    tasks[path] = task
    return task
  }
}
