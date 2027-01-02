import LogbookCore
import SwiftUI

/// The files something changed, and what is different in the picked one.
struct ChangesView: View {
  let browser: ChangesBrowser
  let source: ChangesBrowser.Source?
  /// Above the files. A commit has its message there instead, and uncommitted changes say what is staged.
  var heading = ""
  /// The checkout whose uncommitted changes these are.
  var checkout: CheckoutEntry?
  var isMainCheckout = false
  /// What stages and discards them, where that is offered.
  var editor: CheckoutEditor?
  let workspaces: [WorkspaceRoot]
  let revision: Int
  let date: Date
  let preferences: UserDefaults
  /// The files in which something was found that is looked for.
  var found: Set<String> = []
  /// The review of these changes, where they are to be commented on.
  var review: Review?
  /// Who works where these changes are, when that isn’t said above everything.
  var workingBar: WorkingBar?
  /// Shows where the lines of a file come from, where that is offered.
  var inspect: ((_ inspection: FileInspection) -> Void)?
  @FocusState private var isListFocused: Bool

  private struct ContentsKey: Equatable {
    let source: ChangesBrowser.Source?
    let found: Set<String>
    let revision: Int
    let edits: Int
  }

  private struct DifferenceKey: Equatable {
    let source: ChangesBrowser.Source?
    let file: ChangedFile?
    let base: String?
    let revision: Int
    let edits: Int
  }

  private var edits: Int { editor.flatMap { editor in checkout.map { editor[$0.id].revision } } ?? 0 }
  private var contents: ChangesBrowser.Contents? { browser.contents.value(for: source) }

  var body: some View {
    panes.background(Color.detailBackground).task(
      id: ContentsKey(source: source, found: found, revision: source?.canChange == true ? revision : 0, edits: edits)
    ) { await browser.load(source, finding: found, after: edits, in: workspaces) }.task(
      id: DifferenceKey(
        source: browser.contents.subject, file: browser.file, base: browser.base,
        revision: browser.contents.subject?.canChange == true ? revision : 0, edits: edits)
    ) { await browser.loadDifference(in: workspaces) }
  }

