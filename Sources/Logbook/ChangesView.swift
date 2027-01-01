import AppKit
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
  @FocusState private var isListFocused: Bool

  private struct ContentsKey: Equatable {
    let source: ChangesBrowser.Source?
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
      id: ContentsKey(source: source, revision: source?.canChange == true ? revision : 0, edits: edits)
    ) { await browser.load(source, in: workspaces) }.task(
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
                listHeading(heading, contents.files.count.counted("file"))
              }
              rows(contents.files)
            }
            if let comparison = contents.comparison, comparison.ahead > 0 { commits(of: comparison) }
          }.padding(8)
        }.movesWithArrowKeys($isListFocused, in: proxy) {
          browser.files.map(\.id)
        } picked: {
          browser.file?.id
        } pick: {
          browser.pickedFile = $0
        }.onKeyPress(.space) {
          guard let file = browser.file, let edit, contents.canToggle(file) else { return .ignored }
          toggle(file, edit)
          return .handled
        }
      }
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
        ? (file.kind == .conflicted ? .conflict : .solved) : contents?.comparison?.conflicts.contains(file.path) == true ? .expected : nil
      ChangedFileRow(
        file: file, mark: mark, isSelected: browser.file?.id == file.id, isBusy: isBusy,
        toggle: canToggle && !areConflicts ? edit.map { edit in { toggle(file, edit) } } : nil,
        discard: edit.flatMap { edit in file.canBeDiscarded ? { edit(.discard([file])) } : nil }
      ) {
        isListFocused = true
        browser.pickedFile = file.id
      }
    }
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
      if let checkout, checkout.isActive(at: date) { WorkingBar(checkout: checkout, date: date) }
      if let contents, let source, let file = browser.file, file.kind == .conflicted, let checkout {
        ConflictView(
          file: file, subject: .init(source: source, file: file.id), conflict: browser.conflict,
          sides: ConflictSides(contents.unfinished, in: checkout, isMain: isMainCheckout), checkout: checkout.id, isBusy: isBusy, edit: edit
        )
      } else if contents != nil, let source, let file = browser.file {
        DifferenceView(
          file: file, subject: .init(source: source, file: file.id), difference: browser.difference, isBusy: isBusy, edit: edit)
      } else {
        Color.clear
      }
    }
  }
}

/// Who works in a checkout, and a way to write to them.
struct WorkingBar: View {
  let checkout: CheckoutEntry
  let date: Date
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    HStack(spacing: 8) {
      if let harness = checkout.harness(at: date) {
        HarnessMark(harness: harness, size: 20).accessibilityHidden(true)
        Text("\(Text(harness.displayHarnessName).fontWeight(.semibold)) is working here")
      }
      Spacer()
      // A session that never registered has no mailbox.
      if let claim = checkout.workingClaim(at: date) {
        Button("Message…", systemImage: "bubble.left") { openWindow.composeMessage(toHarness: claim.harness, sessionID: claim.sessionID) }
          .buttonStyle(.link).accessibilityIdentifier("message-worker")
      }
    }.padding(.horizontal, 14).frame(height: 40)
    Divider()
  }
}

private struct CommitMessage: View {
  let commit: CommitDetails
  let date: Date

  var body: some View {
    let parts = commit.message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let body = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    VStack(alignment: .leading, spacing: 6) {
      Text(parts.first ?? "").font(.headline)
      if !body.isEmpty { Text(body).font(.callout).foregroundStyle(.secondary) }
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
  }

  let file: ChangedFile
  let mark: Mark?
  let isSelected: Bool
  let isBusy: Bool
  /// Stages or unstages it, where that is offered.
  let toggle: (() -> Void)?
  let discard: (() -> Void)?
  let select: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      if let toggle {
        Toggle(file.path, isOn: Binding(get: { file.isStaged }, set: { _ in toggle() })).toggleStyle(.checkbox).labelsHidden().disabled(
          isBusy
        ).help(file.isStaged ? "Leave out of the next commit" : "Stage for the next commit").accessibilityLabel("Staged: \(file.path)")
          .accessibilityIdentifier("toggle-" + file.identifier).padding(.leading, 6)
      }
      content
    }.background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6)).contextMenu {
      if let toggle { Button(file.isStaged ? "Unstage" : "Stage", action: toggle).disabled(isBusy) }
      if let discard {
        Button(file.kind == .untracked ? "Discard New \(file.isFolder ? "Folder" : "File")" : "Discard Changes", action: discard).disabled(
          isBusy)
      }
    }
  }

  private var spokenText: String {
    let state =
      switch mark {
      case .solved: ", conflict solved"
      case .expected: ", would conflict"
      case .conflict, nil: file.isStaged ? ", staged" : ""
      }
    return "\(file.path), \(file.kind.name)\(state)"
  }

  private var letter: some View {
    Text(file.kind.letter).font(.callout.weight(.semibold).monospaced()).foregroundStyle(file.kind.color).frame(width: 14)
  }

  private var content: some View {
    HStack(spacing: 7) {
      switch mark {
      case .conflict: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 16)
      case .solved: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 16)
      case .expected, nil: if toggle == nil { letter }
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 7) {
          Text(file.name).fixedSize()
          Text(file.folder).font(.callout).foregroundStyle(.secondary).truncationMode(.head).frame(
            minWidth: 50, idealWidth: 50, maxWidth: .infinity, alignment: .leading)
        }
        Text(file.name).truncationMode(.middle)
      }.lineLimit(1)
      Spacer(minLength: 4)
      if mark == .expected {
        Text("Conflict").font(.caption.weight(.semibold)).foregroundStyle(.orange).padding(.horizontal, 6).padding(.vertical, 2).background(
          Color.orange.opacity(0.14), in: Capsule()
        ).fixedSize()
      }
      if let lines = file.lines { LineCounts(lines: lines) }
      if toggle != nil || mark == .solved { letter }
    }.padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle()).onTapGesture(perform: select).help(
      file.previousPath.map { "\($0) → \(file.path)" } ?? file.path
    ).accessibilityElement(children: .ignore).accessibilityLabel(spokenText).accessibilityAddTraits(
      isSelected ? [.isButton, .isSelected] : .isButton
    ).accessibilityAction { select() }.accessibilityIdentifier(file.identifier)
  }
}

