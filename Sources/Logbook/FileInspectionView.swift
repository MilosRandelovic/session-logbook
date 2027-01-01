import LogbookCore
import SwiftUI

/// One file, either with the commit each of its lines comes from or with all the commits that changed it.
struct FileInspectionView: View {
  enum Section: String, CaseIterable { case blame = "Blame", history = "History of This File" }

  let browser: RepositoryBrowser
  let inspection: FileInspection
  let repository: RepositoryEntry
  let workspaces: [WorkspaceRoot]
  let revision: Int
  let date: Date
  let preferences: UserDefaults
  @State private var section = Section.blame

  /// Only the file in the folder changes.
  private struct Key: Equatable {
    let section: Section
    let revision: Int
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Button("Back", systemImage: "chevron.left") { _ = browser.inspections.popLast() }.labelStyle(.iconOnly).keyboardShortcut(
          .cancelAction
        ).help("Back").accessibilityIdentifier("close-inspection")
        Text(inspection.file.path.pathComponents.last ?? "").fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        Text(subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).accessibilityIdentifier("inspected-version")
        Spacer()
        Picker("View", selection: $section) { ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
          .labelsHidden().fixedSize().accessibilityIdentifier("inspection-section")
      }.padding(.horizontal, 16).frame(height: 44)
      Divider()
      switch section {
      case .blame:
        BlameView(
          result: browser.blame.value(for: inspection), failure: browser.blame.failure(for: inspection), path: inspection.file.path,
          date: date
        ) {
          browser.inspections.append(.init(file: $0, checkout: inspection.checkout))
        } show: {
          browser.show(commit: $0)
        }
      case .history:
        FileHistoryView(browser: browser, inspection: inspection, workspaces: workspaces, date: date, preferences: preferences) {
          browser.show(commit: $0)
        }
      }
    }.background(Color.detailBackground).task(id: Key(section: section, revision: inspection.file.commit == nil ? revision : 0)) {
      switch section {
      case .blame: await browser.loadBlame(inspection, in: workspaces)
      case .history: await browser.loadHistory(of: inspection, from: head, in: workspaces)
      }
    }
  }

  private var head: String { repository.checkouts.first { $0.id == inspection.checkout }?.status.head ?? "HEAD" }

  private var subtitle: String {
    let version = inspection.file.commit.map { "as of \($0.prefix(7))" } ?? "as of now"
    let folder = inspection.file.path.pathComponents.dropLast().joined(separator: "/")
    return folder.isEmpty ? version : "\(folder), \(version)"
  }
}

private struct BlameView: View {
  let result: BlameResult?
  let failure: String?
  let path: String
  let date: Date
  let inspect: (_ file: FileVersion) -> Void
  let show: (_ commit: String) -> Void
  /// The first line of the picked section.
  @State private var picked: Int?
  @FocusState private var isFocused: Bool

  private struct Row: Identifiable {
    let section: Blame.Section
    let offset: Int
    var id: Int { section.firstLine + offset }
  }