  private var panes: some View {
    Group {
      if let contents, contents.files.isEmpty, contents.commit == nil, commits.isEmpty {
        nothing.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        SplitLayout(axis: .horizontal, name: "files", initialLength: 300, range: 220...640, preferences: preferences) {
          files.frame(maxWidth: .infinity, maxHeight: .infinity)
        } second: {
          difference.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  /// Those that a comparison is about. They can undo each other, and then no file is left.
  private var commits: [Commit] { contents?.comparison?.commits ?? [] }

  @ViewBuilder private var nothing: some View {
    if case .comparison(_, let defaultBranch, _) = source {
      ContentUnavailableView(
        "No Changes", systemImage: "checkmark.circle", description: Text("\(defaultBranch) has everything that is committed here."))
    } else {
      ContentUnavailableView("Nothing to Commit", systemImage: "checkmark.circle", description: Text("Every change is committed."))
    }
  }

  @ViewBuilder private var files: some View {
    if let failure = browser.contents.failure(for: source) {
      ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
    } else if let contents {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 1) {
            if case .workingTree = source {
              workingTree(contents)
            } else {
              if let commit = contents.commit {
                CommitMessage(commit: commit, date: date)
              } else {
                listHeading(heading, review.map { viewedCount(contents, $0) } ?? contents.files.count.counted("file"))
              }
              rows(contents.files)
            }
            if let review, !review.comments.isEmpty {
              listHeading("Comments", "\(review.comments.count)").padding(.top, 8)
              CommentList(review: review, paths: Set(contents.files.map(\.path)), select: show)
            }
            if let comparison = contents.comparison, comparison.ahead > 0 { commits(of: comparison) }
          }.padding(8)
        }.movesWithArrowKeys($isListFocused, in: proxy) {
          browser.files.map(\.id)
        } picked: {
          browser.file?.id
        } pick: {
          review?.model.pickedComment = nil
          browser.pickedFile = $0
        }.onKeyPress(.space) {
          guard let file = browser.file, let box = box(of: file), contents.canToggle(file), !isBusy else { return .ignored }
          box.toggle()
          return .handled
        }.onDeleteCommand { if let edit, let file = browser.discardable, !isBusy { edit(.discard([file])) } }
      }
    } else if source != nil {
      LoadingMark()
    } else {
      Color.clear
    }
  }

  @ViewBuilder private func workingTree(_ contents: ChangesBrowser.Contents) -> some View {
    let (conflicts, staged, unstaged) = (contents.conflicts, contents.staged, contents.unstaged)
    if !conflicts.isEmpty {
      listHeading("Conflicts", "\(conflicts.count - contents.conflictCount) of \(conflicts.count) solved")
      rows(conflicts, areConflicts: true).padding(.bottom, 8)
    }
    if contents.isMergedByGit {
      listHeading("Merged by Git", "\(staged.count)")
      rows(staged, canToggle: false)
    } else {
      listHeading("Staged", "\(staged.count)", all: staged)
      rows(staged)
    }
    listHeading("Not Staged", "\(unstaged.count)", all: unstaged).padding(.top, 8)
    rows(unstaged)
  }

  private func rows(_ files: [ChangedFile], areConflicts: Bool = false, canToggle: Bool = true) -> some View {
    ForEach(files) { file in
      let mark: ChangedFileRow.Mark? =
        areConflicts
        ? (file.kind == .conflicted ? .conflict : .solved)
        : contents?.comparison?.conflicts?.contains(file.path) == true ? .expected : found.contains(file.path) ? .found : nil
      ChangedFileRow(
        file: file, mark: mark, commentCount: review?.comments.count { !$0.isSolved && $0.position.path == file.path } ?? 0,
        isSelected: browser.file?.id == file.id, isBusy: isBusy, box: canToggle && !areConflicts ? box(of: file) : nil,
        discard: edit.flatMap { edit in file.canBeDiscarded ? { edit(.discard([file])) } : nil }, inspect: inspection(of: file)
      ) {
        isListFocused = true
        review?.model.pickedComment = nil
        browser.pickedFile = file.id
      }
    }
  }

  /// Stages a file, or says that it was looked at.
  private func box(of file: ChangedFile) -> ChangedFileRow.Box? {
    if let edit {
      return .init(
        name: "Staged", isOn: file.isStaged, help: file.isStaged ? "Leave out of the next commit" : "Stage for the next commit",
        command: file.isStaged ? "Unstage" : "Stage"
      ) { toggle(file, edit) }
    }
    guard let review, let content = contents?.comparison?.contents(of: file.path) else { return nil }
    let isViewed = review.model.isViewed(file.path, contents: content, of: review.subject)
    return .init(
      name: "Viewed", isOn: isViewed, help: isViewed ? "Mark as not viewed" : "Mark as viewed, until it changes",
      command: isViewed ? "Mark as Not Viewed" : "Mark as Viewed"
    ) { review.model.setViewed(!isViewed, file.path, contents: content, of: review.subject) }
  }

  private func viewedCount(_ contents: ChangesBrowser.Contents, _ review: Review) -> String {
    let viewed = contents.files.count {
      review.model.isViewed($0.path, contents: contents.comparison?.contents(of: $0.path), of: review.subject)
    }
    return "\(viewed) of \(contents.files.count) viewed"
  }

  private func show(_ comment: ReviewComment) {
    review?.model.pickedComment = comment.id
    browser.pickedFile = .init(path: comment.position.path)
  }

  private func inspection(of file: ChangedFile) -> (() -> Void)? {
    guard let inspect, let inspection = source?.inspection(of: file, among: contents?.files ?? []) else { return nil }
    return { inspect(inspection) }
  }

  private typealias Edit = (_ action: CheckoutAction) -> Void

  /// Nil where the changes are only to be looked at.
  private var edit: Edit? {
    guard let editor, let checkout else { return nil }
    return { editor.perform($0, in: checkout.id, of: workspaces) }
  }

  private var isBusy: Bool { checkout.map { editor?[$0.id].isWorking == true } ?? false }

  /// The file stays in view on the other side, where its whole change can now be.
  private func toggle(_ file: ChangedFile, _ edit: Edit) {
    guard !isBusy else { return }
    if browser.file?.id == file.id { browser.pickedFile = .init(path: file.path, isStaged: !file.isStaged) }
    edit(file.isStaged ? .unstage([file]) : .stage([file]))
  }

  private func listHeading(_ title: String, _ count: String, all files: [ChangedFile] = []) -> some View {
    HStack {
      Text(title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
      Spacer()
      if let edit, let first = files.first {
        Button(first.isStaged ? "Unstage All" : "Stage All") { edit(first.isStaged ? .unstage(files) : .stage(files)) }.buttonStyle(.link)
          .disabled(isBusy).accessibilityIdentifier(first.isStaged ? "unstage-all" : "stage-all")
      }
      Text(count).foregroundStyle(.secondary)
    }.font(.callout).padding(.horizontal, 6).padding(.vertical, 6)
  }

  @ViewBuilder private func commits(of comparison: Comparison) -> some View {
    listHeading("Commits on this branch", "\(comparison.ahead)").padding(.top, 8)
    ForEach(comparison.commits) { CommitRow(commit: $0) }
    let older = comparison.ahead - comparison.commits.count
    if older > 0 { Text("\(older) older in History").font(.callout).foregroundStyle(.secondary).padding(6) }
  }

  private var difference: some View {
    VStack(spacing: 0) {
      workingBar
      if let contents, let source, let file = browser.file, file.kind == .conflicted, let checkout {
        ConflictView(
          file: file, subject: .init(source: source, file: file.id), conflict: browser.conflict,
          sides: ConflictSides(contents.unfinished, in: checkout, isMain: isMainCheckout), checkout: checkout.id, isBusy: isBusy, edit: edit
        )
      } else if let contents, let source, let file = browser.file {
        DifferenceView(
          file: file, subject: .init(source: source, file: file.id), difference: browser.difference, isBusy: isBusy,
          edit: contents.canToggle(file) ? edit : nil, review: review, inspect: inspection(of: file))
      } else {
        Color.clear
      }
    }
  }
}

/// Who works in a checkout, and a way to write to them. Nothing while nobody does.
struct WorkingBar: View {
  let checkout: CheckoutEntry
  let date: Date
  /// Nil where no checks are to be run.
  var runChecks: (() -> Void)?
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    if checkout.isActive(at: date) {
      ViewThatFits(in: .horizontal) {
        row.labelStyle(.titleAndIcon)
        row.labelStyle(.iconOnly)
      }.padding(.horizontal, 14).frame(height: 40)
      Divider()
    }
  }

  private var row: some View {
    HStack(spacing: 8) {
      if let harness = checkout.harness(at: date) {
        HarnessMark(harness: harness, size: 20).accessibilityHidden(true)
        Text("\(Text(harness.displayHarnessName).fontWeight(.semibold)) is working here").lineLimit(1)
      }
      Spacer()
      // A session that never registered has no mailbox.
      if let claim = checkout.workingClaim(at: date) {
        Button("Message…", systemImage: "bubble.left") { openWindow.composeMessage(toHarness: claim.harness, sessionID: claim.sessionID) }
          .buttonStyle(.link).help("Write to the session at work here").accessibilityIdentifier("message-worker")
      }
      if let runChecks {
        Button("Run Checks", systemImage: "checkmark", action: runChecks).help("Run Checks").accessibilityIdentifier("run-checks-here")
      }
    }
  }
}

private struct CommitMessage: View {
  let commit: CommitDetails
  let date: Date

