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
  private let language: CodeLanguage?

  init(file: ChangedFile, hunks: [FileDifference.Hunk], isBusy: Bool, edit: ((_ action: CheckoutAction) -> Void)?) {
    self.file = file
    self.hunks = hunks
    self.isBusy = isBusy
    self.edit = edit
    language = CodeLanguage(path: file.path)
  }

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
    let line = DifferenceLine(line: lines[index], language: language)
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
