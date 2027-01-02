import LogbookCore
import SwiftUI

/// What the Repositories sidebar remembers between launches.
struct RepositorySidebarState: Codable, Equatable {
  var filter = RepositoryStatusFilter.all
  var options = RepositoryViewOptions()
  /// By path, because a workspace keeps its folder when it is renamed.
  var collapsedWorkspaces: Set<String> = []
  var collapsedRepositories: Set<String> = []

  mutating func toggle(workspace: WorkspaceRoot) { collapsedWorkspaces.formSymmetricDifference([workspace.path]) }
  mutating func toggle(repository: RepositoryEntry) { collapsedRepositories.formSymmetricDifference([repository.id]) }
}

/// Every listed repository with its worktrees, grouped by workspace.
struct RepositorySidebar: View {
  @Bindable var model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  @Binding var state: RepositorySidebarState
  /// Opens a repository in a tab of its own, at one of its checkouts.
  let open: (_ repository: RepositoryEntry, _ checkout: String) -> Void
  @State private var search = ""
  @State private var showsOptions = false
  @FocusState private var isListFocused: Bool

  private var filters: [RepositoryViewOptions.Filter] { state.options.filters(among: model.workspaces) }

  private var list: RepositoryList {
    RepositoryList(
      workspaces: model.workspaces, repositories: model.repositories, unlisted: model.unlistedRepositories, filter: state.filter,
      options: state.options, search: search, at: model.activityEvaluationDate)
  }

  var body: some View {
    let list = list
    VStack(spacing: 0) {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          SearchField(prompt: "Find a repository", text: $search, identifier: "repository-search")
          optionsButton
          addMenu
        }
        Picker("Status", selection: $state.filter) { ForEach(RepositoryStatusFilter.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(
          .segmented
        ).labelsHidden().controlSize(.small).accessibilityIdentifier("repository-filter")
        if !filters.isEmpty { filterChips }
      }.padding(10)
      if model.workspaces.isEmpty {
        noWorkspaces
      } else {
        if !list.isEmpty {
          rows(of: list)
        } else if search.isEmpty, state.filter == .all, filters.isEmpty {
          empty("No Repositories", "The configuration lists none yet. Add them to a workspace in Settings.")
        } else {
          empty("No Repositories Found", "No repository matches the search and filters.")
        }
        ScanProblemRow(model: model)
      }
    }
  }

  @ViewBuilder private var noWorkspaces: some View {
    switch model.lastScanStatus {
    case .storageError(let message): empty("Couldn’t Open the Logbook", message)
    case .configurationError(let message): empty("The Configuration Needs Attention", message)
    default: empty("No Workspaces", "Add a folder that holds repositories to see them here.")
    }
  }

  private func empty(_ title: String, _ description: String) -> some View {
    ContentUnavailableView(title, systemImage: "folder", description: Text(description)).frame(maxHeight: .infinity)
  }

