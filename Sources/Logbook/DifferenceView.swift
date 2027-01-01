import AppKit
import LogbookCore
import SwiftUI

private extension ChangedFile {
  /// The folder it is in, and that it is new.
  var subtitle: String {
    let isNew = kind == .added || kind == .untracked
    return [folder, isNew ? "new \(isFolder ? "folder" : "file")" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
  }
}

/// What is different in one file, with what can be done about it.
struct DifferenceView<Subject: Equatable & Sendable>: View {
  let file: ChangedFile
  let subject: Subject
  let difference: Loader<Subject, FileDifference>
  let isBusy: Bool
  let edit: ((_ action: CheckoutAction) -> Void)?
  var review: Review?
  var inspect: (() -> Void)?

  /// It has buttons of its own only when there are no lines to put them on.
  private var hasLines: Bool { if case .text(let hunks) = difference.value(for: subject) { !hunks.isEmpty } else { false } }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        Text(file.subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        Spacer()
        if let lines = file.lines { LineCounts(lines: lines) }
        if let inspect {
          Button("Blame", action: inspect).buttonStyle(.link).help("Show which commit each line comes from").accessibilityIdentifier(
            "blame")
        }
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
        case .text(let hunks): HunkList(file: file, hunks: hunks, isBusy: isBusy, edit: edit, review: review)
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
  let review: Review?
  @State private var selection = LineSelection()
  /// The line that the keyboard is at.
  @State private var current: CommentPlacement.Line?
  @FocusState private var isFocused: Bool
  @FocusState private var focusedEditor: ReviewModel.Editor?
  private let language: CodeLanguage?

  init(file: ChangedFile, hunks: [FileDifference.Hunk], isBusy: Bool, edit: ((_ action: CheckoutAction) -> Void)?, review: Review?) {
    self.file = file
    self.hunks = hunks
    self.isBusy = isBusy
    self.edit = edit
    self.review = review
    language = CodeLanguage(path: file.path)
  }

  private enum Row: Hashable, Identifiable {
    case heading(Int)
    case line(CommentPlacement.Line)
    case end(Int)
    /// Above the lines when it isn’t about one of them any more.
    case comment(ReviewComment.ID, isApart: Bool)
    case editor(ReviewModel.Editor, isApart: Bool)
    var id: Self { self }
  }

  private func rows(with remarks: Remarks) -> [Row] {
    remarks.apart
      + hunks.indices.flatMap { hunk in
        [.heading(hunk)]
          + hunks[hunk].lines.indices.flatMap { index in
            let line = CommentPlacement.Line(hunk: hunk, index: index)
            return [.line(line)] + (remarks.byLine[line] ?? [])
          } + [.end(hunk)]
      }
  }

  /// The lines something can be done with.
  private var usable: [Row] {
    guard edit != nil || review != nil else { return [] }
    return hunks.indices.flatMap { hunk in
      hunks[hunk].lines.indices.filter {
        let line = hunks[hunk].lines[$0]
        return review != nil ? line.position(in: file.path) != nil : line.kind != .context
      }.map { .line(.init(hunk: hunk, index: $0)) }
    }
  }

  /// Picks a line, or opens the editor for a comment on it.
  private func use(_ line: CommentPlacement.Line, _ extent: LineSelection.Extent) {
    (isFocused, current) = (true, line)
    let lines = hunks[line.hunk].lines
    guard let review else { return selection.pick(line.index, in: line.hunk, of: lines, extent) }
    if let position = lines[line.index].position(in: file.path) { review.model.toggleEditor(at: position, of: review.subject) }
  }

  /// The comments on this file and the editors that are open in it, by the line they belong to.
  private struct Remarks {
    var byLine: [CommentPlacement.Line: [Row]] = [:]
    var apart: [Row] = []
    var comments: [ReviewComment.ID: ReviewComment] = [:]
  }

  private var remarks: Remarks {
    var remarks = Remarks()
    guard let review else { return remarks }
    let placement = CommentPlacement(hunks)
    let add = { (position: ReviewComment.Position, row: (_ isApart: Bool) -> Row) in
      if let line = placement.line(of: position) {
        remarks.byLine[line, default: []].append(row(false))
      } else {
        remarks.apart.append(row(true))
      }
    }
    for comment in review.comments where comment.position.path == file.path {
      remarks.comments[comment.id] = comment
      let editor = ReviewModel.Editor.existing(comment.id)
      let isEdited = review.model.openEditors.contains(editor)
      add(comment.position) { isEdited ? .editor(editor, isApart: $0) : .comment(comment.id, isApart: $0) }
    }
    for editor in review.model.openEditors {
      if case .new(review.subject, let position) = editor, position.path == file.path { add(position) { .editor(editor, isApart: $0) } }
    }
    return remarks
  }

  /// Nil until the lines of its file are there.
  private func pickedRow(among remarks: Remarks) -> Row? {
    guard let picked = review?.model.pickedComment, remarks.comments[picked] != nil else { return nil }
    return ([remarks.apart] + remarks.byLine.values).joined().first { if case .comment(picked, _) = $0 { true } else { false } }
  }

  var body: some View {
    let remarks = remarks
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          ForEach(rows(with: remarks)) { row in
            switch row {
            case .heading(let hunk): heading(hunk)
            case .line(let place):
              line(place.index, in: place.hunk).overlay(alignment: .leading) {
                if isFocused, current == place { Rectangle().fill(Color.accentColor).frame(width: 3).accessibilityHidden(true) }
              }.modifier(HunkEdge())
            case .comment(let id, let isApart):
              if let review, let comment = remarks.comments[id] {
                CommentCard(comment: comment, review: review, isApart: isApart).modifier(HunkEdge(isShown: !isApart))
              }
            case .editor(let editor, let isApart):
              if let review {
                CommentEditor(editor: editor, model: review.model, focus: $focusedEditor).modifier(HunkEdge(isShown: !isApart))
              }
            case .end:
              UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7).stroke(Color(nsColor: .separatorColor)).frame(
                height: 8
              ).mask(alignment: .bottom) { Rectangle().padding(.top, 1).padding([.horizontal, .bottom], -1) }.padding(.bottom, 12)
            }
          }
        }.padding(.horizontal, 14)
      }.movesWithArrowKeys($isFocused, in: proxy) {
        usable
      } picked: {
        current.map(Row.line)
      } pick: {
        if case .line(let line) = $0 { current = line }
      }.onKeyPress(.space) {
        guard focusedEditor == nil, let current, usable.contains(.line(current)) else { return .ignored }
        use(current, .also)
        return .handled
      }.onChange(of: pickedRow(among: remarks), initial: true) { _, row in if let row { proxy.scrollTo(row, anchor: .center) } }
    }.onChange(of: review?.model.openEditors.isEmpty) { _, areClosed in
      // The keyboard goes on from the line that the comment is on.
      if areClosed == true, current != nil { isFocused = true }
    }.onChange(of: file.id) { (selection, current) = (LineSelection(), nil) }.onChange(of: hunks) {
      (selection, current) = (LineSelection(), nil)
    }
  }

  @ViewBuilder private func line(_ index: Int, in hunk: Int) -> some View {
    let (lines, picked) = (hunks[hunk].lines, selection.lines(in: hunk))
    let line = DifferenceLine(line: lines[index], language: language)
    let place = CommentPlacement.Line(hunk: hunk, index: index)
    if review != nil, lines[index].position(in: file.path) != nil {
      CommentableLine(identifier: "line-\(hunk)-\(index)") {
        use(place, .only)
      } content: {
        line
      }
    } else if edit == nil {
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
        use(place, modifiers.contains(.shift) ? .through : modifiers.contains(.command) ? .also : .only)
      }.accessibilityAddTraits(lines[index].kind == .context ? [] : isPicked ? [.isButton, .isSelected] : .isButton).accessibilityAction {
        use(place, .also)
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
  var isShown = true

  func body(content: Content) -> some View {
    content.overlay {
      if isShown {
        HStack {
          Divider()
          Spacer()
          Divider()
        }.allowsHitTesting(false)
      }
    }
  }
}

private struct DifferenceLine: View {
  let line: FileDifference.Line
  let language: CodeLanguage?

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 0) {
      number(line.oldNumber)
      number(line.newNumber)
      Text(line.kind.sign).frame(width: 22)
      MarkedText(text: line.text, language: language).frame(maxWidth: .infinity, alignment: .leading).fixedSize(
        horizontal: false, vertical: true)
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

struct LineCounts: View {
  let lines: ChangedFile.LineCounts
  var body: some View {
    HStack(spacing: 5) {
      Text("+\(lines.added)").foregroundStyle(.green)
      Text("−\(lines.removed)").foregroundStyle(.red)
    }.font(.callout.monospacedDigit()).fixedSize()
  }
}
