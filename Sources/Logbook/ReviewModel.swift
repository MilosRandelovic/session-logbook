import Foundation
import LogbookCore
import Observation

/// The reviews that are going on in all repositories, and what the user is writing.
@MainActor @Observable final class ReviewModel {
  /// A comment that is being written.
  enum Editor: Hashable {
    case new(ReviewSubject, ReviewComment.Position)
    case existing(ReviewComment.ID)
  }

  private(set) var snapshot = ReviewSnapshot()
  /// Claims of sessions that get messages.
  private(set) var reachable: Set<String> = []
  /// What is written in each open editor.
  private(set) var texts: [Editor: String] = [:] { didSet { if openEditors != Set(texts.keys) { openEditors = Set(texts.keys) } } }
  /// Separate from the texts, so that a list of lines isn’t built again with each letter.
  private(set) var openEditors: Set<Editor> = []
  /// The editor that was opened last, until it has the keyboard.
  @ObservationIgnored private var opened: Editor?
  /// The comment that was picked in the list, to be shown with its line.
  var pickedComment: ReviewComment.ID?
  private(set) var failure: String?
  private(set) var isSending = false
  /// Editors whose comment is on its way into the database.
  private(set) var saving: Set<Editor> = []
  /// The comment that is deleted once the user agrees.
  var deletion: ReviewComment?
  private let store: LogbookStore
  private let notify: @Sendable (_ message: SessionMessage) throws -> Void
  private struct Tick {
    let file: ViewedFile
    let isViewed: Bool
  }
  /// What was ticked and unticked and isn’t saved yet, in that order.
  @ObservationIgnored private var unsavedTicks: [Tick] = []
  @ObservationIgnored private(set) var savingTicks: Task<Void, Never>?
  @ObservationIgnored private var canonicalPaths: [String: String] = [:]

  /// `notify` is called with each message that is sent, for a session that doesn’t notice by itself.
  init(store: LogbookStore, notify: @escaping @Sendable (_ message: SessionMessage) throws -> Void) {
    self.store = store
    self.notify = notify
  }

  func refresh() async throws {
    let (snapshot, reachable) = try await ownedBackgroundTask { [store] in (try store.reviews(), try store.reachableWork()) }
    if self.snapshot != snapshot { self.snapshot = snapshot }
    if self.reachable != reachable { self.reachable = reachable }
  }

  // MARK: What there is

  /// Nil where no branch is checked out. Claims name a repository by its real path, which the configuration doesn’t have to.
  func subject(of place: RepositoryPlace, in repository: RepositoryEntry) -> ReviewSubject? {
    guard let branch = place.branchName else { return nil }
    let path = canonicalPaths[repository.path] ?? canonicalWorkspacePath(repository.path)
    canonicalPaths[repository.path] = path
    return ReviewSubject(repositoryPath: path, branch: branch)
  }

  func comments(on subject: ReviewSubject) -> [ReviewComment] { snapshot.comments.filter { $0.subject == subject } }

  /// Comments that are being written, which nobody gets until they are added.
  func unfinishedCount(on subject: ReviewSubject) -> Int {
    texts.count { editor, text in
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
      return switch editor {
      case .new(let other, _): other == subject
      case .existing(let id): snapshot.comments.contains { $0.id == id && $0.subject == subject && $0.text != text }
      }
    }
  }

  /// What sessions ask for and the user hasn’t finished, by their claim.
  var openRequests: [WorkItem.ID: ReviewRequest] {
    Dictionary(snapshot.requests.filter(\.isOpen).map { ($0.workID, $0) }, uniquingKeysWith: { $1 })
  }

  /// The newest request of one of these claims that the user hasn’t finished.
  func openRequest(of claims: [WorkItem]) -> ReviewRequest? {
    let ids = Set(claims.map(\.id))
    return snapshot.requests.last { $0.isOpen && ids.contains($0.workID) }
  }

  /// The harness of the session that asked for a review and still waits for it.
  func askingHarness(among claims: [WorkItem]) -> String? {
    openRequest(of: claims).flatMap { request in claims.first { $0.id == request.workID }?.harness }
  }

  /// The one that gets the comments: the session that asked for them, or else the one that works here.
  func recipient(among claims: [WorkItem], at date: Date) -> WorkItem? {
    let request = openRequest(of: claims)
    return claims.first { $0.id == request?.workID } ?? claims.first { $0.status == .active && !$0.isStale(at: date) } ?? claims.first
  }

  func isViewed(_ path: String, contents: String?, of subject: ReviewSubject) -> Bool {
    contents.map { snapshot.viewed.contains(.init(subject: subject, path: path, contents: $0)) } ?? false
  }

  // MARK: What the user does

