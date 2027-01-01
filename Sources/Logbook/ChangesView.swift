import AppKit
import LogbookCore
import SwiftUI

/// The files of a commit or a working tree, and what is different in the picked one.
struct ChangesView: View {
  let browser: ChangesBrowser
  let source: ChangesBrowser.Source?
  /// The checkout whose uncommitted changes these are. Nil for a commit.
  let checkout: CheckoutEntry?
  let workspaces: [WorkspaceRoot]
  let revision: Int
  let date: Date
  let preferences: UserDefaults

  private struct ContentsKey: Equatable {
    let source: ChangesBrowser.Source?
    let revision: Int
  }

  private struct DifferenceKey: Equatable {
    let source: ChangesBrowser.Source?
    let file: ChangedFile?
    let revision: Int
  }

  var body: some View {
    SplitLayout(axis: .horizontal, name: "files", initialLength: 300, range: 220...640, preferences: preferences) {
      files.frame(maxWidth: .infinity, maxHeight: .infinity)
    } second: {
      difference.frame(maxWidth: .infinity, maxHeight: .infinity)
    }.background(Color.detailBackground).task(id: ContentsKey(source: source, revision: source.followsFolder ? revision : 0)) {
      await browser.load(source, in: workspaces)
    }.task(
      id: DifferenceKey(
        source: browser.contents.subject, file: browser.file, revision: browser.contents.subject.followsFolder ? revision : 0)
    ) { await browser.loadDifference(in: workspaces) }
  }

  @ViewBuilder private var files: some View {
    if let failure = browser.contents.failure {
      ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
    } else if let contents = browser.contents.value {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 1) {
          if let commit = contents.commit { CommitMessage(commit: commit, date: date) } else { workingTreeHeading(contents.files.count) }
          ForEach(contents.files) { file in
            ChangedFileRow(file: file, isSelected: browser.file?.id == file.id) { browser.pickedFile = file.id }
          }
        }.padding(8)
      }
    } else {
      Color.clear
    }
  }

  private func workingTreeHeading(_ count: Int) -> some View {
    HStack {
      Text(checkout?.branchName ?? "").fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
      Spacer()
      Text(count == 1 ? "1 file" : "\(count) files").foregroundStyle(.secondary)
    }.font(.callout).padding(.horizontal, 6).padding(.vertical, 6)
  }

  private var difference: some View {
    VStack(spacing: 0) {
      if let checkout, let harness = checkout.harness, checkout.isActive(at: date) {
        HStack(spacing: 8) {
          HarnessMark(harness: harness, size: 20).accessibilityHidden(true)
          Text("\(Text(harness.displayHarnessName).fontWeight(.semibold)) is working here")
          Spacer()
        }.padding(.horizontal, 14).frame(height: 40)
        Divider()
      }
      if let file = browser.file { DifferenceView(file: file, difference: browser.difference) } else { Color.clear }
    }
  }
}

private extension ChangesBrowser.Source? {
  /// A commit never changes, while a folder has to be read again.
  var followsFolder: Bool { if case .workingTree = self { true } else { false } }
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

private struct ChangedFileRow: View {
  let file: ChangedFile
  let isSelected: Bool
  let select: () -> Void

  var body: some View {
    HStack(spacing: 7) {
      Text(file.kind.letter).font(.callout.weight(.semibold).monospaced()).foregroundStyle(file.kind.color).frame(width: 14)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 7) {
          Text(file.name).fixedSize()
          Text(file.folder).font(.callout).foregroundStyle(.secondary).truncationMode(.head).frame(
            minWidth: 50, idealWidth: 50, maxWidth: .infinity, alignment: .leading)
        }
        Text(file.name).truncationMode(.middle)
      }.lineLimit(1)
      Spacer(minLength: 4)
      if let lines = file.lines { LineCounts(lines: lines) }
    }.padding(.horizontal, 6).frame(height: 26).background(
      isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6)
    ).contentShape(Rectangle()).onTapGesture(perform: select).help(file.previousPath.map { "\($0) → \(file.path)" } ?? file.path)
      .accessibilityElement(children: .ignore).accessibilityLabel("\(file.path), \(file.kind.name)").accessibilityAddTraits(
        isSelected ? [.isButton, .isSelected] : .isButton
      ).accessibilityAction { select() }.accessibilityIdentifier("file-\(file.path)")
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
  /// Git ends the path of a new folder with a slash.
  var name: String { path.split(separator: "/").last.map(String.init) ?? path }
  var folder: String { (path as NSString).deletingLastPathComponent }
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
  var color: Color {
    switch self {
    case .added, .untracked, .copied: .green
    case .modified, .renamed, .typeChanged: .orange
    case .deleted, .conflicted: .red
    }
  }
}

private struct DifferenceView: View {
  let file: ChangedFile
  let difference: Loader<ChangesBrowser.FileSubject, FileDifference>

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(file.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        Text(file.folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        Spacer()
        if let lines = file.lines { LineCounts(lines: lines) }
      }.padding(.horizontal, 14).frame(height: 38)
      if let failure = difference.failure {
        ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
      } else {
        switch difference.value {
        case .text(let hunks) where hunks.isEmpty: note("Only its name or permissions changed.")
        case .text(let hunks): HunkList(hunks: hunks)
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
  let hunks: [FileDifference.Hunk]

  private struct Row: Identifiable {
    enum Kind {
      case heading(FileDifference.Hunk)
      case line(FileDifference.Line)
      case end
    }
    let id: Int
    let kind: Kind
  }

  private var rows: [Row] {
    hunks.flatMap { hunk in [Row.Kind.heading(hunk)] + hunk.lines.map(Row.Kind.line) + [.end] }.enumerated().map {
      Row(id: $0.offset, kind: $0.element)
    }
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(rows) { row in
          switch row.kind {
          case .heading(let hunk): heading(hunk)
          case .line(let line): DifferenceLine(line: line).modifier(HunkEdge())
          case .end:
            UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7).stroke(Color(nsColor: .separatorColor)).frame(height: 8)
              .mask(alignment: .bottom) { Rectangle().padding(.top, 1).padding([.horizontal, .bottom], -1) }.padding(.bottom, 12)
          }
        }
      }.padding(.horizontal, 14)
    }
  }

  private func heading(_ hunk: FileDifference.Hunk) -> some View {
    HStack {
      Text(hunk.title).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
      Spacer()
      Button("Copy") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hunk.patchText, forType: .string)
      }.controlSize(.small)
    }.padding(.horizontal, 10).frame(height: 32).background(
      Color(nsColor: .underPageBackgroundColor).opacity(0.5), in: UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7)
    ).overlay { UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7).stroke(Color(nsColor: .separatorColor)) }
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
  /// Where the lines are, when Git has no name for the part of the file they are in.
  var title: String {
    if !heading.isEmpty { return heading }
    let numbers = lines.compactMap { $0.newNumber ?? $0.oldNumber }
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
