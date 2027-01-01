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
  @Binding var state: RepositorySidebarState
  /// Opens a repository in a tab of its own, at one of its checkouts.
  let open: (_ repository: RepositoryEntry, _ checkout: String) -> Void
  @State private var search = ""
  @State private var showsOptions = false
  @State private var showsScanDetails = false
  @FocusState private var isListFocused: Bool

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
        if !state.options.filters.isEmpty { filterChips }
      }.padding(10)
      if model.workspaces.isEmpty {
        noWorkspaces
      } else if list.isEmpty {
        empty("No Repositories Found", "No repository matches the search and filters.")
      } else {
        rows(of: list)
      }
      ScanProblemRow(model: model)
    }
  }

  @ViewBuilder private var noWorkspaces: some View {
    switch model.sidebarScanStatus {
    case .storageError(let message): empty("Couldn’t Open the Logbook", message)
    case .configurationError(let message): empty("The Configuration Needs Attention", message)
    default: empty("No Workspaces", "Add a folder that holds repositories to see them here.")
    }
  }

  private func empty(_ title: String, _ description: String) -> some View {
    ContentUnavailableView(title, systemImage: "folder", description: Text(description)).frame(maxHeight: .infinity)
  }

  private var optionsButton: some View {
    let count = state.options.filters.count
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
      Button("Add Workspace…", action: chooseWorkspaces)
    } label: {
      Image(systemName: "plus")
    }.menuIndicator(.hidden).buttonStyle(.bordered).fixedSize().help("Add a repository or a workspace").accessibilityIdentifier(
      "repository-add")
  }

  private var filterChips: some View {
    FlowLayout(spacing: 6) {
      ForEach(state.options.filters) { filter in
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
              section: section, isExpanded: !isCollapsed, hasIssues: hasIssues(section.workspace), isScanning: model.isDiscovering,
              showsScanDetails: $showsScanDetails, toggle: { state.toggle(workspace: section.workspace) }, rescan: model.reloadScan)
            if !isCollapsed {
              ForEach(section.rows) { row in repositoryRows(row, shown: shown) }
              if !section.unlisted.isEmpty { unlistedRows(section.unlisted) }
            }
          }
        }.padding(.horizontal, 8).padding(.bottom, 10)
      }.focusable().focusEffectDisabled().focused($isListFocused).onMoveCommand { direction in
        // A key can come again before the view was updated, so this asks for what is picked by now. So does Return.
        let shown = browser.shownSubject(in: model.repositories)
        guard let isDown = direction.isDown, let next = visibleRows(of: list).neighbour(of: shown, isBelow: isDown) else { return }
        act(on: next) { browser.show($1, of: $0) }
        proxy.scrollTo(next)
      }.onKeyPress(.return) {
        guard let shown = browser.shownSubject(in: model.repositories) else { return .ignored }
        act(on: shown, open)
        return .handled
      }.popover(isPresented: $showsScanDetails) {
        ScanDiagnosticsView(issues: model.currentScanIssues, workspaces: model.workspaces) {
          showsScanDetails = false
          model.reloadScan()
        }
      }
    }
  }

  private func act(on row: RepositoryBrowser.Subject, _ action: (_ repository: RepositoryEntry, _ checkout: String) -> Void) {
    guard let repository = model.repositories.first(where: { $0.id == row.repository }), let checkout = row.place else { return }
    action(repository, checkout)
  }

  @ViewBuilder private func repositoryRows(_ row: RepositoryList.Row, shown: RepositoryBrowser.Subject?) -> some View {
    let repository = row.repository
    let main = RepositoryBrowser.Subject(repository: repository.id, place: repository.path)
    let isCollapsed = state.collapsedRepositories.contains(repository.id)
    RepositoryRow(
      repository: repository, date: model.activityEvaluationDate, hasWorktrees: !row.worktrees.isEmpty, isExpanded: !isCollapsed,
      isSelected: shown == main, toggle: { state.toggle(repository: repository) }, select: { select(repository.path, of: repository) },
      open: { open(repository, repository.path) }
    ).id(main).contextMenu {
      Button("Open in Tab") { open(repository, repository.path) }
      Divider()
      PathActions(path: repository.path)
      Divider()
      Button("Clean Up…") { model.showCleanup(.repository(repository.path)) }
      Button("Remove from Workspace") { model.removeRepository(repository) }
    }
    if !isCollapsed {
      ForEach(row.worktrees) { worktree in
        let subject = RepositoryBrowser.Subject(repository: repository.id, place: worktree.id)
        WorktreeRow(
          worktree: worktree, repository: repository, date: model.activityEvaluationDate, isSelected: shown == subject,
          select: { select(worktree.id, of: repository) }, open: { open(repository, worktree.id) }
        ).id(subject).contextMenu {
          Button("Open in Tab") { open(repository, worktree.id) }
          Divider()
          PathActions(path: worktree.id)
          Divider()
          Button("Clean Up…") { model.showCleanup(of: worktree, in: repository) }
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

  private func hasIssues(_ workspace: WorkspaceRoot) -> Bool {
    model.currentScanIssues.contains { issue in
      switch issue.scope {
      case .workspace(let path), .repository(let path): workspace.isNamed(by: path)
      case .general, .harnessStore: false
      }
    }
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
    choose(title: "Add Repositories", message: "Logbook lists each repository in the workspace whose folder it is in.", prompt: "Add") {
      model.addRepositories($0)
    }
  }

  private func chooseWorkspaces() {
    choose(
      title: "Add Workspace Folders", message: "Logbook adds each folder as a workspace, with the Git repositories it finds inside.",
      prompt: "Add Workspace"
    ) { model.addWorkspaces($0) }
  }

  private func choose(title: String, message: String, prompt: String, _ add: (_ folders: [URL]) -> Void) {
    let panel = NSOpenPanel()
    panel.title = title
    panel.message = message
    panel.prompt = prompt
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.canCreateDirectories = false
    guard panel.runModal() == .OK else { return }
    add(panel.urls)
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
  let hasIssues: Bool
  let isScanning: Bool
  @Binding var showsScanDetails: Bool
  let toggle: () -> Void
  let rescan: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      Button(action: toggle) {
        HStack(spacing: 6) {
          DisclosureMark(isExpanded: isExpanded)
          Text(section.workspace.name).fontWeight(.semibold).lineLimit(1)
          Text("\(section.rows.count)").foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityLabel(section.workspace.name).accessibilityValue(
        "\(section.rows.count) repositories, \(isExpanded ? "expanded" : "collapsed")"
      ).accessibilityIdentifier("workspace-section-\(section.workspace.id)")
      Spacer(minLength: 4)
      if hasIssues {
        Button {
          showsScanDetails = true
        } label: {
          Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }.buttonStyle(.plain).help("Some of this workspace couldn’t be read").accessibilityLabel("Show what couldn’t be read")
      }
      Button(action: rescan) { Image(systemName: "arrow.clockwise").foregroundStyle(.secondary) }.buttonStyle(.plain).disabled(isScanning)
        .help("Read the repositories again").accessibilityLabel("Read the repositories again")
      if section.behindCount > 0 {
        Label("\(section.behindCount)", systemImage: "arrow.down").foregroundStyle(.orange).help(
          section.behindCount == 1 ? "1 repository is behind its remote" : "\(section.behindCount) repositories are behind their remote")
      }
      if section.mergedCount > 0 {
        Label("\(section.mergedCount)", systemImage: "trash").foregroundStyle(.green).help(
          section.mergedCount == 1 ? "1 branch is merged" : "\(section.mergedCount) branches are merged")
      }
    }.labelStyle(CountLabelStyle()).font(.callout).padding(.horizontal, 6).frame(height: 30).padding(.top, 4)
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
  let toggle: () -> Void
  let select: () -> Void
  let open: () -> Void

  private var isMissing: Bool { repository.status.map { $0.condition != .read } ?? false }

  var body: some View {
    SelectableRow(isSelected: isSelected, indentation: 25, identifier: "repository-\(repository.id)", select: select, open: open) {
      SidebarRow(title: repository.name, detail: repository.summary, showsBranch: repository.main != nil, isSelected: isSelected) {
        Image(systemName: isMissing ? "exclamationmark.triangle" : "folder").foregroundStyle(isMissing ? .orange : .secondary)
      } badges: {
        if let main = repository.main {
          if let harness = main.harness(at: date) { HarnessMark(harness: harness, size: 16).help(harness.displayHarnessName) }
          BadgeRow(badges: RepositoryBadge.badges(for: main, in: repository))
        }
      }
    }.overlay(alignment: .leading) {
      if hasWorktrees {
        Button(action: toggle) {
          DisclosureMark(isExpanded: isExpanded).padding(.leading, 6).frame(maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(
          isExpanded ? "Hide worktrees of \(repository.name)" : "Show worktrees of \(repository.name)")
      }
    }
  }
}

struct WorktreeRow: View {
  let worktree: CheckoutEntry
  let repository: RepositoryEntry
  let date: Date
  let isSelected: Bool
  var indentation: CGFloat = 31
  let select: () -> Void
  var open: (() -> Void)?

  var body: some View {
    SelectableRow(isSelected: isSelected, indentation: indentation, identifier: "worktree-\(worktree.id)", select: select, open: open) {
      SidebarRow(title: worktree.branchName, detail: worktree.summary(at: date), showsBranch: false, isSelected: isSelected) {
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
      }
    }.font(.caption).lineLimit(1).help(badge.explanation).accessibilityElement().accessibilityLabel(badge.explanation)
  }

  private func capsule(_ symbol: String?, _ text: String, _ color: Color) -> some View {
    HStack(spacing: 2) {
      if let symbol { Image(systemName: symbol).imageScale(.small) }
      Text(text)
    }.fontWeight(.semibold).foregroundStyle(color).padding(.horizontal, 6).padding(.vertical, 2).background(
      color.opacity(0.14), in: Capsule())
  }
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
