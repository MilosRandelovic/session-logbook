import LogbookCore
import SwiftUI

/// The commits of a repository with their graph, above what the picked one changed.
struct HistoryView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let place: RepositoryPlace
  /// The checkout that actions change. For a branch without one it is the checkout that was shown last, or the main one.
  let actingOn: CheckoutEntry?
  let preferences: UserDefaults
  let checksRunner: (_ checkout: CheckoutEntry) -> (() -> Void)?
  /// The commit that is to get a tag.
  @State private var tagged: Commit?

  private var workspaces: [WorkspaceRoot] { model.workspaces }
  private var revision: Int { model.scanRevision }
  private var date: Date { model.activityEvaluationDate }

  private struct HistoryKey: Equatable {
    let history: RepositoryBrowser.Subject
    let tips: [String]
    let limit: Int
    let revision: Int
  }

  var body: some View {
    Group {
      if let query = browser.query {
        FoundCommits(
          browser: browser, subject: .init(history: RepositoryBrowser.historySubject(of: place, in: repository), query: query),
          repository: repository, place: place, workspaces: workspaces, revision: revision, date: date, preferences: preferences,
          startTag: startTag)
      } else {
        history
      }
    }.sheet(item: $tagged) { commit in
      if let actingOn {
        NewTagForm(
          browser: browser, editor: editor, repository: repository, checkout: actingOn, commit: commit, model: model,
          close: { tagged = nil })
      }
    }
  }

  private var startTag: ((_ commit: Commit) -> Void)? { actingOn == nil ? nil : { tagged = $0 } }

  private var history: some View {
    let subject = RepositoryBrowser.historySubject(of: place, in: repository)
    let table = browser.history.value(for: subject).map { HistoryTable(history: $0, of: place, in: repository) }
    let row = table.flatMap(picked)
    return SplitLayout(axis: .vertical, name: "history", initialLength: 340, range: 140...1_200, preferences: preferences) {
      Group {
        if let failure = browser.history.failure(for: subject) {
          ContentUnavailableView("History Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
        } else if let table, table.rows.isEmpty {
          ContentUnavailableView("No Commits Yet", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
        } else if let table {
          HistoryRows(
            table: table, place: place.id, selection: row?.id, showsCheckouts: !repository.worktrees.isEmpty, date: date,
            select: { browser.pickedRow = $0 }, picked: { picked(in: table)?.id }, showMore: browser.showMoreHistory, startTag: startTag)
        } else {
          Color.clear
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
    } second: {
      Group {
        if let table, !table.rows.isEmpty, row == nil, let reason = table.missingCommit(of: place) {
          ContentUnavailableView(
            "No Commit Selected", systemImage: "point.topleft.down.to.point.bottomright.curvepath", description: Text(reason))
        } else {
          changes(of: row)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }.task(id: HistoryKey(history: subject, tips: repository.historyTips(of: place), limit: browser.historyLimit, revision: revision)) {
      await browser.loadHistory(of: place, in: repository, workspaces: workspaces)
    }
  }

  private func picked(in table: HistoryTable) -> HistoryTable.Row? {
    table.rows.first { $0.id == browser.pickedRow } ?? table.initialRow(for: place)
  }

  @ViewBuilder private func changes(of row: HistoryTable.Row?) -> some View {
    let source: ChangesBrowser.Source? =
      switch row {
      case .uncommitted(let checkout, _): .workingTree(checkout.id)
      case .commit(let commit, _): repository.readablePath(preferring: place.id).map { .commit(commit.id, at: $0) }
      case nil: nil
      }
    let changed: CheckoutEntry? = if case .uncommitted(let checkout, _) = row { checkout } else { nil }
    let view = ChangesView(
      browser: browser.picked, source: source, checkout: changed, isMainCheckout: changed?.id == repository.path, editor: editor,
      workspaces: workspaces, revision: revision, date: date, preferences: preferences,
      workingBar: changed.map { WorkingBar(checkout: $0, date: date, runChecks: checksRunner($0)) }, inspect: { browser.inspections = [$0] }
    )
    if let changed, changed.id != actingOn?.id {
      // What is staged or discarded in another checkout is undone there.
      view.feedback(of: changed, in: repository, model: model, browser: browser, editor: editor)
    } else {
      view
    }
  }
}

private struct HistoryRows: View {
  let table: HistoryTable
  /// Another one brings its own newest row into view. A scan that adds a row leaves the list where it is.
  let place: RepositoryPlace.ID
  let selection: HistoryTable.Row.ID?
  let showsCheckouts: Bool
  let date: Date
  let select: (_ row: HistoryTable.Row.ID) -> Void
  /// The selection by now, which can be newer than the one this was drawn with.
  let picked: () -> HistoryTable.Row.ID?
  let showMore: () -> Void
  /// Asks about a new tag on a commit. Nil where there is no checkout to make it in.
  let startTag: ((_ commit: Commit) -> Void)?
  @FocusState private var isFocused: Bool

  private var graphWidth: CGFloat { max(60, CommitGraphView.width(lanes: min(table.graph.laneCount, 12))) }

  var body: some View {
    VStack(spacing: 0) {
      columns {
        Text("Graph")
      } description: {
        Text("Description")
      } person: {
        Text(showsCheckouts ? "Checked out in" : "Author")
      } date: {
        Text("Date")
      } commit: {
        Text("Commit")
      }.font(.callout.weight(.medium)).foregroundStyle(.secondary).frame(height: 27)
      Divider()
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array(table.rows.enumerated()), id: \.element.id) { index, row in
              rowView(row, graph: table.graph.rows[index]).id(row.id)
            }
            if table.hasMore {
              // Coming into view is what asks for older commits. The count makes it a new view each time.
              ProgressView().controlSize(.small).frame(height: 30).id("more-\(table.rows.count)").onAppear(perform: showMore)
            }
          }
        }.movesWithArrowKeys($isFocused, in: proxy, rows: { table.rows.map(\.id) }, picked: picked, pick: select).onChange(
          of: place, initial: true
        ) { if let selection { proxy.scrollTo(selection, anchor: .center) } }
      }
    }
  }

  private func rowView(_ row: HistoryTable.Row, graph: CommitGraph.Row) -> some View {
    let isSelected = row.id == selection
    let pick = {
      isFocused = true
      select(row.id)
    }
    return columns {
      CommitGraphView(row: graph, isCommitted: row.isCommitted)
    } description: {
      description(row)
    } person: {
      person(row)
    } date: {
      Text(row.authoredAt?.briefly(at: date) ?? "Now").help(row.authoredAt?.formatted(date: .complete, time: .shortened) ?? "")
    } commit: {
      if case .commit(let commit, _) = row { Text(commit.id.prefix(7)).font(.callout.monospaced()) }
    }.lineLimit(1).frame(height: CommitGraphView.rowHeight).foregroundStyle(
      isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary)
    ).background(isSelected ? Color.accentColor.opacity(0.16) : .clear).contentShape(Rectangle()).onTapGesture(perform: pick)
      .accessibilityElement(children: .ignore).accessibilityLabel(row.spokenText).accessibilityAddTraits(
        isSelected ? [.isButton, .isSelected] : .isButton
      ).accessibilityAction { pick() }.accessibilityIdentifier("history-\(row.id)").contextMenu {
        if case .commit(let commit, _) = row, let startTag { Button("New Tag…") { startTag(commit) } }
      }
  }

  @ViewBuilder private func description(_ row: HistoryTable.Row) -> some View {
    switch row {
    case .uncommitted(_, let count): Text(count.counted("uncommitted change")).fontWeight(.semibold)
    case .commit(let commit, _):
      let (shown, others) = commit.shownReferences
      HStack(spacing: 5) {
        ForEach(shown, id: \.self) { ReferenceTag(reference: $0) }
        if !others.isEmpty {
          Text("+\(others.count)").font(.caption.weight(.medium)).foregroundStyle(.secondary).help(
            others.map(\.name).joined(separator: "\n"))
        }
        Text(commit.subject).truncationMode(.tail)
      }
    }
  }

  @ViewBuilder private func person(_ row: HistoryTable.Row) -> some View {
    switch row {
    case .uncommitted(let checkout, _) where showsCheckouts: checkouts([checkout])
    case .commit(_, let places) where showsCheckouts: checkouts(places)
    case .commit(let commit, _): Text(commit.author).foregroundStyle(.secondary)
    case .uncommitted: EmptyView()
    }
  }

  private func checkouts(_ places: [CheckoutEntry]) -> some View {
    HStack(spacing: 5) {
      if let first = places.first {
        if let harness = first.harness(at: date) {
          HarnessMark(harness: harness, size: 16)
        } else {
          Image(systemName: "folder").imageScale(.small)
        }
        Text(first.branchName).fontWeight(.semibold).truncationMode(.middle)
        if places.count > 1 { Text("+\(places.count - 1)").foregroundStyle(.secondary) }
      }
    }.help(places.map { "\($0.branchName) in \($0.id.abbreviatedPath)" }.joined(separator: "\n"))
  }

  private func columns(
    @ViewBuilder graph: () -> some View, @ViewBuilder description: () -> some View, @ViewBuilder person: () -> some View,
    @ViewBuilder date: () -> some View, @ViewBuilder commit: () -> some View
  ) -> some View {
    // Each in a stack, because a cell without content would otherwise give up its width and move the ones after it.
    HStack(spacing: 12) {
      ZStack { graph() }.frame(width: graphWidth, alignment: .leading).clipped()
      ZStack { description() }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
      ZStack { person() }.frame(width: showsCheckouts ? 180 : 130, alignment: .leading)
      ZStack { date() }.frame(width: 96, alignment: .leading)
      ZStack { commit() }.frame(width: 64, alignment: .leading)
    }.padding(.horizontal, 12)
  }
}

