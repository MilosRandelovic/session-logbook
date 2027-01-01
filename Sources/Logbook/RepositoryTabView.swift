import LogbookCore
import SwiftUI

/// An opened repository: everything in it beside the details of what is picked.
struct RepositoryTabView: View {
  let model: LogbookModel
  let tab: RepositoryTab
  let repository: RepositoryEntry
  private let preferences: UserDefaults
  @AppStorage private var storedSections: Data

  private struct Key: Equatable {
    let revision: Int
    let defaultBranch: String?
  }

  init(model: LogbookModel, tab: RepositoryTab, repository: RepositoryEntry, preferences: UserDefaults) {
    self.model = model
    self.tab = tab
    self.repository = repository
    self.preferences = preferences
    self._storedSections = AppStorage(wrappedValue: Data(), "repositoryTabSections", store: preferences)
  }

  /// The sections that were folded or unfolded, which is the same in every tab.
  private var toggledSections: Binding<Set<String>> {
    Binding {
      (try? JSONDecoder().decode(Set<String>.self, from: storedSections)) ?? []
    } set: { sections in
      if let data = try? JSONEncoder().encode(sections) { storedSections = data }
    }
  }

  var body: some View {
    SidebarLayout(preferences: preferences) {
      RepositoryTabSidebar(model: model, tab: tab, repository: repository, toggled: toggledSections)
    } detail: {
      detail.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.detailBackground)
    }.task(id: Key(revision: model.scanRevision, defaultBranch: repository.status?.defaultBranch)) {
      await tab.browser.loadReferences(of: repository, in: model.workspaces)
    }.cleanupSheet(for: model)
  }

  @ViewBuilder private var detail: some View {
    let date = model.activityEvaluationDate
    VStack(spacing: 0) {
      switch tab.detail(in: repository) {
      case .place(let place):
        DetailHeader(title: place.title, subtitle: repository.location(of: place)) {
          BadgeRow(badges: repository.badges(for: place))
          if let checkout = place.checkout { CleanUpButton(model: model, checkout: checkout, repository: repository) }
        }
        Divider()
        PlaceView(
          model: model, browser: tab.browser, preferences: preferences, repository: repository, place: place,
          sections: [.changes, .history, .comparison])
      case .session(let session):
        SessionView(session: session, repository: repository, date: date) { tab.show(.checkout($0), in: repository) }
      case .stash(let stash):
        DetailHeader(
          title: stash.message, subtitle: "Stashed \(stash.branch.map { "on \($0), " } ?? "")\(stash.createdAt.briefly(at: date))",
          symbol: "tray.and.arrow.down"
        ) {}
        Divider()
        changes(repository.readablePath(preferring: repository.path).map { .stash(stash, at: $0) }, heading: "Stashed files", at: date)
      case .tag(let tag):
        DetailHeader(
          title: tag.name, subtitle: [tag.subject, tag.createdAt?.briefly(at: date)].compactMap { $0 }.joined(separator: ", "),
          symbol: "tag"
        ) {}
        Divider()
        changes(repository.readablePath(preferring: repository.path).map { .commit(tag.commit, at: $0) }, at: date)
      case nil:
        DetailHeader(title: repository.name, subtitle: repository.path.abbreviatedPath) {}
        Divider()
        UnreadRepositoryView(repository: repository)
      }
    }
  }

  private func changes(_ source: ChangesBrowser.Source?, heading: String = "", at date: Date) -> some View {
    ChangesView(
      browser: tab.browser.picked, source: source, heading: heading, workspaces: model.workspaces, revision: model.scanRevision, date: date,
      preferences: preferences)
  }
}

extension RepositoryEntry {
  func location(of place: RepositoryPlace) -> String {
    switch place {
    case .checkout(let checkout): checkout.id == path ? "Main checkout, \(path.abbreviatedPath)" : folder(of: checkout.id)
    case .branch(let branch): branch.isRemote ? "On a remote" : "Not checked out"
    }
  }

  /// Short for a worktree kept inside the repository.
  func folder(of checkout: String) -> String {
    let root = path + "/"
    return checkout.utf8.starts(with: root.utf8)
      ? String(decoding: checkout.utf8.dropFirst(root.utf8.count), as: UTF8.self) : checkout.abbreviatedPath
  }
}

/// The sections of an opened repository, with a search over all of them.
private struct RepositoryTabSidebar: View {
  let model: LogbookModel
  @Bindable var tab: RepositoryTab
  let repository: RepositoryEntry
  @Binding var toggled: Set<String>
  @FocusState private var isListFocused: Bool

