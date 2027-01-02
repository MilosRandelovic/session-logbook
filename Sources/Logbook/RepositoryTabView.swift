import LogbookCore
import SwiftUI

/// An opened repository: everything in it beside the details of what is picked.
struct RepositoryTabView: View {
  let model: LogbookModel
  let tab: RepositoryTab
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  private let preferences: UserDefaults
  @AppStorage private var storedSections: Data
  @State private var newBranch: NewBranchRequest?

  private struct Key: Equatable {
    let revision: Int
    let defaultBranch: String?
  }

  init(model: LogbookModel, tab: RepositoryTab, editor: CheckoutEditor, repository: RepositoryEntry, preferences: UserDefaults) {
    self.model = model
    self.tab = tab
    self.editor = editor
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
      RepositoryTabSidebar(
        model: model, tab: tab, repository: repository, toggled: toggledSections, startBranch: { newBranch = NewBranchRequest(start: $0) },
        branchActions: branchActions, tagActions: tagActions)
    } detail: {
      detail.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.detailBackground)
    }.task(id: Key(revision: model.scanRevision, defaultBranch: repository.status?.defaultBranch)) {
      await tab.browser.loadReferences(of: repository, in: model.workspaces)
    }.cleanupSheet(for: model).sheet(item: $newBranch) { request in
      if let checkout = tab.checkout(in: repository) {
        NewBranchForm(browser: tab.browser, editor: editor, repository: repository, checkout: checkout, model: model, start: request.start)
        { newBranch = nil }
      }
    }
  }

  @ViewBuilder private func branchActions(_ branch: Branch) -> some View {
    if let checkout = tab.checkout(in: repository) {
      BranchActions(
        model: model, editor: editor, repository: repository, branch: branch,
        branches: tab.browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) ?? [], checkout: checkout,
        show: { tab.show(.checkout($0), in: repository) }, startBranch: { newBranch = NewBranchRequest(start: $0) })
    }
  }

  @ViewBuilder private func tagActions(_ tag: Tag) -> some View {
    withTagEditing { perform in
      TagActions(
        tag: tag, remote: tab.browser.tags.value(for: RepositoryBrowser.repositorySubject(of: repository))?.remote, perform: perform)
      if tag.difference == .onlyHere { DeleteTagButton(tag: tag, perform: perform) }
    }
  }

  @ViewBuilder private func withTagEditing(@ViewBuilder _ content: (_ perform: @escaping (CheckoutAction) -> Void) -> some View)
    -> some View
  {
    if let checkout = tab.checkout(in: repository) {
      content { editor.request($0, protection: nil, in: checkout.id, of: model.workspaces) }.disabled(editor[checkout.id].isWorking)
    }
  }

  @ViewBuilder private var detail: some View {
    let date = model.activityEvaluationDate
    VStack(spacing: 0) {
      switch tab.detail(in: repository) {
      case .place(let place):
        DetailHeader(title: place.title, subtitle: repository.location(of: place)) {
          switch place {
          case .checkout(let checkout):
            CheckoutToolbar(model: model, browser: tab.browser, editor: editor, repository: repository, checkout: checkout).id(checkout.id)
          case .branch(let branch):
            BadgeRow(badges: repository.badges(for: place))
            Menu("Actions") { branchActions(branch) }.fixedSize().accessibilityIdentifier("branch-actions")
          }
        }
        Divider()
        PlaceView(
          model: model, browser: tab.browser, editor: editor, preferences: preferences, repository: repository, place: place,
          actingOn: tab.checkout(in: repository), isInOwnTab: true, show: { tab.show(.checkout($0), in: repository) })
      case .session(let session):
        withFeedback(SessionView(session: session, repository: repository, date: date) { tab.show(.checkout($0), in: repository) })
      case .stash(let stash):
        DetailHeader(
          title: stash.message, subtitle: "Stashed \(stash.branch.map { "on \($0), " } ?? "")\(stash.createdAt.briefly(at: date))",
          symbol: "tray.and.arrow.down"
        ) { stashActions(stash) }
        Divider()
        withFeedback(
          changes(repository.readablePath(preferring: repository.path).map { .stash(stash, at: $0) }, heading: "Stashed files", at: date))
      case .tag(let tag):
        let list = tab.browser.tags.value(for: RepositoryBrowser.repositorySubject(of: repository))
        DetailHeader(title: tag.name, subtitle: tab.browser.summary(of: tag, in: repository, remote: list?.remote, at: date), symbol: "tag")
        { withTagEditing { TagActions(tag: tag, remote: list?.remote, perform: $0).fixedSize() } }
        Divider()
        if case .moved = tag.difference, let remote = list?.remote {
          withFeedback(MovedTagView(model: model, browser: tab.browser, repository: repository, tag: tag, remote: remote))
        } else {
          withFeedback(
            VStack(spacing: 0) {
              if let note = list?.note(on: tag, at: date) { TagNote(text: note, isWarning: tag.difference == .deleted) }
              changes(repository.readablePath(preferring: repository.path).map { .commit(tag.commit, at: $0) }, at: date)
            })
        }
      case nil:
        DetailHeader(title: repository.name, subtitle: repository.path.abbreviatedPath) {}
        Divider()
        UnreadRepositoryView(model: model, editor: editor, repository: repository)
      }
    }
  }

  /// The sidebar can make a branch or a worktree whatever is shown.
  private func withFeedback(_ content: some View) -> some View {
    content.feedback(of: tab.checkout(in: repository), in: repository, model: model, browser: tab.browser, editor: editor)
  }

  @ViewBuilder private func stashActions(_ stash: Stash) -> some View {
    if let checkout = tab.checkout(in: repository) {
      let perform = { (action: CheckoutAction) in
        editor.perform(action, in: checkout.id, of: model.workspaces) { _ in
          tab.browser.section = .changes
          tab.show(.checkout(checkout.id), in: repository)
        }
        return
      }
      Group {
        Button("Delete") { perform(.delete(stash)) }.accessibilityIdentifier("delete-stash")
        Button("Apply and Delete") { perform(.apply(stash, deleting: true)) }.accessibilityIdentifier("apply-and-delete-stash")
        Button("Apply to \(checkout.branchName)") { perform(.apply(stash, deleting: false)) }.buttonStyle(.borderedProminent)
          .accessibilityIdentifier("apply-stash")
      }.disabled(editor[checkout.id].isWorking).fixedSize()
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
  func folder(of checkout: String) -> String { checkout.path(below: path) ?? checkout.abbreviatedPath }
}

/// The sections of an opened repository, with a search over all of them.
private struct RepositoryTabSidebar<BranchMenu: View, TagMenu: View>: View {
  let model: LogbookModel
  @Bindable var tab: RepositoryTab
  let repository: RepositoryEntry
  @Binding var toggled: Set<String>
  /// Asks about a new branch, which starts at this one.
  let startBranch: (_ start: Branch.Reference?) -> Void
  @ViewBuilder let branchActions: (_ branch: Branch) -> BranchMenu
  @ViewBuilder let tagActions: (_ tag: Tag) -> TagMenu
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
          }.movesWithArrowKeys($isListFocused, in: proxy) {
            outline.visibleItems(toggled: toggled)
          } picked: {
            tab.selection(in: repository)
          } pick: {
            tab.show($0, in: repository)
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

  private var tags: TagList? { tab.browser.tags.value(for: RepositoryBrowser.repositorySubject(of: repository)) }

  private var failures: [String] {
    let (browser, subject) = (tab.browser, RepositoryBrowser.repositorySubject(of: repository))
    return [
      browser.branches.failure(for: subject).map { "Branches couldn’t be read. \($0)" },
      browser.stashes.failure(for: subject).map { "Stashes couldn’t be read. \($0)" },
      browser.tags.failure(for: subject).map { "Tags couldn’t be read. \($0)" },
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
        if section.differing > 0 { BadgeCapsule(text: "\(section.differing) differ", color: .orange) }
      }.font(.callout).padding(.horizontal, 6).frame(height: 30).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(outline.isSearching).padding(.top, 4).accessibilityLabel(section.title).accessibilityValue(
      ["\(section.rows.count)", section.differing > 0 ? "\(section.differing) differ" : nil, isExpanded ? "expanded" : "collapsed"]
        .compactMap { $0 }.joined(separator: ", ")
    ).accessibilityIdentifier("section-\(section.id)").overlay(alignment: .trailing) {
      if section.id == "checkouts" || section.id == "branches" {
        Button("New Branch", systemImage: "plus") { startBranch(nil) }.labelStyle(.iconOnly).buttonStyle(.borderless).help(
          "Make a new branch, in a worktree of its own or here"
        ).padding(.trailing, 8).padding(.top, 4).accessibilityIdentifier("new-branch-\(section.id)")
      }
    }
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
        SidebarRow(
          title: row.title,
          detail: "Main checkout"
            + (model.reviews.openRequest(of: repository.claims(on: .checkout(checkout))) != nil ? ", review requested" : ""),
          showsBranch: false, isSelected: isSelected
        ) {
          Image(systemName: "folder").foregroundStyle(.secondary)
        } badges: {
          if let harness = checkout.harness(at: date) { HarnessMark(harness: harness, size: 16).help(harness.displayHarnessName) }
          BadgeRow(badges: RepositoryBadge.badges(for: checkout, in: repository))
        }
      }.contextMenu { checkoutActions(checkout) }
    case .checkout(let checkout):
      WorktreeRow(
        worktree: checkout, repository: repository, date: date, isSelected: isSelected,
        askingHarness: model.reviews.askingHarness(among: repository.claims(on: .checkout(checkout))), indentation: 20, select: select
      ).contextMenu { checkoutActions(checkout) }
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
          if repository.checkout(of: branch) == nil,
            let harness = model.reviews.askingHarness(among: repository.openClaims(on: branch.name))
          {
            HarnessMark(harness: harness, size: 16).help("\(harness.displayHarnessName) asked for a review").accessibilityLabel(
              "\(harness.displayHarnessName) asked for a review")
          }
          BadgeRow(badges: RepositoryBadge.badges(for: branch, in: repository))
        }
      }.contextMenu { branchActions(branch) }
    case .stash(let stash): line(row, symbol: "tray.and.arrow.down", identifier: "stash-\(stash.id)", isSelected, select) {}
    case .tag(let tag):
      line(row, symbol: "tag", identifier: "tag-\(tag.name)", isSelected, select) {
        if let remote = tags?.remote, let mark = tag.mark(remote: remote) {
          Text(mark.text).font(.caption).foregroundStyle(mark.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
      }.contextMenu { tagActions(tag) }
    }
  }

  @ViewBuilder private func checkoutActions(_ checkout: CheckoutEntry) -> some View {
    PathActions(path: checkout.id)
    Divider()
    Button("Clean Up…") {
      model.cleanup.show(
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