extension HistoryTable.Row {
  var isCommitted: Bool { if case .commit = self { true } else { false } }
  var authoredAt: Date? { if case .commit(let commit, _) = self { commit.authoredAt } else { nil } }
  var spokenText: String {
    switch self {
    case .uncommitted(let checkout, let count): "\(count.counted("uncommitted change")) in \(checkout.branchName)"
    case .commit(let commit, let checkouts):
      ([commit.subject, commit.author, String(commit.id.prefix(7))] + checkouts.map { "checked out in \($0.branchName)" }).joined(
        separator: ", ")
    }
  }
}

extension Commit {
  /// Branches first. A commit can have so many tags that no room would be left for what it is about.
  var shownReferences: (shown: [Reference], others: [Reference]) {
    let sorted = [Reference.Kind.branch, .remoteBranch, .tag].flatMap { kind in references.filter { $0.kind == kind } }
    return (Array(sorted.prefix(3)), Array(sorted.dropFirst(3)))
  }
}

private struct ReferenceTag: View {
  let reference: Commit.Reference

  private var color: Color {
    switch reference.kind {
    case .branch: .blue
    case .remoteBranch: .secondary
    case .tag: .orange
    }
  }

  var body: some View {
    HStack(spacing: 3) {
      if reference.kind == .tag { Image(systemName: "tag").imageScale(.small) }
      Text(reference.name).lineLimit(1).truncationMode(.middle)
    }.font(.caption.weight(.medium)).foregroundStyle(color).padding(.horizontal, 6).padding(.vertical, 1).background(
      color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4)
    ).frame(maxWidth: 180).fixedSize()
  }
}