  var body: some View {
    let outline = tab.outline(of: repository)
    let selection = tab.selection(in: repository)
    VStack(spacing: 0) {
      SearchField(prompt: "Find in \(repository.name)", text: $tab.search, identifier: "repository-tab-search").padding(10)
      if outline.sections.isEmpty {
        ContentUnavailableView(
          outline.isSearching ? "Nothing Found" : "Nothing to Show", systemImage: outline.isSearching ? "magnifyingglass" : "folder"
        ).frame(maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) { ForEach(outline.sections) { section($0, of: outline, selection: selection) } }
              .padding(.horizontal, 8).padding(.bottom, 10)
          }.focusable().focusEffectDisabled().focused($isListFocused).onMoveCommand { direction in
            // A key can come again before the view was updated, so this asks for what is picked by now.
            guard let isDown = direction.isDown,
              let next = outline.neighbour(of: tab.selection(in: repository), isBelow: isDown, toggled: toggled)
            else { return }
            tab.show(next, in: repository)
            proxy.scrollTo(next)
          }
        }
      }
      ForEach(failures, id: \.self) { failure in
        Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).frame(
          maxWidth: .infinity, alignment: .leading
        ).padding(.horizontal, 14).padding(.vertical, 6)
      }
      ScanProblemRow(model: model)
    }
  }

  private var failures: [String] {
    let browser = tab.browser
    return [
      browser.branches.failure.map { "Branches couldn’t be read. \($0)" },
      browser.stashes.failure.map { "Stashes couldn’t be read. \($0)" }, browser.tags.failure.map { "Tags couldn’t be read. \($0)" },
    ].compactMap { $0 }
  }

  @ViewBuilder private func section(_ section: RepositoryOutline.Section, of outline: RepositoryOutline, selection: RepositoryOutline.Item?)
    -> some View
  {
    let isExpanded = outline.isExpanded(section, toggled: toggled)
    Button {
      toggled.formSymmetricDifference([section.id])
    } label: {
      HStack(spacing: 6) {
        DisclosureMark(isExpanded: isExpanded)
        Text(section.title).fontWeight(.semibold).lineLimit(1)
        Text("\(section.rows.count)").foregroundStyle(.secondary)
        Spacer(minLength: 0)
      }.font(.callout).padding(.horizontal, 6).frame(height: 30).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(outline.isSearching).padding(.top, 4).accessibilityLabel(section.title).accessibilityValue(
      "\(section.rows.count), \(isExpanded ? "expanded" : "collapsed")"
    ).accessibilityIdentifier("section-\(section.id)")
    if isExpanded { ForEach(section.rows) { row in rowView(row, isSelected: row.id == selection).id(row.id) } }
  }

  @ViewBuilder private func rowView(_ row: RepositoryOutline.Row, isSelected: Bool) -> some View {
    let select = {
      isListFocused = true
      tab.show(row.id, in: repository)
    }
    let date = model.activityEvaluationDate
    switch row {
    case .checkout(let checkout) where checkout.id == repository.path:
      SelectableRow(isSelected: isSelected, indentation: 20, identifier: "checkout-main", select: select) {
        SidebarRow(title: row.title, detail: "Main checkout", showsBranch: false, isSelected: isSelected) {
          Image(systemName: "folder").foregroundStyle(.secondary)
        } badges: {
          if let harness = checkout.harness(at: date) { HarnessMark(harness: harness, size: 16).help(harness.displayHarnessName) }
          BadgeRow(badges: RepositoryBadge.badges(for: checkout, in: repository))
        }
      }.contextMenu { checkoutActions(checkout) }
    case .checkout(let checkout):
      WorktreeRow(worktree: checkout, repository: repository, date: date, isSelected: isSelected, indentation: 20, select: select)
        .contextMenu { checkoutActions(checkout) }
    case .session(let session):
      SelectableRow(isSelected: isSelected, indentation: 20, identifier: "session-\(session.id)", select: select) {
        SidebarRow(title: row.title, detail: session.summary(at: date), showsBranch: false, isSelected: isSelected) {
          HarnessMark(harness: session.harness, size: 18)
        } badges: {
        }
      }
    case .branch(let branch, _):
      line(row, symbol: branch.isRemote ? "cloud" : "arrow.triangle.branch", identifier: "branch-\(branch.id)", isSelected, select) {
        if let checkout = repository.checkout(of: branch), checkout.id != repository.path {
          Text("Worktree").font(.caption).foregroundStyle(.secondary)
        } else {
          BadgeRow(badges: RepositoryBadge.badges(for: branch, in: repository))
        }
      }
    case .stash(let stash): line(row, symbol: "tray.and.arrow.down", identifier: "stash-\(stash.id)", isSelected, select) {}
    case .tag(let tag): line(row, symbol: "tag", identifier: "tag-\(tag.name)", isSelected, select) {}
    }
  }

  @ViewBuilder private func checkoutActions(_ checkout: CheckoutEntry) -> some View {
    PathActions(path: checkout.id)
    Divider()
    Button("Clean Up…") {
      model.showCleanup(
        checkout.id == repository.path
          ? .repository(repository.path) : .entry(repository: repository.path, branch: checkout.status.branch, worktreePath: checkout.id))
    }
  }

  private func line(
    _ row: RepositoryOutline.Row, symbol: String, identifier: String, _ isSelected: Bool, _ select: @escaping () -> Void,
    @ViewBuilder note: () -> some View
  ) -> some View {
    SelectableRow(isSelected: isSelected, indentation: 20, height: 28, identifier: identifier, select: select) {
      HStack(spacing: 8) {
        Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
        Text(row.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).foregroundStyle(
          isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        Spacer(minLength: 4)
        HStack(spacing: 4) { note() }.fixedSize()
      }
    }.help(row.title)
  }
}