  private var optionsButton: some View {
    let count = filters.count
    return Button {
      showsOptions.toggle()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "slider.horizontal.3")
        if count > 0 { Text("\(count)").font(.callout.weight(.semibold)) }
      }.padding(.horizontal, 7).frame(height: 28).foregroundStyle(count > 0 ? Color.accentColor : .primary).background(
        count > 0 ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7)
      ).overlay { RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor)) }
    }.buttonStyle(.plain).help("View options").accessibilityLabel(count == 0 ? "View options" : "View options, \(count) in use")
      .accessibilityIdentifier("repository-options").popover(isPresented: $showsOptions, arrowEdge: .bottom) {
        RepositoryOptionsView(
          options: $state.options, workspaces: model.workspaces, repositories: model.repositories, date: model.activityEvaluationDate)
      }
  }

  private var addMenu: some View {
    Menu {
      Button("Add Repository…", action: chooseRepositories)
      Button("Add Workspace…", action: model.chooseWorkspaces)
    } label: {
      Image(systemName: "plus")
    }.menuIndicator(.hidden).buttonStyle(.bordered).fixedSize().help("Add a repository or a workspace").accessibilityIdentifier(
      "repository-add")
  }

  private var filterChips: some View {
    FlowLayout(spacing: 6) {
      ForEach(filters) { filter in
        Button {
          filter.remove(&state.options)
        } label: {
          HStack(spacing: 5) {
            Text(filter.name)
            Image(systemName: "xmark").font(.caption2.weight(.bold))
          }.font(.callout.weight(.medium)).padding(.horizontal, 9).padding(.vertical, 3).foregroundStyle(Color.accentColor).background(
            Color.accentColor.opacity(0.16), in: Capsule())
        }.buttonStyle(.plain).help("Remove this filter").accessibilityLabel("Remove filter \(filter.name)")
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func rows(of list: RepositoryList) -> some View {
    let shown = browser.shownSubject(in: model.repositories)
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 1) {
          ForEach(list.sections) { section in
            let isCollapsed = state.collapsedWorkspaces.contains(section.workspace.path)
            WorkspaceHeader(
              section: section, isExpanded: !isCollapsed, unread: model.unreadParts(of: section.workspace), isScanning: model.isDiscovering,
              date: model.activityEvaluationDate, round: editor.rounds[section.id], toggle: { state.toggle(workspace: section.workspace) },
              rescan: model.reloadScan, perform: { editor.perform($0, in: $1, of: section.workspace, workspaces: model.workspaces) },
              cleanUp: { model.cleanup.show(.merged($0, in: section.workspace.name)) })
            if let round = editor.rounds[section.id], round.isOver {
              FailureNote(text: round.explanation(among: model.repositories)) { editor.dismissRound(in: section.workspace) }.padding(
                .vertical, 4)
            }
            if !isCollapsed {
              ForEach(section.rows) { row in repositoryRows(row, shown: shown) }
              if !section.unlisted.isEmpty { unlistedRows(section.unlisted) }
            }
          }
        }.padding(.horizontal, 8).padding(.bottom, 10)
      }.movesWithArrowKeys($isListFocused, in: proxy) {
        visibleRows(of: list)
      } picked: {
        browser.shownSubject(in: model.repositories)
      } pick: {
        act(on: $0) { browser.show($1, of: $0) }
      }.onKeyPress(.return) {
        guard let shown = browser.shownSubject(in: model.repositories) else { return .ignored }
        act(on: shown, open)
        return .handled
      }
    }
  }

  private func act(on row: RepositoryBrowser.Subject, _ action: (_ repository: RepositoryEntry, _ checkout: String) -> Void) {
    guard let repository = model.repositories.first(where: { $0.id == row.repository }), let checkout = row.place else { return }
    action(repository, checkout)
  }

  private func clone(_ repository: RepositoryEntry) -> (() -> Void)? {
    guard let address = repository.cloneAddress, !editor[repository.path].isWorking else { return nil }
    return {
      select(repository.path, of: repository)
      editor.clone(address, to: repository.path, of: model.workspaces)
    }
  }

  @ViewBuilder private func repositoryRows(_ row: RepositoryList.Row, shown: RepositoryBrowser.Subject?) -> some View {
    let repository = row.repository
    let main = RepositoryBrowser.Subject(repository: repository.id, place: repository.path)
    let isCollapsed = state.collapsedRepositories.contains(repository.id)
    RepositoryRow(
      repository: repository, date: model.activityEvaluationDate, hasWorktrees: !row.worktrees.isEmpty, isExpanded: !isCollapsed,
      isSelected: shown == main,
      isAskingForReview: repository.main.flatMap { model.reviews.openRequest(of: repository.claims(on: .checkout($0))) } != nil,
      isCloning: editor[repository.path].isWorking, clone: clone(repository), toggle: { state.toggle(repository: repository) },
      select: { select(repository.path, of: repository) }, open: { open(repository, repository.path) }
    ).id(main).contextMenu {
      Button("Open in Tab") { open(repository, repository.path) }
      Divider()
      PathActions(path: repository.path)
      Divider()
      if repository.remoteDifference != nil {
        Button("Choose Remote…") {
          model.postponedRemotes.remove(repository.id)
          select(repository.path, of: repository)
        }
      }
      Button("Clean Up…") { model.cleanup.show(.repository(repository.path)) }
      Button("Remove from Workspace…") { model.askToRemove(repository) }
    }
    if !isCollapsed {
      ForEach(row.worktrees) { worktree in
        let subject = RepositoryBrowser.Subject(repository: repository.id, place: worktree.id)
        WorktreeRow(
          worktree: worktree, repository: repository, date: model.activityEvaluationDate, isSelected: shown == subject,
          askingHarness: model.reviews.askingHarness(among: repository.claims(on: .checkout(worktree))),
          select: { select(worktree.id, of: repository) }, open: { open(repository, worktree.id) }
        ).id(subject).contextMenu {
          Button("Open in Tab") { open(repository, worktree.id) }
          Divider()
          PathActions(path: worktree.id)
          Divider()
          Button("Clean Up…") { model.cleanup.show(of: worktree, in: repository) }
        }
      }
    }
  }

  private func unlistedRows(_ repositories: [UnlistedRepository]) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text("Not in config").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
      ForEach(repositories) { repository in
        HStack {
          Label(repository.name, systemImage: "questionmark.folder").help(repository.path.abbreviatedPath)
          Spacer()
          Button("Add") { model.addRepositories([URL(fileURLWithPath: repository.path)]) }.controlSize(.small).accessibilityLabel(
            "Add \(repository.name)")
        }.frame(height: 26)
      }
    }.padding(.leading, 26).padding(.trailing, 6)
  }

  private func select(_ checkout: String, of repository: RepositoryEntry) {
    isListFocused = true
    browser.show(checkout, of: repository)
  }

  private func visibleRows(of list: RepositoryList) -> [RepositoryBrowser.Subject] {
    list.sections.filter { !state.collapsedWorkspaces.contains($0.workspace.path) }.flatMap(\.rows).flatMap { row in
      let worktrees = state.collapsedRepositories.contains(row.id) ? [] : row.worktrees.map(\.id)
      return ([row.repository.path] + worktrees).map { RepositoryBrowser.Subject(repository: row.id, place: $0) }
    }
  }

  private func chooseRepositories() {
    let folders = chooseFolders(
      title: "Add Repositories", message: "Logbook lists each repository in the workspace whose folder it is in.", prompt: "Add")
    if let folders { model.addRepositories(folders) }
  }
}