  func setViewed(_ isViewed: Bool, _ path: String, contents: String?, of subject: ReviewSubject) {
    guard let contents else { return }
    let file = ViewedFile(subject: subject, path: path, contents: contents)
    // At once, because a checkbox that waits feels broken.
    if isViewed { snapshot.viewed.insert(file) } else { snapshot.viewed.remove(file) }
    unsavedTicks.append(Tick(file: file, isViewed: isViewed))
    if savingTicks == nil { savingTicks = Task { await saveTicks() } }
  }

  /// One after another, because the last one counts. The list is read again once all are saved, and until then shows what was ticked.
  private func saveTicks() async {
    failure = nil
    while !unsavedTicks.isEmpty {
      let (file, isViewed) = (unsavedTicks[0].file, unsavedTicks.removeFirst().isViewed)
      do {
        try await ownedBackgroundTask(priority: .userInitiated) { [store] in
          try store.setViewed(file.path, contents: isViewed ? file.contents : nil, of: file.subject)
        }
      } catch { failure = error.localizedDescription }
    }
    savingTicks = nil
    do { try await refresh() } catch { failure = failure ?? error.localizedDescription }
  }

  /// What is being saved stays as it is, because the editor closes with it.
  func edit(_ editor: Editor, text: String) {
    guard !saving.contains(editor) else { return }
    if texts[editor] == nil { opened = editor }
    texts[editor] = text
  }

  /// True once for an editor that was just opened. A list also shows one again that was scrolled away, and the user can be typing in another.
  func takesKeyboard(_ editor: Editor) -> Bool {
    guard opened == editor else { return false }
    opened = nil
    return true
  }

  func cancel(_ editor: Editor) { texts[editor] = nil }

  /// Opens the editor for a line, or closes it again while nothing is written there.
  func toggleEditor(at position: ReviewComment.Position, of subject: ReviewSubject) {
    let editor = Editor.new(subject, position)
    switch texts[editor] {
    case nil: edit(editor, text: "")
    case "": texts[editor] = nil
    default: break
    }
  }

  /// Keeps what was written. The editor stays open with it when that fails.
  @discardableResult func save(_ editor: Editor) -> Task<Void, Never>? {
    guard let text = texts[editor], saving.insert(editor).inserted else { return nil }
    return change {
      switch editor {
      case .new(let subject, let position): try $0.addComment(text, at: position, of: subject)
      case .existing(let id): try $0.changeComment(id, to: text)
      }
    } then: {
      self.texts[editor] = nil
    } finally: {
      self.saving.remove(editor)
    }
  }

  func delete(_ comment: ReviewComment) { change { try $0.deleteComment(comment.id) } }

  @discardableResult func send(_ subject: ReviewSubject, to claim: WorkItem) -> Task<Void, Never>? {
    guard !isSending else { return nil }
    isSending = true
    return change { [notify] store in
      if let message = try store.sendReview(of: subject, toWork: claim.id) { try notify(message) }
    } then: {
    } finally: {
      self.isSending = false
    }
  }

  func dismissFailure() { failure = nil }

  @discardableResult private func change(
    _ body: @escaping @Sendable (_ store: LogbookStore) throws -> Void, then finish: @escaping @MainActor () -> Void = {},
    finally: @escaping @MainActor () -> Void = {}
  ) -> Task<Void, Never> {
    Task {
      do {
        try await ownedBackgroundTask(priority: .userInitiated) { [store] in try body(store) }
        failure = nil
        finish()
      } catch { failure = error.localizedDescription }
      // Whatever came of it, the lists show what is kept.
      do { try await refresh() } catch { failure = failure ?? error.localizedDescription }
      finally()
    }
  }
}

/// Finds the lines of a file that comments are about, which can have moved since they were written.
struct CommentPlacement {
  struct Line: Hashable {
    let hunk: Int
    let index: Int
  }

  private struct Text: Hashable {
    let isRemoved: Bool
    let code: String
  }

  private var lines: [Text: [(line: Line, number: Int)]] = [:]

  init(_ hunks: [FileDifference.Hunk]) {
    for hunk in hunks.indices {
      for index in hunks[hunk].lines.indices {
        guard let position = hunks[hunk].lines[index].position(in: "") else { continue }
        lines[Text(isRemoved: position.isRemoved, code: position.code), default: []].append((Line(hunk: hunk, index: index), position.line))
      }
    }
  }

  /// The nearest line that says the same. Nil when there is none any more.
  func line(of position: ReviewComment.Position) -> Line? {
    lines[Text(isRemoved: position.isRemoved, code: position.code)]?.min {
      abs($0.number - position.line) < abs($1.number - position.line)
    }?.line
  }
}

extension FileDifference.Line {
  /// Nil for a line without a number, which Git prints about the end of a file.
  func position(in path: String) -> ReviewComment.Position? {
    let isRemoved = kind == .removed
    return (isRemoved ? oldNumber : newNumber).map { ReviewComment.Position(path: path, isRemoved: isRemoved, line: $0, code: text) }
  }
}