private struct LineCounts: View {
  let lines: ChangedFile.LineCounts
  var body: some View {
    HStack(spacing: 5) {
      Text("+\(lines.added)").foregroundStyle(.green)
      Text("−\(lines.removed)").foregroundStyle(.red)
    }.font(.callout.monospacedDigit()).fixedSize()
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

private extension ChangedFile {
  /// The folder it is in, and that it is new.
  var subtitle: String {
    let isNew = kind == .added || kind == .untracked
    return [folder, isNew ? "new \(isFolder ? "folder" : "file")" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
  }
}

private struct DifferenceView: View {
  let file: ChangedFile
  let subject: ChangesBrowser.FileSubject
  let difference: Loader<ChangesBrowser.FileSubject, FileDifference>
  let isBusy: Bool
  let edit: ((_ action: CheckoutAction) -> Void)?

  /// It has buttons of its own only when there are no lines to put them on.
  private var hasLines: Bool { if case .text(let hunks) = difference.value(for: subject) { !hunks.isEmpty } else { false } }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        Text(file.subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        Spacer()
        if let lines = file.lines { LineCounts(lines: lines) }
        if let edit, !hasLines, difference.value(for: subject) != nil {
          Group {
            if file.canBeDiscarded { Button("Discard") { edit(.discard([file])) }.accessibilityIdentifier("discard-file") }
            Button(file.isStaged ? "Unstage" : "Stage") { edit(file.isStaged ? .unstage([file]) : .stage([file])) }.accessibilityIdentifier(
              "stage-file")
          }.controlSize(.small).disabled(isBusy)
        }
      }.padding(.horizontal, 14).frame(height: 38)
      if let failure = difference.failure(for: subject) {
        ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
      } else {
        switch difference.value(for: subject) {
        case .text(let hunks) where hunks.isEmpty: note(file.kind.emptyDifference)
        case .text(let hunks): HunkList(file: file, hunks: hunks, isBusy: isBusy, edit: edit)
        case .binary: note("This file isn’t text, so its changes can’t be shown.")
        case .tooLarge: note("This change is too large to show.")
        case .folder(let paths): folder(paths)
        case nil: Color.clear
        }
      }
    }
  }

  private func note(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }

  private func folder(_ paths: [String]) -> some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 4) { ForEach(paths, id: \.self) { Text($0).font(.callout.monospaced()) } }.padding(14)
        .textSelection(.enabled)
    }
  }
}

/// One row per line, so that a long file only builds the lines on screen.
private struct HunkList: View {
  let file: ChangedFile
  let hunks: [FileDifference.Hunk]
  let isBusy: Bool
  let edit: ((_ action: CheckoutAction) -> Void)?
  @State private var selection = LineSelection()

  private struct Row: Identifiable {
    enum Kind {
      case heading
      case line(Int)
      case end
    }
    let id: Int
    let hunk: Int
    let kind: Kind
  }