struct PathActions: View {
  let path: String

  var body: some View {
    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    Button("Copy Path") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(path, forType: .string)
    }
  }
}

private struct WorkspaceHeader: View {
  let section: RepositoryList.Section
  let isExpanded: Bool
  let unread: [ScanDiagnostic]
  let isScanning: Bool
  let date: Date
  /// What goes on in all of it, or failed in some.
  let round: CheckoutEditor.Round?
  let toggle: () -> Void
  let rescan: () -> Void
  let perform: (_ action: CheckoutEditor.SharedAction, _ turns: [CheckoutEditor.Round.Turn]) -> Void
  let cleanUp: (_ worktrees: [CleanupTarget]) -> Void
  @State private var showsUnread = false

  var body: some View {
    let (fetched, behind, pulled, merged) = (section.fetched, section.behind, section.pulled(at: date), section.merged)
    HStack(spacing: 8) {
      Button(action: toggle) {
        HStack(spacing: 6) {
          DisclosureMark(isExpanded: isExpanded)
          Text(section.workspace.name).fontWeight(.semibold).lineLimit(1)
          Text("\(section.rows.count)").foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityLabel(section.workspace.name).accessibilityValue(
        "\(section.rows.count.counted("repository", plural: "repositories")), \(isExpanded ? "expanded" : "collapsed")"
      ).accessibilityIdentifier("workspace-section-\(section.workspace.id)")
      Spacer(minLength: 4)
      if !unread.isEmpty {
        Button {
          showsUnread = true
        } label: {
          Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }.buttonStyle(.plain).help("Some of this workspace couldn’t be read").accessibilityLabel("Show what couldn’t be read").popover(
          isPresented: $showsUnread
        ) {
          ScanDiagnosticsView(issues: unread, workspaces: [section.workspace], isScanning: isScanning) {
            showsUnread = false
            rescan()
          }
        }
      }
      if section.otherRemoteCount > 0 {
        Label("\(section.otherRemoteCount)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).help(
          section.otherRemoteCount == 1
            ? "1 repository has another remote than in config.yml"
            : "\(section.otherRemoteCount) repositories have another remote than in config.yml")
      }
      if !fetched.isEmpty {
        button(
          section.isPart ? "Fetch the \(fetched.count) shown in \(name)" : "Fetch all in \(name)", "arrow.triangle.2.circlepath",
          .secondary, starts: .fetch, identifier: "fetch-all"
        ) { perform(.fetch, fetched) }
      }
      if !behind.isEmpty {
        let pulledCount = pulled.map(\.checkouts.count).reduce(0, +)
        button(
          pulledCount == behind.count
            ? "Pull \(behind.count) behind in \(name)"
            : "Pull \(pulledCount) of \(behind.count) behind in \(name). The others have commits of their own, or a session at work.",
          "arrow.down", .orange, count: behind.count, starts: .pull, identifier: "pull-all"
        ) { perform(.pull, pulled) }.disabled(pulled.isEmpty)
      }
      if !merged.isEmpty {
        button(
          "Clean up \(merged.count.counted("merged worktree")) in \(name)", "trash", .green, count: merged.count, identifier: "clean-up-all"
        ) { cleanUp(merged) }
      }
    }.labelStyle(CountLabelStyle()).font(.callout).padding(.horizontal, 6).frame(height: 30).padding(.top, 4)
  }

  private var name: String { section.workspace.name }

  private func button(
    _ title: String, _ symbol: String, _ color: Color, count: Int = 0, starts action: CheckoutEditor.SharedAction? = nil,
    identifier: String, perform: @escaping () -> Void
  ) -> some View {
    let isRunning = round?.isOver == false
    return Button(action: perform) {
      HStack(spacing: 2) {
        if isRunning, round?.action == action { ProgressView().controlSize(.mini) } else { Image(systemName: symbol) }
        if count > 0 { Text("\(count)").fontWeight(.semibold) }
      }.foregroundStyle(color).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(action != nil && isRunning).help(title).accessibilityLabel(title).accessibilityIdentifier(
      "\(identifier)-\(section.id)")
  }
}

extension CheckoutEditor.Round {
  /// What is said once it is over and something didn’t work.
  func explanation(among repositories: [RepositoryEntry]) -> String {
    let names = failed.map { path in
      for repository in repositories {
        guard repository.path != path else { return repository.name }
        if let worktree = repository.worktrees.first(where: { $0.id == path }) { return "\(worktree.branchName) of \(repository.name)" }
      }
      return URL(fileURLWithPath: path).lastPathComponent
    }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let shown = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " and \(names.count - 5) more" : "")
    let reason = names.count == 1 ? "It says why when you select it." : "Each says why when you select it."
    return "\(action.checkoutAction.name) didn’t work in \(names.count) of \(count): \(shown). \(reason)"
  }
}

private struct CountLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 2) {
      configuration.icon
      configuration.title.fontWeight(.semibold)
    }
  }
}