/// One row of the graph. Rows touch each other, so that the lines continue from one into the next.
struct CommitGraphView: View {
  let row: CommitGraph.Row
  let isCommitted: Bool
  static let rowHeight: CGFloat = 26
  private static let laneWidth: CGFloat = 14
  private static let colors: [Color] = [.blue, .green, .purple, .orange, .pink, .teal, .brown, .indigo]

  static func width(lanes: Int) -> CGFloat { CGFloat(lanes) * laneWidth + 6 }

  var body: some View {
    Canvas { context, size in
      let middle = size.height / 2
      for line in row.above { stroke(line, fromEdge: 0, toMiddle: middle, in: context) }
      for line in row.below { stroke(line, fromEdge: size.height, toMiddle: middle, in: context) }
      let dot = Path(ellipseIn: CGRect(x: Self.x(row.lane) - 4.5, y: middle - 4.5, width: 9, height: 9))
      if isCommitted {
        context.fill(dot, with: .color(Self.color(row.color)))
      } else {
        // An opaque middle, so that the line doesn’t show through what isn’t a commit yet.
        context.fill(dot, with: .color(Color(nsColor: .controlBackgroundColor)))
        context.stroke(dot, with: .color(Self.color(row.color)), style: StrokeStyle(lineWidth: 1.6, dash: [2, 1.6]))
      }
    }.frame(height: Self.rowHeight).accessibilityHidden(true)
  }

  private func stroke(_ line: CommitGraph.Line, fromEdge edge: CGFloat, toMiddle middle: CGFloat, in context: GraphicsContext) {
    let start = CGPoint(x: Self.x(line.edgeLane), y: edge)
    let end = CGPoint(x: Self.x(line.middleLane), y: middle)
    var path = Path()
    path.move(to: start)
    if start.x == end.x {
      path.addLine(to: end)
    } else {
      path.addCurve(to: end, control1: CGPoint(x: start.x, y: middle), control2: CGPoint(x: (start.x + end.x) / 2, y: middle))
    }
    context.stroke(path, with: .color(Self.color(line.color)), lineWidth: 1.8)
  }

  private static func x(_ lane: Int) -> CGFloat { CGFloat(lane) * laneWidth + 8 }
  private static func color(_ index: Int) -> Color { colors[index % colors.count] }
}