  var body: some View {
    let parts = commit.message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let body = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    VStack(alignment: .leading, spacing: 6) {
      MarkedText(text: String(parts.first ?? "")).font(.headline)
      if !body.isEmpty { MarkedText(text: body).font(.callout).foregroundStyle(.secondary) }
      Text("\(commit.author), \(commit.authoredAt.formatted(date: .abbreviated, time: .shortened)), \(String(commit.id.prefix(7)))").font(
        .caption
      ).foregroundStyle(.secondary).help("\(commit.authorEmail)\n\(commit.id)")
    }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(6)
  }
}

private struct CommitRow: View {
  let commit: Commit

  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: "smallcircle.filled.circle").imageScale(.small).foregroundStyle(.secondary).frame(width: 14).accessibilityHidden(
        true)
      VStack(alignment: .leading, spacing: 2) {
        Text(commit.subject).fontWeight(.medium)
        Text("\(commit.authoredAt.formatted(date: .abbreviated, time: .shortened)), \(String(commit.id.prefix(7)))").font(.callout)
          .foregroundStyle(.secondary)
      }.lineLimit(1)
      Spacer(minLength: 0)
    }.padding(.horizontal, 6).padding(.vertical, 4).help(commit.subject).accessibilityElement(children: .combine).accessibilityIdentifier(
      "ahead-\(commit.id)")
  }
}

private struct ChangedFileRow: View {
  enum Mark {
    /// It is in conflict now.
    case conflict
    case solved
    /// It would be, if the default branch were merged.
    case expected
    /// It has something that is looked for.
    case found
  }

  /// What can be said of a file with a checkbox.
  struct Box {
    let name: String
    let isOn: Bool
    let help: String
    /// As the context menu calls it.
    let command: String
    let toggle: () -> Void
  }