struct DisclosureMark: View {
  let isExpanded: Bool
  var body: some View {
    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).rotationEffect(
      .degrees(isExpanded ? 90 : 0)
    ).frame(width: 12)
  }
}

private struct RepositoryRow: View {
  let repository: RepositoryEntry
  let date: Date
  let hasWorktrees: Bool
  let isExpanded: Bool
  let isSelected: Bool
  let isAskingForReview: Bool
  let isCloning: Bool
  /// Nil when it is here, or nobody wrote down where it can be had.
  let clone: (() -> Void)?
  let toggle: () -> Void
  let select: () -> Void
  let open: () -> Void

  private var hasProblem: Bool { repository.status?.condition == .unreadable }

  var body: some View {
    SelectableRow(isSelected: isSelected, indentation: 25, identifier: "repository-\(repository.id)", select: select, open: open) {
      SidebarRow(
        title: repository.name, detail: repository.summary + (isAskingForReview ? ", review requested" : ""),
        showsBranch: repository.main != nil, isSelected: isSelected
      ) {
        Image(systemName: hasProblem ? "exclamationmark.triangle" : "folder").foregroundStyle(hasProblem ? .orange : .secondary)
      } badges: {
        if let main = repository.main {
          if let harness = main.harness(at: date) { HarnessMark(harness: harness, size: 16).help(harness.displayHarnessName) }
          BadgeRow(badges: RepositoryBadge.badges(for: main, in: repository))
        } else if clone != nil {
          // Leaves room for the button, which can’t be inside the row because that is a button itself.
          CloneBadge().hidden()
        } else if isCloning {
          ProgressView().controlSize(.small).accessibilityLabel("Cloning \(repository.name)")
        }
      }
    }.overlay(alignment: .leading) {
      if hasWorktrees {
        Button(action: toggle) {
          DisclosureMark(isExpanded: isExpanded).padding(.leading, 6).frame(maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(
          isExpanded ? "Hide worktrees of \(repository.name)" : "Show worktrees of \(repository.name)")
      }
    }.overlay(alignment: .trailing) {
      if let clone {
        Button(action: clone) { CloneBadge() }.buttonStyle(.plain).padding(.trailing, 8).help("Clone \(repository.name) to this Mac")
          .accessibilityLabel("Clone \(repository.name)").accessibilityIdentifier("clone-\(repository.name)")
      }
    }
  }
}

struct WorktreeRow: View {
  let worktree: CheckoutEntry
  let repository: RepositoryEntry
  let date: Date
  let isSelected: Bool
  /// That of a session that waits for a review here.
  var askingHarness: String?
  var indentation: CGFloat = 31
  let select: () -> Void
  var open: (() -> Void)?

  var body: some View {
    SelectableRow(isSelected: isSelected, indentation: indentation, identifier: "worktree-\(worktree.id)", select: select, open: open) {
      SidebarRow(
        title: worktree.branchName, detail: worktree.summary(at: date, askingHarness: askingHarness), showsBranch: false,
        isSelected: isSelected
      ) {
        if let harness = worktree.harness(at: date) {
          HarnessMark(harness: harness, size: 18)
        } else {
          Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
        }
      } badges: {
        BadgeRow(badges: RepositoryBadge.badges(for: worktree, in: repository))
      }
    }.help(worktree.id.abbreviatedPath)
  }
}

struct SelectableRow<Content: View>: View {
  let isSelected: Bool
  let indentation: CGFloat
  var height: CGFloat = 38
  let identifier: String
  let select: () -> Void
  /// For a double-click, which also selects.
  var open: (() -> Void)?
  @ViewBuilder let content: Content

  var body: some View {
    Button(action: select) { content.padding(.leading, indentation).padding(.trailing, 8).frame(height: height).contentShape(Rectangle()) }
      .simultaneousGesture(TapGesture(count: 2).onEnded { open?() }, including: open == nil ? .subviews : .all).buttonStyle(.plain)
      .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 7)).accessibilityAddTraits(
        isSelected ? .isSelected : []
      ).accessibilityIdentifier(identifier)
  }
}