  private var rows: [Row] {
    hunks.indices.flatMap { hunk in ([.heading] + hunks[hunk].lines.indices.map(Row.Kind.line) + [.end]).map { (hunk, $0) } }.enumerated()
      .map { Row(id: $0.offset, hunk: $0.element.0, kind: $0.element.1) }
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(rows) { row in
          switch row.kind {
          case .heading: heading(row.hunk)
          case .line(let index): line(index, in: row.hunk).modifier(HunkEdge())
          case .end:
            UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7).stroke(Color(nsColor: .separatorColor)).frame(height: 8)
              .mask(alignment: .bottom) { Rectangle().padding(.top, 1).padding([.horizontal, .bottom], -1) }.padding(.bottom, 12)
          }
        }
      }.padding(.horizontal, 14)
    }.onChange(of: file.id) { selection = LineSelection() }.onChange(of: hunks) { selection = LineSelection() }
  }

  @ViewBuilder private func line(_ index: Int, in hunk: Int) -> some View {
    let (lines, picked) = (hunks[hunk].lines, selection.lines(in: hunk))
    let line = DifferenceLine(line: lines[index])
    if edit == nil {
      line
    } else {
      let isPicked = picked.contains(index)
      line.overlay {
        if isPicked {
          // One outline around neighbouring lines.
          Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5).padding(.top, picked.contains(index - 1) ? -2 : 0).padding(
            .bottom, picked.contains(index + 1) ? -2 : 0
          ).clipped()
        }
      }.contentShape(Rectangle()).onTapGesture {
        let modifiers = NSEvent.modifierFlags
        selection.pick(index, in: hunk, of: lines, modifiers.contains(.shift) ? .through : modifiers.contains(.command) ? .also : .only)
      }.accessibilityAddTraits(lines[index].kind == .context ? [] : isPicked ? [.isButton, .isSelected] : .isButton).accessibilityAction {
        selection.pick(index, in: hunk, of: lines, .also)
      }.accessibilityIdentifier("line-\(hunk)-\(index)")
    }
  }

  private func copy(_ hunk: FileDifference.Hunk) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(hunk.patchText, forType: .string)
  }

  @ViewBuilder private func buttons(_ index: Int, _ edit: @escaping (_ action: CheckoutAction) -> Void) -> some View {
    let hunk = hunks[index]
    let picked = selection.lines(in: index)
    let lines = picked.isEmpty ? Set(hunk.lines.indices) : picked
    let what = picked.isEmpty ? "Hunk" : picked.count.counted("Line")
    if file.canBeDiscarded {
      Button(picked.isEmpty ? "Discard" : "Discard \(what)") { edit(.discardLines(lines, of: hunk, in: file)) }.accessibilityIdentifier(
        "discard-hunk-\(index)")
    }
    Button("\(file.isStaged ? "Unstage" : "Stage") \(what)") { edit(.moveLines(lines, of: hunk, in: file)) }.accessibilityIdentifier(
      "stage-hunk-\(index)")
  }

  private func heading(_ index: Int) -> some View {
    let hunk = hunks[index]
    return HStack {
      Text(hunk.title).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
      Spacer()
      if let edit { buttons(index, edit).controlSize(.small).disabled(isBusy) } else { Button("Copy") { copy(hunk) }.controlSize(.small) }
    }.padding(.horizontal, 10).frame(height: 32).background(
      Color(nsColor: .underPageBackgroundColor).opacity(0.5), in: UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7)
    ).overlay { UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7).stroke(Color(nsColor: .separatorColor)) }.contextMenu {
      Button("Copy") { copy(hunk) }
    }
  }
}

private struct HunkEdge: ViewModifier {
  func body(content: Content) -> some View {
    content.overlay {
      HStack {
        Divider()
        Spacer()
        Divider()
      }
    }
  }
}

private struct DifferenceLine: View {
  let line: FileDifference.Line

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 0) {
      number(line.oldNumber)
      number(line.newNumber)
      Text(line.kind.sign).frame(width: 22)
      Text(line.text.isEmpty ? " " : line.text).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }.font(.system(size: 12, design: .monospaced)).padding(.vertical, 2).padding(.trailing, 8).background(line.kind.background)
      .accessibilityElement(children: .ignore).accessibilityLabel(line.text).accessibilityValue(line.kind.name)
  }

  private func number(_ value: Int?) -> some View {
    Text(value.map(String.init) ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(
      width: 42, alignment: .trailing)
  }
}

private extension FileDifference.Line.Kind {
  var sign: String {
    switch self {
    case .context: " "
    case .added: "+"
    case .removed: "−"
    }
  }
  var name: String {
    switch self {
    case .context: "unchanged"
    case .added: "added"
    case .removed: "removed"
    }
  }
  var background: Color {
    switch self {
    case .context: .clear
    case .added: .green.opacity(0.13)
    case .removed: .red.opacity(0.13)
    }
  }
}

extension FileDifference.Hunk {
  /// Where the lines are, when Git has no name for the part of the file they are in. The numbers are those of the file as it is now, unless
  /// nothing of it is left here.
  var title: String {
    if !heading.isEmpty { return heading }
    let current = lines.compactMap(\.newNumber)
    let numbers = current.isEmpty ? lines.compactMap(\.oldNumber) : current
    guard let first = numbers.first, let last = numbers.last else { return "" }
    return first == last ? "Line \(first)" : "Lines \(first) to \(last)"
  }

  /// The lines the way a patch has them.
  var patchText: String {
    lines.map { line in
      switch line.kind {
      case .context: " " + line.text
      case .added: "+" + line.text
      case .removed: "-" + line.text
      }
    }.joined(separator: "\n") + "\n"
  }
}