  var body: some View {
    if let failure {
      ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure)).frame(
        maxHeight: .infinity)
    } else {
      switch result {
      case .text(let blame) where blame.sections.isEmpty: note("This file is empty.")
      case .text(let blame): lines(blame)
      case .binary: note("This file isn’t text, so it has no lines.")
      case .tooLarge: note("This file is too large to show.")
      case nil: Color.clear
      }
    }
  }

  private func note(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }

  private func lines(_ blame: Blame) -> some View {
    let origin = blame.sections.first { $0.id == picked }?.origin
    let language = CodeLanguage(path: path)
    return VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(blame.sections.flatMap { section in section.lines.indices.map { Row(section: section, offset: $0) } }) { row in
              line(row, isPicked: row.section.origin == origin, language: language)
            }
          }
        }.movesWithArrowKeys($isFocused, in: proxy, rows: { blame.sections.map(\.id) }, picked: { picked }) { picked = $0 }
      }
      if let origin {
        Divider()
        actions(for: origin)
      }
    }
  }

  private func line(_ row: Row, isPicked: Bool, language: CodeLanguage?) -> some View {
    let pick = {
      isFocused = true
      picked = row.section.id
    }
    return HStack(spacing: 0) {
      Rectangle().fill(isPicked ? Color.accentColor : Color(nsColor: .separatorColor)).frame(width: 3)
      description(row, isPicked: isPicked).padding(.horizontal, 10).frame(width: 280, alignment: .leading)
      Divider()
      Text("\(row.id)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
      MarkedText(text: row.section.lines[row.offset], language: language).font(.system(size: 12, design: .monospaced)).lineLimit(1).padding(
        .leading, 12
      ).frame(maxWidth: .infinity, alignment: .leading)
    }.frame(height: 21).background(isPicked ? Color.accentColor.opacity(0.12) : .clear).overlay(alignment: .top) {
      if row.offset == 0, row.id > 1 { Divider() }
    }.contentShape(Rectangle()).onTapGesture(perform: pick).help(row.section.lines[row.offset]).accessibilityElement(children: .ignore)
      .accessibilityLabel(row.section.lines[row.offset]).accessibilityValue(row.section.origin.title).accessibilityAddTraits(
        isPicked ? [.isButton, .isSelected] : .isButton
      ).accessibilityAction { pick() }.accessibilityIdentifier("blame-\(row.id)")
  }

  /// The first line of a section names the commit, and the second one says whose it is.
  @ViewBuilder private func description(_ row: Row, isPicked: Bool) -> some View {
    let origin = row.section.origin
    if row.offset == 0 {
      HStack {
        Text(origin.title).fontWeight(.medium).foregroundStyle(isPicked ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        Spacer(minLength: 6)
        if row.section.lines.count == 1, origin.commit != nil {
          Text(origin.authoredAt.briefly(at: date)).font(.callout).foregroundStyle(.secondary).fixedSize()
        }
      }.lineLimit(1)
    } else if row.offset == 1, origin.commit != nil {
      Text(origin.details(at: date)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
    } else {
      Color.clear
    }
  }

  private func actions(for origin: Blame.Origin) -> some View {
    HStack(spacing: 10) {
      Text(origin.title).fontWeight(.semibold).lineLimit(1)
      if origin.commit != nil { Text(origin.details(at: date)).foregroundStyle(.secondary).lineLimit(1) }
      Spacer()
      Button(origin.commit == nil ? "Blame Without These Changes" : "Blame Before This Commit") {
        if let previous = origin.previous { inspect(previous) }
      }.disabled(origin.previous == nil).help(
        origin.previous == nil ? "This commit added the file" : "Show where the lines came from before"
      ).accessibilityIdentifier("blame-before")
      if let commit = origin.commit { Button("Show Commit") { show(commit) }.accessibilityIdentifier("show-commit") }
    }.padding(.horizontal, 16).frame(height: 44).background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
  }
}

private extension Blame.Origin {
  var title: String { commit == nil ? "Not committed yet" : subject }
  func details(at date: Date) -> String { "\(author), \(authoredAt.briefly(at: date)), \(commit?.prefix(7) ?? "")" }
}

private struct FileHistoryView: View {
  let browser: RepositoryBrowser
  let inspection: FileInspection
  let workspaces: [WorkspaceRoot]
  let date: Date
  let preferences: UserDefaults
  let show: (_ commit: String) -> Void
  @State private var pickedCommit: String?
  @FocusState private var isFocused: Bool

  private var commits: [CommitWithFiles]? { browser.fileHistory.value(for: inspection) }
  private var picked: CommitWithFiles? { commits?.first { $0.id == pickedCommit } ?? commits?.first }
  private var change: FileChange? {
    picked.flatMap { picked in picked.files.first.map { FileChange(commit: picked.id, file: $0, checkout: inspection.checkout) } }
  }

  var body: some View {
    Group {
      if let failure = browser.fileHistory.failure(for: inspection) {
        ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
      } else if let commits, commits.isEmpty {
        ContentUnavailableView("No Commits Yet", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
      } else if let commits {
        SplitLayout(axis: .horizontal, name: "files", initialLength: 300, range: 220...640, preferences: preferences) {
          list(commits).frame(maxWidth: .infinity, maxHeight: .infinity)
        } second: {
          difference.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      } else {
        Color.clear
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: change) { await browser.loadDifference(change, in: workspaces) }
  }

  private func list(_ commits: [CommitWithFiles]) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 1) {
          ForEach(commits) { item in
            row(item.commit, isSelected: item.id == picked?.id) {
              isFocused = true
              pickedCommit = item.id
            }.id(item.id)
          }
        }.padding(8)
      }.movesWithArrowKeys($isFocused, in: proxy, rows: { commits.map(\.id) }, picked: { picked?.id }) { pickedCommit = $0 }.onKeyPress(
        .return
      ) {
        guard let picked else { return .ignored }
        show(picked.id)
        return .handled
      }
    }
  }

  private func row(_ commit: Commit, isSelected: Bool, pick: @escaping () -> Void) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(commit.subject).fontWeight(.medium)
      Text("\(commit.author), \(commit.authoredAt.briefly(at: date)), \(String(commit.id.prefix(7)))").font(.callout).foregroundStyle(
        .secondary)
    }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).background(
      isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6)
    ).contentShape(Rectangle()).onTapGesture(perform: pick).help(commit.subject).contextMenu { Button("Show Commit") { show(commit.id) } }
      .accessibilityElement(children: .combine).accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction { pick() }.accessibilityIdentifier("file-commit-\(commit.id)")
  }

  @ViewBuilder private var difference: some View {
    if let change {
      DifferenceView(file: change.file, subject: change, difference: browser.fileDifference, isBusy: false, edit: nil)
    } else {
      Color.clear
    }
  }
}