struct SidebarRow<Icon: View, Badges: View>: View {
  let title: String
  let detail: String
  let showsBranch: Bool
  let isSelected: Bool
  @ViewBuilder let icon: Icon
  @ViewBuilder let badges: Badges

  var body: some View {
    HStack(spacing: 8) {
      icon.frame(width: 18).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        HStack(spacing: 3) {
          if showsBranch { Image(systemName: "arrow.triangle.branch").imageScale(.small) }
          Text(detail).lineLimit(1).truncationMode(.middle)
        }.font(.caption).foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
      }.foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary)).accessibilityElement(children: .combine)
      Spacer(minLength: 4)
      HStack(spacing: 4) { badges }.fixedSize()
    }
  }
}

struct BadgeRow: View {
  let badges: [RepositoryBadge]
  var body: some View { ForEach(badges, id: \.self) { BadgeView(badge: $0) } }
}

private struct BadgeView: View {
  let badge: RepositoryBadge

  var body: some View {
    Group {
      switch badge {
      case .conflicts(let count): capsule("exclamationmark.triangle", "\(count)", .orange)
      case .changes(let count): capsule("pencil", "\(count)", .accentColor)
      case .ahead(let count, _): capsule("arrow.up", "\(count)", .secondary)
      case .behind(let count, _): capsule("arrow.down", "\(count)", .orange)
      case .merged: capsule(nil, "Merged", .green)
      case .upstreamGone: Text("Remote gone").foregroundStyle(.secondary)
      case .unpublished: Text("Unpublished").foregroundStyle(.secondary)
      case .noRemote: Text("No remote").foregroundStyle(.secondary)
      case .otherRemote: capsule("exclamationmark.triangle", "Remote", .orange)
      }
    }.font(.caption).lineLimit(1).help(badge.explanation).accessibilityElement().accessibilityLabel(badge.explanation)
  }

  private func capsule(_ symbol: String?, _ text: String, _ color: Color) -> some View {
    BadgeCapsule(symbol: symbol, text: text, color: color)
  }
}

private struct CloneBadge: View {
  var body: some View { BadgeCapsule(symbol: "icloud.and.arrow.down", text: "Clone", color: .accentColor) }
}

/// Places its parts one after another and starts a new line when one doesn’t fit.
struct FlowLayout: Layout {
  let spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
    let places = places(width: proposal.width ?? .infinity, subviews: subviews)
    return CGSize(width: places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
    for (subview, place) in zip(subviews, places(width: bounds.width, subviews: subviews)) {
      subview.place(at: CGPoint(x: bounds.minX + place.minX, y: bounds.minY + place.minY), proposal: ProposedViewSize(place.size))
    }
  }

  private func places(width: CGFloat, subviews: Subviews) -> [CGRect] {
    var next = CGPoint.zero
    var lineHeight: CGFloat = 0
    return subviews.map { subview in
      let size = subview.sizeThatFits(.unspecified)
      if next.x > 0, next.x + size.width > width {
        next = CGPoint(x: 0, y: next.y + lineHeight + spacing)
        lineHeight = 0
      }
      defer { next.x += size.width + spacing }
      lineHeight = max(lineHeight, size.height)
      return CGRect(origin: next, size: size)
    }
  }
}