  let file: ChangedFile
  let mark: Mark?
  /// Of comments that are still to be solved.
  let commentCount: Int
  let isSelected: Bool
  let isBusy: Bool
  let box: Box?
  let discard: (() -> Void)?
  let inspect: (() -> Void)?
  let select: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      if let box {
        Toggle(file.path, isOn: Binding(get: { box.isOn }, set: { _ in box.toggle() })).toggleStyle(.checkbox).labelsHidden().disabled(
          isBusy
        ).help(box.help).accessibilityLabel("\(box.name): \(file.path)").accessibilityIdentifier("toggle-" + file.identifier).padding(
          .leading, 6)
      }
      content
    }.background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6)).contextMenu {
      if let box { Button(box.command, action: box.toggle).disabled(isBusy) }
      if let discard {
        Button(file.kind == .untracked ? "Discard New \(file.isFolder ? "Folder" : "File")" : "Discard Changes", action: discard).disabled(
          isBusy)
      }
      if let inspect { Button("Blame", action: inspect) }
    }
  }

  private var spokenText: String {
    let state =
      switch mark {
      case .solved: ", conflict solved"
      case .expected: ", would conflict"
      case .found: ", has what you search for"
      case .conflict, nil: file.isStaged ? ", staged" : ""
      }
    let comments = commentCount == 0 ? "" : ", " + commentCount.counted("comment")
    return "\(file.path), \(file.kind.name)\(state)\(comments)"
  }

  private var letter: some View {
    Text(file.kind.letter).font(.callout.weight(.semibold).monospaced()).foregroundStyle(file.kind.color).frame(width: 14)
  }

  private var content: some View {
    HStack(spacing: 7) {
      switch mark {
      case .conflict: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 16)
      case .solved: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 16)
      case .expected, .found, nil: if box == nil { letter }
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 7) {
          MarkedText(text: file.name).fixedSize()
          MarkedText(text: file.folder).font(.callout).foregroundStyle(.secondary).truncationMode(.head).frame(
            minWidth: 50, idealWidth: 50, maxWidth: .infinity, alignment: .leading)
        }
        Text(file.name).truncationMode(.middle)
      }.lineLimit(1)
      Spacer(minLength: 4)
      if mark == .found { Text("Found").font(.caption.weight(.medium)).foregroundStyle(.orange).fixedSize() }
      if mark == .expected { BadgeCapsule(text: "Conflict", color: .orange).fixedSize() }
      if commentCount > 0 {
        HStack(spacing: 3) {
          Image(systemName: "bubble.left").imageScale(.small)
          Text("\(commentCount)")
        }.font(.callout.weight(.medium)).foregroundStyle(Color.accentColor).fixedSize()
      }
      if let lines = file.lines { LineCounts(lines: lines) }
      if box != nil || mark == .solved { letter }
    }.padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle()).onTapGesture(perform: select).help(
      file.previousPath.map { "\($0) → \(file.path)" } ?? file.path
    ).accessibilityElement(children: .ignore).accessibilityLabel(spokenText).accessibilityAddTraits(
      isSelected ? [.isButton, .isSelected] : .isButton
    ).accessibilityAction { select() }.accessibilityIdentifier(file.identifier)
  }
}

extension ChangedFile {
  var identifier: String { (isStaged ? "staged-" : "file-") + path }
  /// Only what isn’t staged can be discarded, and a conflict has two sides to choose from.
  var canBeDiscarded: Bool { !isStaged && kind != .conflicted }
  /// Git ends the path of a new folder with a slash, which is no part of its name.
  var name: String { path.pathComponents.last ?? path }
  var folder: String { path.pathComponents.dropLast().joined(separator: "/") }
}

extension ChangedFile.Kind {
  var letter: String {
    switch self {
    case .added, .untracked: "A"
    case .modified: "M"
    case .deleted: "D"
    case .renamed: "R"
    case .copied: "C"
    case .typeChanged: "T"
    case .conflicted: "!"
    }
  }
  var name: String {
    switch self {
    case .added: "added"
    case .untracked: "new"
    case .modified: "modified"
    case .deleted: "deleted"
    case .renamed: "renamed"
    case .copied: "copied"
    case .typeChanged: "type changed"
    case .conflicted: "in conflict"
    }
  }
  /// What to say of a file with no line to show.
  var emptyDifference: String {
    switch self {
    case .added, .untracked: "This file is empty."
    case .deleted: "This file was empty."
    case .modified, .renamed, .copied, .typeChanged, .conflicted: "Only its name or permissions changed."
    }
  }
  var color: Color {
    switch self {
    case .added, .untracked, .copied: .green
    case .modified, .renamed, .typeChanged: .orange
    case .deleted, .conflicted: .red
    }
  }
}

extension ChangesBrowser.Source {
  /// Nil for a file whose lines don’t come from commits, or that isn’t there any more. `files` are all that changed.
  func inspection(of file: ChangedFile, among files: [ChangedFile]) -> FileInspection? {
    switch self {
    case .commit(let commit, let path), .comparison(let commit, _, let path):
      return file.kind == .deleted ? nil : FileInspection(file: .init(path: file.path, commit: commit), checkout: path)
    case .workingTree(let path):
      // A file can be listed twice, as it is staged and as it is now. Only what is staged says what the last commit calls it, and only what
      // isn’t says that it is gone.
      let entries = [file] + files.filter { $0.path.utf8.elementsEqual(file.path.utf8) }
      guard entries.allSatisfy({ [.modified, .renamed].contains($0.kind) }) else { return nil }
      return FileInspection(file: .init(path: file.path), checkout: path, committedPath: entries.lazy.compactMap(\.previousPath).first)
    case .stash: return nil
    }
  }
}
