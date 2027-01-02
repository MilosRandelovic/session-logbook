import LogbookCore
import SwiftUI

/// The commits in which something was found that is looked for, and what the picked one changed.
struct FoundCommits: View {
  @Bindable var browser: RepositoryBrowser
  let subject: SearchSubject
  let repository: RepositoryEntry
  let place: RepositoryPlace
  let workspaces: [WorkspaceRoot]
  let revision: Int
  let date: Date
  let preferences: UserDefaults
  /// Asks about a new tag on a commit. Nil where there is no checkout to make it in.
  let startTag: ((_ commit: Commit) -> Void)?
  @FocusState private var isFocused: Bool

  private struct Key: Equatable {
    let subject: SearchSubject
    let revision: Int
  }

  private var found: HistoryMatches? { browser.matches.value(for: subject) }
  private var picked: HistoryMatches.Match? {
    found.flatMap { found in found.matches.first { $0.id == browser.pickedRow } ?? found.matches.first }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Text("Search in").foregroundStyle(.secondary)
        Picker("Search in", selection: $browser.searchScope) {
          ForEach(HistoryQuery.Scope.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("search-scope")
        Spacer()
        if found == nil, browser.matches.failure(for: subject) == nil { ProgressView().controlSize(.small) }
        Text(found?.summary ?? "").foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("search-summary")
      }.padding(.horizontal, 16).frame(height: 40)
      Divider()
      content.frame(maxWidth: .infinity, maxHeight: .infinity)
    }.environment(\.searchedText, subject.query.text).task(id: Key(subject: subject, revision: revision)) {
      await browser.loadMatches(subject, of: place, in: repository, workspaces: workspaces)
    }
  }

  @ViewBuilder private var content: some View {
    if let failure = browser.matches.failure(for: subject) {
      ContentUnavailableView("The History Couldn’t Be Searched", systemImage: "exclamationmark.triangle", description: Text(failure))
    } else if let found, found.matches.isEmpty {
      ContentUnavailableView.search(text: subject.query.text)
    } else if let found {
      SplitLayout(axis: .vertical, name: "history", initialLength: 340, range: 140...1_200, preferences: preferences) {
        commits(found).frame(maxWidth: .infinity, maxHeight: .infinity)
      } second: {
        ChangesView(
          browser: browser.picked,
          source: picked.flatMap { picked in
            repository.readablePath(preferring: place.id).map { ChangesBrowser.Source.commit(picked.id, at: $0) }
          }, workspaces: workspaces, revision: revision, date: date, preferences: preferences,
          found: picked.map { $0.contents.union($0.paths) } ?? [], inspect: { browser.inspections = [$0] }
        ).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else {
      LoadingMark()
    }
  }

  private func commits(_ found: HistoryMatches) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(found.matches) { match in
            let pick = {
              isFocused = true
              browser.pickedRow = match.id
            }
            FoundCommitRow(match: match, query: subject.query, isSelected: match.id == picked?.id, date: date, pick: pick).id(match.id)
              .contextMenu { if let startTag { Button("New Tag…") { startTag(match.commit) } } }
          }
        }
      }.movesWithArrowKeys($isFocused, in: proxy, rows: { found.matches.map(\.id) }, picked: { picked?.id }) { browser.pickedRow = $0 }
    }
  }
}

private struct FoundCommitRow: View {
  let match: HistoryMatches.Match
  let query: HistoryQuery
  let isSelected: Bool
  let date: Date
  let pick: () -> Void

  var body: some View {
    let (commit, reason) = (match.commit, match.reason(for: query))
    HStack(spacing: 12) {
      HStack(spacing: 8) {
        MarkedText(text: commit.subject).truncationMode(.tail)
        if let reason { Text(reason).font(.callout).foregroundStyle(.secondary).layoutPriority(-1) }
      }.frame(maxWidth: .infinity, alignment: .leading)
      MarkedText(text: commit.author).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
      Text(commit.authoredAt.briefly(at: date)).help(commit.authoredAt.formatted(date: .complete, time: .shortened)).frame(
        width: 96, alignment: .leading)
      Text(commit.id.prefix(7)).font(.callout.monospaced()).frame(width: 64, alignment: .leading)
    }.lineLimit(1).padding(.horizontal, 16).frame(height: 28).foregroundStyle(
      isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary)
    ).background(isSelected ? Color.accentColor.opacity(0.16) : .clear).contentShape(Rectangle()).onTapGesture(perform: pick)
      .accessibilityElement(children: .ignore).accessibilityLabel(
        [commit.subject, reason, commit.author, String(commit.id.prefix(7))].compactMap { $0 }.joined(separator: ", ")
      ).accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton).accessibilityAction { pick() }.accessibilityIdentifier(
        "found-\(commit.id)")
  }
}

extension HistoryMatches {
  var summary: String {
    let count = hasMore ? "The newest \(matches.count) commits" : matches.count.counted("commit")
    return missesContents ? "\(count), without contents, which couldn’t be searched here" : count
  }
}

extension HistoryMatches.Match {
  /// Where the text is, unless the row shows it.
  func reason(for query: HistoryQuery) -> String? {
    let isShown = [commit.subject, commit.author].contains { $0.range(of: query.text, options: [.caseInsensitive, .literal]) != nil }
    if isShown { return nil }
    if !contents.isEmpty { return "in the contents of \(contents.count.counted("file"))" }
    if !paths.isEmpty { return "in the path of \(paths.count.counted("file"))" }
    if commit.id.hasPrefix(query.text.lowercased()) { return nil }
    return query.scope == .authors ? "in the author’s address" : "in the message"
  }
}
