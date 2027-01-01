import AppKit
import LogbookCore
import SwiftUI

private struct ActivityEvaluationDateKey: EnvironmentKey { static let defaultValue = Date(timeIntervalSince1970: 0) }

private extension EnvironmentValues {
  var activityEvaluationDate: Date {
    get { self[ActivityEvaluationDateKey.self] }
    set { self[ActivityEvaluationDateKey.self] = newValue }
  }
}

package struct ContentView: View {
  @Bindable var model: LogbookModel
  @State private var titlebarHeight: CGFloat = 52
  @State private var workspacesExpanded = true
  @State private var collapsedThemeIDs: Set<String> = []
  @State private var collapsedRepositoryIDs: Set<String> = []
  @State private var collapsedSessionIDs: Set<String> = []
  @State private var draggedWorkspaceID: String?
  @State private var showingScanDiagnostics = false
  @State private var showingClaimIssues = false
  @State private var claimReviewSheet: ClaimReviewSelection?
  @State private var themeToArchive: String?
  @AppStorage private var pinnedThemesOnly: Bool
  @AppStorage private var pinnedThemeData: Data
  @AppStorage private var themeSortCriterion: ThemeSortCriterion
  @AppStorage private var themeSortDirection: SortDirection
  @AppStorage private var repositorySortCriterion: RepositorySortCriterion
  @AppStorage private var repositorySortDirection: SortDirection
  @AppStorage private var sessionSortCriterion: SessionSortCriterion
  @AppStorage private var sessionSortDirection: SortDirection

  package init(model: LogbookModel, preferences: UserDefaults) {
    self.model = model
    self._pinnedThemesOnly = AppStorage(wrappedValue: false, "pinnedThemesOnly", store: preferences)
    self._pinnedThemeData = AppStorage(wrappedValue: Data(), "pinnedThemes", store: preferences)
    self._themeSortCriterion = AppStorage(wrappedValue: .activity, "themeSortCriterion", store: preferences)
    self._themeSortDirection = AppStorage(wrappedValue: .descending, "themeSortDirection", store: preferences)
    self._repositorySortCriterion = AppStorage(wrappedValue: .activity, "repositorySortCriterion", store: preferences)
    self._repositorySortDirection = AppStorage(wrappedValue: .descending, "repositorySortDirection", store: preferences)
    self._sessionSortCriterion = AppStorage(wrappedValue: .activity, "sessionSortCriterion", store: preferences)
    self._sessionSortDirection = AppStorage(wrappedValue: .descending, "sessionSortDirection", store: preferences)
  }

  var showsVerificationIssues: Bool { model.selectedAttention == .readyToClose && !model.claimReview.issues.isEmpty }

  package var body: some View {
    NavigationSplitView {
      sidebar.navigationSplitViewColumnWidth(min: 250, ideal: 270, max: 320)
    } detail: {
      detail
    }.task(id: claimCheckKey) { if model.selectedAttention == .readyToClose { await model.checkReadyClaims() } }.sheet(
      isPresented: Binding(
        get: { claimReviewSheet != nil || model.cleanupPresentation != nil },
        set: { presented in
          if !presented {
            claimReviewSheet = nil
            model.dismissCleanup()
          }
        })
    ) {
      if let presentation = model.cleanupPresentation {
        CleanupSheet(model: model, presentation: presentation)
      } else if let selection = claimReviewSheet {
        ClaimReviewSheet(model: model, review: selection) { scope in
          model.showCleanup(scope)
          claimReviewSheet = nil
        }
      }
    }.alert(
      "Workspaces Weren’t Changed",
      isPresented: Binding(get: { model.refusedChange != nil }, set: { if !$0 { model.refusedChange = nil } }),
      presenting: model.refusedChange
    ) { _ in
      Button("OK") {}
    } message: {
      Text($0)
    }.alert("Archive Theme?", isPresented: Binding(get: { themeToArchive != nil }, set: { if !$0 { themeToArchive = nil } })) {
      if let name = themeToArchive {
        Button("Archive Theme") {
          model.setThemeArchived(name, archived: true);
          themeToArchive = nil
        }
        Button("Clean Up First…") {
          showCleanup(.theme(name))
          themeToArchive = nil
        }
      }
      Button("Cancel", role: .cancel) { themeToArchive = nil }
    } message: {
      Text(
        "This hides the entire theme from Current, including work in other workspaces. Local branches and worktrees may remain. Nothing is deleted or marked completed. You can restore it from Archived."
      )
    }.sheet(isPresented: $showingClaimIssues) {
      ClaimReviewIssuesView(items: model.workspaceFilteredItems, issues: model.claimReview.issues)
    }.task {
      while !Task.isCancelled {
        await model.refresh()
        do { try await model.waitForRefresh() } catch { break }
      }
      await model.cancelActions()
    }
  }

  private var claimCheckKey: ClaimCheckKey? {
    guard model.selectedAttention == .readyToClose else { return nil }
    return ClaimCheckKey(
      workspace: model.selectedWorkspaceID, roots: discoveryRootIdentity(model.workspaces), revision: model.reviewRevision,
      claims: model.workspaceFilteredItems.filter {
        $0.status.isOpen && $0.pullRequestURL != nil && !model.archivedThemes.contains($0.theme)
      })
  }

  @ViewBuilder private var sidebar: some View {
    if #available(macOS 26.0, *) {
      sidebarList.safeAreaBar(edge: .bottom, spacing: 0) { sidebarStatus }
    } else {
      sidebarList.safeAreaInset(edge: .bottom, spacing: 0) { sidebarStatus.background(.bar) }
    }
  }

  var sidebarList: some View {
    List {
      Section {
        ForEach(WorkspaceLens.allCases) { lens in
          SidebarButton(title: lens.rawValue, symbol: lens.symbol, count: model.count(for: lens), selected: model.selectedLens == lens) {
            model.selectedLens = lens
          }
        }
      } header: {
        SidebarSectionLabel(title: "Organize")
      }

      Section {
        ScopeControl(selection: $model.selectedScope).listRowInsets(EdgeInsets(top: 5, leading: 2, bottom: 4, trailing: 2))
          .listRowBackground(Color.clear)
        Text(model.selectedScope.explanation).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(
          horizontal: false, vertical: true
        ).listRowInsets(EdgeInsets(top: 2, leading: 2, bottom: 6, trailing: 2)).listRowBackground(Color.clear)
      } header: {
        SidebarSectionLabel(title: "Scope")
      }

      Section {
        WorkspaceSectionHeader(isExpanded: $workspacesExpanded, count: model.allWorkspaceWorkCount, add: chooseWorkspace).listRowInsets(
          EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 0)
        ).listRowBackground(Color.clear)
        if workspacesExpanded { workspaceSidebarRows }
      }

      Section {
        SidebarButton(
          title: AttentionFilter.unclaimed.rawValue, symbol: AttentionFilter.unclaimed.symbol, count: model.unclaimedCount,
          selected: model.selectedAttention == .unclaimed, symbolColor: .orange
        ) { model.toggleAttention(.unclaimed) }
        SidebarButton(
          title: AttentionFilter.stale.rawValue, symbol: AttentionFilter.stale.symbol, count: model.staleCount,
          selected: model.selectedAttention == .stale, symbolColor: .orange
        ) { model.toggleAttention(.stale) }
        SidebarButton(
          title: AttentionFilter.drifted.rawValue, symbol: AttentionFilter.drifted.symbol, count: model.driftedCount,
          selected: model.selectedAttention == .drifted, symbolColor: .orange
        ) { model.toggleAttention(.drifted) }
        SidebarButton(
          title: AttentionFilter.readyToClose.rawValue, symbol: AttentionFilter.readyToClose.symbol,
          count: model.selectedAttention == .readyToClose && (!model.checkingClaims || model.readyCount > 0) ? model.readyCount : nil,
          selected: model.selectedAttention == .readyToClose, symbolColor: .orange
        ) { model.toggleAttention(.readyToClose) }
      } header: {
        SidebarSectionLabel(title: "Attention")
      }
    }.listStyle(.sidebar).onDeleteCommand { model.removeSelectedWorkspace() }
  }

  var workspaceSidebarRows: some View {
    Group {
      AllWorkspacesSidebarButton(count: model.allWorkspaceWorkCount, selected: model.selectedWorkspaceID == nil) {
        model.selectedWorkspaceID = nil
      }
      ForEach(model.workspaces) { workspace in
        WorkspaceSidebarButton(
          workspace: workspace, count: model.workCount(in: workspace), selected: model.selectedWorkspaceID == workspace.id,
          workspaceIDs: model.workspaces.map(\.id), draggedWorkspaceID: $draggedWorkspaceID,
          action: { model.selectedWorkspaceID = workspace.id }, remove: { model.removeWorkspace(workspace) },
          move: { model.moveWorkspace(id: $0, onto: $1) }
        ).swipeActions(edge: .trailing, allowsFullSwipe: true) {
          Button(role: .destructive) {
            model.removeWorkspace(workspace)
          } label: {
            Label("Remove", systemImage: "trash")
          }
        }
      }
    }
  }

  @ViewBuilder var sidebarStatus: some View {
    let scanStatus = model.sidebarScanStatus
    switch scanStatus {
    case .incomplete, .activityLimited:
      Button {
        showingScanDiagnostics = true
      } label: {
        scanStatusLabel(scanStatus)
      }.buttonStyle(.plain).pointingHandCursor().help(scanStatus.help).accessibilityIdentifier("sidebar-scan-status").accessibilityHint(
        "Show scan details. \(scanStatus.help)"
      ).popover(isPresented: $showingScanDiagnostics, arrowEdge: .top) {
        ScanDiagnosticsView(
          issues: model.currentScanIssues, workspaces: model.workspaces,
          retry: {
            showingScanDiagnostics = false
            model.reloadScan()
          })
      }
    default: scanStatusLabel(scanStatus).help(scanStatus.help).accessibilityIdentifier("sidebar-scan-status")
    }
  }

  private func scanStatusLabel(_ scanStatus: SidebarScanStatus) -> some View {
    HStack(spacing: 8) {
      Circle().fill(scanIndicatorColor(for: scanStatus)).frame(width: 7, height: 7)
      Text(scanStatus.title).font(.caption).foregroundStyle(.secondary)
      if case .incomplete = scanStatus { Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary) }
      if case .activityLimited = scanStatus { Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary) }
      Spacer()
      Text("\(model.currentCount) current").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }.padding(.horizontal, 14).padding(.vertical, 10).contentShape(Rectangle()).accessibilityElement(children: .combine)
  }

  private func scanIndicatorColor(for status: SidebarScanStatus) -> Color {
    switch status {
    case .unconfigured: .secondary
    case .ready: .green
    case .scanning: .blue
    case .incomplete, .activityLimited: .orange
    case .storageError, .configurationError: .red
    }
  }

  @ViewBuilder private var detail: some View {
    Group {
      if let error = model.errorMessage, model.items.isEmpty {
        ContentUnavailableView("Couldn’t Open the Logbook", systemImage: "externaldrive.badge.exclamationmark", description: Text(error))
      } else if model.selectedAttention == .readyToClose, model.checkingClaims, model.readyCount == 0 {
        ProgressView("Checking linked pull requests…")
      } else if model.selectedAttention == .readyToClose, !model.isSearching, !model.hasVisibleContent {
        if model.claimReview.issues.isEmpty {
          ContentUnavailableView(
            "No claims ready to close", systemImage: AttentionFilter.readyToClose.symbol,
            description: Text("Open claims appear here once their merged pull request and local branch are verified."))
        } else {
          ContentUnavailableView {
            Label("No verified claims to close", systemImage: AttentionFilter.readyToClose.symbol)
          } description: {
            Text("Some claims need another look before they can be closed.")
          } actions: {
            Button("Show Verification Issues…") { showingClaimIssues = true }.accessibilityIdentifier("claims-empty-issues")
          }
        }
      } else if model.selectedLens == .themes, pinnedThemesOnly, visibleThemes.isEmpty {
        ContentUnavailableView {
          Label("No Matching Pinned Themes", systemImage: "pin")
        } description: {
          Text("Pin a theme from its menu, or change your filters to see more themes.")
        } actions: {
          Button("Show All Themes") { pinnedThemesOnly = false }.accessibilityIdentifier("themes-show-all")
        }
      } else if !model.hasVisibleContent {
        if model.isSearching {
          NoSearchResultsView(query: $model.searchText)
        } else if let attention = model.selectedAttention {
          EmptyAttentionView(filter: attention)
        } else {
          EmptyLogbookView(scope: model.selectedScope)
        }
      } else {
        detailScrollView
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor)).overlay(alignment: .top) {
      ZStack(alignment: .top) {
        detailHeaderBackground.frame(height: titlebarHeight).offset(y: -titlebarHeight)
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
      }.allowsHitTesting(false)
    }.background(WindowToolbarConfigurator(titlebarHeight: $titlebarHeight)).navigationTitle(
      model.selectedWorkspace.map { "\(model.selectedLens.rawValue) — \($0.name)" } ?? model.selectedLens.rawValue
    ).navigationSubtitle(detailSubtitle).searchable(text: $model.searchText, placement: .toolbar, prompt: "Search work").toolbarBackground(
      .hidden, for: .windowToolbar
    ).toolbar {
      ToolbarItemGroup {
        if model.selectedLens == .themes {
          Toggle(isOn: $pinnedThemesOnly) { Label("Pinned Only", systemImage: pinnedThemesOnly ? "pin.fill" : "pin") }.toggleStyle(.button)
            .accessibilityIdentifier("themes-pinned-only").help("Show only pinned themes")
        }
        let groupIDs = visibleGroupIDs
        if !groupIDs.isEmpty {
          switch model.selectedLens {
          case .themes:
            Menu {
              Picker("Sort By", selection: $themeSortCriterion) {
                ForEach(ThemeSortCriterion.allCases) { criterion in Text(criterion.displayName).tag(criterion) }
              }
              Divider()
              Picker("Order", selection: $themeSortDirection) {
                ForEach(SortDirection.allCases) { direction in Text(themeSortCriterion.directionLabel(direction)).tag(direction) }
              }
            } label: {
              Image(systemName: "arrow.up.arrow.down")
            }.help("Sort Themes by \(themeSortCriterion.displayName), \(themeSortCriterion.directionLabel(themeSortDirection))").onChange(
              of: themeSortCriterion
            ) { _, criterion in themeSortDirection = criterion.defaultDirection }
          case .repositories:
            Menu {
              Picker("Sort By", selection: $repositorySortCriterion) {
                ForEach(RepositorySortCriterion.allCases) { criterion in Text(criterion.displayName).tag(criterion) }
              }
              Divider()
              Picker("Order", selection: $repositorySortDirection) {
                ForEach(SortDirection.allCases) { direction in Text(repositorySortCriterion.directionLabel(direction)).tag(direction) }
              }
            } label: {
              Image(systemName: "arrow.up.arrow.down")
            }.help(
              "Sort Repositories by \(repositorySortCriterion.displayName), \(repositorySortCriterion.directionLabel(repositorySortDirection))"
            ).onChange(of: repositorySortCriterion) { _, criterion in repositorySortDirection = criterion.defaultDirection }
          case .sessions:
            Menu {
              Picker("Sort By", selection: $sessionSortCriterion) {
                ForEach(SessionSortCriterion.allCases) { criterion in Text(criterion.displayName).tag(criterion) }
              }
              Divider()
              Picker("Order", selection: $sessionSortDirection) {
                ForEach(SortDirection.allCases) { direction in Text(sessionSortCriterion.directionLabel(direction)).tag(direction) }
              }
            } label: {
              Image(systemName: "arrow.up.arrow.down")
            }.help("Sort Sessions by \(sessionSortCriterion.displayName), \(sessionSortCriterion.directionLabel(sessionSortDirection))")
              .onChange(of: sessionSortCriterion) { _, criterion in sessionSortDirection = criterion.defaultDirection }
          }
          ControlGroup {
            Button(action: expandAllGroups) { Image(systemName: "rectangle.expand.vertical") }.accessibilityIdentifier("groups-expand-all")
              .help("Expand All \(model.selectedLens.rawValue)").disabled(groupIDs.isDisjoint(with: collapsedGroupIDs))
            Button(action: collapseAllGroups) { Image(systemName: "rectangle.compress.vertical") }.accessibilityIdentifier(
              "groups-collapse-all"
            ).help("Collapse All \(model.selectedLens.rawValue)").disabled(groupIDs.isSubset(of: collapsedGroupIDs))
          }
        }
        if showsVerificationIssues {
          Button {
            showingClaimIssues = true
          } label: {
            Label("Verification Issues", systemImage: "exclamationmark.triangle")
          }.help("Show verification issues").accessibilityIdentifier("claims-issues")
        }
        if model.selectedAttention == .readyToClose {
          Button {
            model.reviewRevision += 1
          } label: {
            Label("Check Again", systemImage: "arrow.clockwise")
          }.disabled(model.checkingClaims).help("Recheck linked pull requests").accessibilityIdentifier("claims-check-again")
        } else {
          Button {
            model.reloadScan()
          } label: {
            Image(systemName: "arrow.clockwise")
          }.help("Rescan Workspaces").disabled(model.isDiscovering || model.workspaces.isEmpty)
        }
      }
      if model.selectedAttention == .readyToClose {
        ToolbarItem(placement: .primaryAction) {
          let review = readyReviewSelection
          Button("Review Claims…") { claimReviewSheet = review }.disabled(review.rows.isEmpty).accessibilityIdentifier("claims-review")
        }
      }
    }
  }

  @ViewBuilder private var detailScrollView: some View {
    if #available(macOS 26.0, *) {
      ScrollView { detailCards.padding(14) }.scrollEdgeEffectHidden(true, for: .top)
    } else {
      ScrollView { detailCards.padding(14) }
    }
  }

  @ViewBuilder private var detailCards: some View {
    // Scrolling must not change the measured height of already expanded cards.
    VStack(spacing: 12) {
      switch model.selectedLens {
      case .themes:
        let pins = pinnedThemeIDs
        ForEach(visibleThemes.sorted(by: themeSortCriterion, direction: themeSortDirection, pinned: pins)) { group in
          ThemeCard(
            group: group, isPinned: pins.contains(group.id), onSetPinned: { setPinned($0, theme: group.id) },
            isExpanded: !collapsedThemeIDs.contains(group.id), onToggle: { toggleTheme(group.id) }, onSetStatus: model.setStatus)
        }
        if !pinnedThemesOnly, !model.visibleDiscoveries.isEmpty { UnassignedDiscoveriesCard(items: model.visibleDiscoveries) }
      case .repositories:
        ForEach(sortedRepositoryInventories) { inventory in
          RepositoryCard(
            inventory: inventory, isExpanded: !collapsedRepositoryIDs.contains(inventory.id), onToggle: { toggleRepository(inventory.id) },
            onSetStatus: model.setStatus)
        }
      case .sessions:
        ForEach(sortedSessionGroups) { group in
          SessionCard(
            group: group, isExpanded: !collapsedSessionIDs.contains(group.id), onToggle: { toggleSession(group.id) },
            onSetStatus: model.setStatus)
        }
        if !model.visibleDiscoveries.isEmpty { UnassignedDiscoveriesCard(items: model.visibleDiscoveries, title: "No session") }
      }
    }.frame(maxWidth: .infinity).environment(\.activityEvaluationDate, model.activityEvaluationDate).environment(
      \.maintenanceActions,
      MaintenanceActions(
        archivedThemes: model.archivedThemes, showingReviewedClaims: model.selectedAttention == .readyToClose,
        reviewedClaim: { model.selectedAttention == .readyToClose ? model.readyClaim($0) : nil }, cleanup: showCleanup,
        archive: { theme, archived in if archived { themeToArchive = theme } else { model.setThemeArchived(theme, archived: false) } },
        association: { model.checkoutAssociation(for: $0) }))
  }

  private func showCleanup(_ scope: CleanupScope) {
    model.showCleanup(model.selectedAttention == .readyToClose ? readyReviewSelection.restricting(scope) : scope)
  }

  private var detailSubtitle: String {
    let workspace = model.selectedWorkspace?.name ?? "All Workspaces"
    let attention = model.selectedAttention.map { " · \($0.rawValue)" } ?? ""
    let pins = model.selectedLens == .themes && pinnedThemesOnly ? " · Pinned Only" : ""
    return "\(workspace) · \(model.selectedScope.rawValue)\(attention)\(pins)"
  }

  var readyReviewSelection: ClaimReviewSelection {
    let pins = pinnedThemeIDs
    let rows = model.visibleItems.filter { model.selectedLens != .themes || !pinnedThemesOnly || pins.contains($0.theme) }.compactMap(
      model.readyClaim)
    return ClaimReviewSelection(rows: rows, roots: model.workspaces)
  }

  private var pinnedThemeIDs: Set<String> {
    guard !pinnedThemeData.isEmpty else { return [] }
    return (try? JSONDecoder().decode(Set<String>.self, from: pinnedThemeData)) ?? []
  }

  private func setPinned(_ pinned: Bool, theme: String) {
    var ids = pinnedThemeIDs
    if pinned { ids.insert(theme) } else { ids.remove(theme) }
    if let data = try? JSONEncoder().encode(ids.sorted()) { pinnedThemeData = data }
  }

  private var visibleThemes: [ThemeGroup] {
    let themes = model.themeGroups
    guard pinnedThemesOnly else { return themes }
    let pins = pinnedThemeIDs
    return themes.filter { pins.contains($0.id) }
  }

  private var sortedRepositoryInventories: [RepositoryInventory] {
    model.repositoryInventories.sorted(
      by: repositorySortCriterion, direction: repositorySortDirection, evaluatedAt: model.activityEvaluationDate)
  }
  private var sortedSessionGroups: [SessionGroup] { model.sessionGroups.sorted(by: sessionSortCriterion, direction: sessionSortDirection) }
  private var visibleGroupIDs: Set<String> {
    switch model.selectedLens {
    case .themes: Set(visibleThemes.map(\.id))
    case .repositories: Set(model.repositoryInventories.map(\.id))
    case .sessions: Set(model.sessionGroups.map(\.id))
    }
  }
  private var collapsedGroupIDs: Set<String> {
    switch model.selectedLens {
    case .themes: collapsedThemeIDs
    case .repositories: collapsedRepositoryIDs
    case .sessions: collapsedSessionIDs
    }
  }

  private func toggleTheme(_ id: String) {
    withAnimation(.easeInOut(duration: 0.16)) {
      if collapsedThemeIDs.contains(id) { collapsedThemeIDs.remove(id) } else { collapsedThemeIDs.insert(id) }
    }
  }

  private func toggleRepository(_ id: String) {
    withAnimation(.easeInOut(duration: 0.16)) {
      if collapsedRepositoryIDs.contains(id) { collapsedRepositoryIDs.remove(id) } else { collapsedRepositoryIDs.insert(id) }
    }
  }

  private func toggleSession(_ id: String) {
    withAnimation(.easeInOut(duration: 0.16)) {
      if collapsedSessionIDs.contains(id) { collapsedSessionIDs.remove(id) } else { collapsedSessionIDs.insert(id) }
    }
  }

  private func expandAllGroups() {
    withAnimation(.easeInOut(duration: 0.16)) {
      switch model.selectedLens {
      case .themes: collapsedThemeIDs.subtract(visibleGroupIDs)
      case .repositories: collapsedRepositoryIDs.subtract(visibleGroupIDs)
      case .sessions: collapsedSessionIDs.subtract(visibleGroupIDs)
      }
    }
  }

  private func collapseAllGroups() {
    withAnimation(.easeInOut(duration: 0.16)) {
      switch model.selectedLens {
      case .themes: collapsedThemeIDs.formUnion(visibleGroupIDs)
      case .repositories: collapsedRepositoryIDs.formUnion(visibleGroupIDs)
      case .sessions: collapsedSessionIDs.formUnion(visibleGroupIDs)
      }
    }
  }

  private var detailHeaderBackground: some View {
    ZStack(alignment: .leading) {
      Color(nsColor: .underPageBackgroundColor)
      Rectangle().fill(.bar).opacity(0.45)
      Rectangle().fill(.separator.opacity(0.65)).frame(width: 1)
    }
  }

  private func chooseWorkspace() {
    let panel = NSOpenPanel()
    panel.title = "Add Workspace Folders"
    panel.message = "Logbook adds each folder as a workspace, with the Git repositories it finds inside."
    panel.prompt = "Add Workspace"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.canCreateDirectories = false
    guard panel.runModal() == .OK else { return }
    model.addWorkspaces(panel.urls)
  }
}

private struct WindowToolbarConfigurator: NSViewRepresentable {
  @Binding var titlebarHeight: CGFloat

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    configure(view)
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { configure(view) }

  private func configure(_ view: NSView) {
    DispatchQueue.main.async {
      guard let window = view.window else { return }
      window.titlebarSeparatorStyle = .none

      let measuredHeight = window.contentView?.safeAreaInsets.top ?? 0
      if measuredHeight > 0, abs(measuredHeight - titlebarHeight) > 0.5 { titlebarHeight = measuredHeight }
    }
  }
}

private struct ScopeControl: View {
  @Binding var selection: EntryScope

  var body: some View {
    Picker("Scope", selection: $selection) { ForEach(EntryScope.allCases) { scope in Text(scope.rawValue).tag(scope) } }.pickerStyle(
      .segmented
    ).labelsHidden().accessibilityIdentifier("scope-control")
  }
}

private struct SidebarSectionLabel: View {
  let title: String

  var body: some View { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
}

private struct WorkspaceSectionHeader: View {
  @Binding var isExpanded: Bool
  let count: Int
  let add: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Button {
        withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
      } label: {
        HStack(spacing: 4) {
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).frame(width: 10)
          SidebarSectionLabel(title: "Workspaces")
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityLabel("Workspaces").accessibilityIdentifier("workspaces-toggle").help(
        isExpanded ? "Collapse Workspaces" : "Expand Workspaces")
      Spacer(minLength: 8)
      SidebarCount(count: count).hidden().frame(height: 22).overlay { AddWorkspaceButton(action: add).fixedSize() }
    }.accessibilityElement(children: .contain)
  }
}

private struct AddWorkspaceButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) { Image(systemName: "plus").font(.caption.weight(.semibold)).frame(width: 24, height: 22) }.buttonStyle(
      .borderless
    ).labelStyle(.iconOnly).controlSize(.small).accessibilityLabel("Add Workspace").accessibilityIdentifier("workspace-add").help(
      "Add Workspace")
  }
}

private struct SidebarCount: View {
  let count: Int

  var body: some View { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
}

private struct SidebarButton: View {
  let title: String
  let symbol: String
  let count: Int?
  let selected: Bool
  var symbolColor: Color? = nil
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack {
        Label {
          Text(title)
        } icon: {
          Image(systemName: symbol).foregroundStyle(symbolColor ?? Color.primary)
        }
        Spacer()
        if let count { SidebarCount(count: count) }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("sidebar-\(title.lowercased())").listRowBackground(
      selected ? Color.accentColor.opacity(0.16) : Color.clear)
  }
}

struct WorkspaceSidebarButton: View {
  let workspace: WorkspaceRoot
  let count: Int
  let selected: Bool
  let workspaceIDs: [String]
  @Binding var draggedWorkspaceID: String?
  let action: () -> Void
  let remove: () -> Void
  let move: (_ sourceID: String, _ targetID: String) -> Bool
  @State private var isDropTarget = false

  private var displayPath: String { workspace.path.abbreviatedPath }
  private var dropIndicatorAlignment: Alignment {
    guard let draggedWorkspaceID, let source = workspaceIDs.firstIndex(of: draggedWorkspaceID),
      let target = workspaceIDs.firstIndex(of: workspace.id)
    else { return .top }
    return source < target ? .bottom : .top
  }

  private var showsDropIndicator: Bool { isDropTarget && draggedWorkspaceID != nil && draggedWorkspaceID != workspace.id }
  private func pathLabel(isUngranted: Bool, isUnavailable: Bool) -> String {
    if isUngranted { return "Not on This Mac · \(displayPath)" }
    if isUnavailable { return "Unavailable · \(displayPath)" }
    return displayPath
  }

  var body: some View {
    let isUngranted = workspace.isUngranted || workspace.path == "/"
    let isUnavailable = !isUngranted && !workspace.hasStablePath
    HStack(spacing: 8) {
      Image(systemName: isUngranted || isUnavailable ? "exclamationmark.triangle" : "folder").foregroundColor(
        isUngranted || isUnavailable ? .orange : .secondary
      ).frame(width: 18)
      VStack(alignment: .leading, spacing: 1) {
        Text(workspace.name).lineLimit(1)
        Text(pathLabel(isUngranted: isUngranted, isUnavailable: isUnavailable)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer(minLength: 6)
      SidebarCount(count: count)
    }.contentShape(Rectangle()).padding(.vertical, 2).onTapGesture(perform: action).accessibilityElement(children: .combine)
      .accessibilityIdentifier("workspace-\(workspace.id)").accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction { action() }.help(
        workspace.path == "/"
          ? "This legacy workspace resolves to the filesystem root. Remove it and add a narrower folder."
          : isUngranted
            ? "This folder isn’t on this Mac. Logbook uses it as soon as it appears."
            : isUnavailable
              ? "This workspace’s folder is unavailable or no longer at its authorized path. Restore the original folder or connection; remove the workspace and add it again only to authorize a different target."
              : "Drag to reorder"
      ).simultaneousGesture(
        DragGesture(minimumDistance: 1).onChanged { _ in draggedWorkspaceID = workspace.id }.onEnded { _ in draggedWorkspaceID = nil }
      ).draggable(workspace.id).dropDestination(for: String.self) { identifiers, _ in
        defer { draggedWorkspaceID = nil }
        guard let draggedID = identifiers.first else { return false }
        return move(draggedID, workspace.id)
      } isTargeted: {
        isDropTarget = $0
      }.contextMenu { Button(role: .destructive, action: remove) { Label("Remove Workspace", systemImage: "minus.circle") } }.overlay(
        alignment: dropIndicatorAlignment
      ) {
        if showsDropIndicator {
          Capsule().fill(Color.accentColor).frame(height: 2).shadow(color: Color.accentColor.opacity(0.35), radius: 1).transition(.opacity)
        }
      }.animation(.easeOut(duration: 0.12), value: showsDropIndicator).listRowBackground(
        selected ? Color.accentColor.opacity(0.16) : Color.clear)
  }
}

private struct AllWorkspacesSidebarButton: View {
  let count: Int
  let selected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: "square.stack.3d.up").foregroundStyle(.secondary).frame(width: 18)
        Text("All Workspaces").lineLimit(1)
        Spacer(minLength: 6)
        SidebarCount(count: count)
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("workspace-all").listRowBackground(
      selected ? Color.accentColor.opacity(0.16) : Color.clear)
  }
}

private struct EmptyLogbookView: View {
  let scope: EntryScope

  var body: some View {
    ContentUnavailableView {
      Label(scope == .current ? "No Current Work" : "No Matching Entries", systemImage: "book.closed")
    } description: {
      Text(
        scope == .current
          ? "Add a workspace to discover local Git work, or register the MCP server to attach session ownership and themes."
          : "No logbook entries match this scope.")
    } actions: {
      if scope == .current { SettingsLink { Label("Set Up Harness Integrations", systemImage: "puzzlepiece.extension") } }
    }
  }
}

private struct NoSearchResultsView: View {
  @Binding var query: String

  var body: some View {
    ContentUnavailableView {
      Label("No Results", systemImage: "magnifyingglass")
    } description: {
      Text("Nothing in the selected workspace and scope matches “\(query)”.")
    } actions: {
      Button("Clear Search") { query = "" }.accessibilityIdentifier("search-clear")
    }
  }
}

private struct EmptyAttentionView: View {
  let filter: AttentionFilter

  var body: some View {
    ContentUnavailableView(
      "No \(filter.rawValue) Work", systemImage: filter.symbol,
      description: Text("Nothing in the selected workspace needs this kind of attention."))
  }
}

private struct ThemeCard: View {
  @Environment(\.maintenanceActions) private var maintenance
  let group: ThemeGroup
  let isPinned: Bool
  let onSetPinned: (_ pinned: Bool) -> Void
  let isExpanded: Bool
  let onToggle: () -> Void
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  var body: some View {
    let repositories = group.repositories
    let owners = group.items.groupedBySession().compactMap { $0.items.first?.sessionLabel }
    return Card {
      HStack(spacing: 0) {
        Button(action: onToggle) {
          HStack(alignment: .center, spacing: 12) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
              .frame(width: 12)
            Mark(symbol: "square.grid.2x2.fill", color: .indigo)
            VStack(alignment: .leading, spacing: 3) {
              HStack(spacing: 6) {
                Text(group.name).font(.title3.weight(.semibold))
                if isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Pinned") }
              }
              Text(owners.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).accessibilityLabel(
                "Sessions: \(owners.joined(separator: ", "))"
              ).help(owners.joined(separator: "\n"))
              if maintenance.archivedThemes.contains(group.name) { Text("Archived theme").font(.caption).foregroundStyle(.secondary) }
              Text("\(repositories.count) repositor\(repositories.count == 1 ? "y" : "ies") · \(group.items.count) work items").font(
                .caption
              ).foregroundStyle(.secondary)
            }
            Spacer()
            PRAggregate(group: group)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).padding(14).accessibilityIdentifier("theme-\(group.id)").help(
          isExpanded ? "Collapse \(group.name)" : "Expand \(group.name)"
        ).contextMenu { actions }
        ThemeMaintenanceMenu(identifier: "theme-actions-\(group.id)", commands: commands).fixedSize().padding(.trailing, 14)
      }.modifier(WorkHeader(height: maintenance.archivedThemes.contains(group.name) ? 100 : 84))

      if isExpanded {
        Divider()
        VStack(spacing: 0) {
          ForEach(Array(repositories.enumerated()), id: \.element.id) { index, repository in
            RepositorySection(repository: repository, showTheme: false, showSession: true, onSetStatus: onSetStatus)
            if index < repositories.count - 1 { Divider() }
          }
        }
      }
    }
  }

  private var commands: [ThemeMaintenanceCommand] {
    [
      ThemeMaintenanceCommand(title: isPinned ? "Unpin Theme" : "Pin Theme", action: { onSetPinned(!isPinned) }),
      ThemeMaintenanceCommand(title: "Clean Up…", action: { maintenance.cleanup(.theme(group.name)) }),
      ThemeMaintenanceCommand(
        title: maintenance.archivedThemes.contains(group.name) ? "Restore Theme" : "Archive Theme…",
        action: { maintenance.archive(group.name, !maintenance.archivedThemes.contains(group.name)) }),
    ]
  }

  @ViewBuilder private var actions: some View {
    ForEach(Array(commands.enumerated()), id: \.offset) { index, command in
      if index > 0 { Divider() }
      Button(command.title, action: command.action)
    }
  }
}

private struct UnassignedDiscoveriesCard: View {
  let items: [DiscoveredWork]
  var title = "Unassigned discoveries"

  private var repositories: [DiscoveryRepositoryGroup] {
    Dictionary(grouping: items, by: \.repositoryPath).compactMap { path, values in
      guard let first = values.first else { return nil }
      return DiscoveryRepositoryGroup(path: path, name: first.repositoryName, items: values)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  var body: some View {
    let repositories = self.repositories
    return Card {
      HStack(alignment: .top, spacing: 12) {
        Mark(symbol: "sparkle.magnifyingglass", color: .orange)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(.title3.weight(.semibold))
          Text("\(repositories.count) repositories · \(items.count) branches without a session claim").font(.caption).foregroundStyle(
            .secondary)
        }
        Spacer()
        Text("Needs triage").font(.caption.weight(.semibold)).foregroundStyle(.orange).padding(.horizontal, 8).padding(.vertical, 4)
          .background(.orange.opacity(0.11), in: Capsule())
      }.padding(14)

      Divider()
      VStack(spacing: 0) {
        ForEach(Array(repositories.enumerated()), id: \.element.id) { index, repository in
          VStack(alignment: .leading, spacing: 0) {
            HStack {
              Label(repository.name, systemImage: "shippingbox").font(.headline)
              Spacer()
              Text("\(repository.items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 5).modifier(WorkHeader(height: 36))
            DiscoveryList(items: repository.items)
          }.padding(.bottom, 6)
          if index < repositories.count - 1 { Divider() }
        }
      }
    }
  }
}

private struct DiscoveryRepositoryGroup: Identifiable {
  let path: String
  let name: String
  let items: [DiscoveredWork]
  var id: String { path }
}

private struct RepositoryCard: View {
  @Environment(\.maintenanceActions) private var maintenance
  let inventory: RepositoryInventory
  let isExpanded: Bool
  let onToggle: () -> Void
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  private var pullRequests: [WorkItem] { inventory.claims.filter(\.isPullRequest) }
  private var localBranches: [WorkItem] { inventory.claims.filter { !$0.isPullRequest } }
  private var themes: [String] { Array(Set(inventory.claims.map(\.theme))).sorted() }

  var body: some View {
    Card {
      Button(action: onToggle) {
        HStack(alignment: .center, spacing: 12) {
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .frame(width: 12)
          Mark(symbol: "shippingbox.fill", color: .blue)
          VStack(alignment: .leading, spacing: 3) {
            Text(inventory.name).font(.title3.weight(.semibold))
            Text(inventory.path.abbreviatedPath).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(
              .middle)
          }
          Spacer()
          if !themes.isEmpty {
            Label("\(themes.count) theme\(themes.count == 1 ? "" : "s")", systemImage: "square.grid.2x2").font(.caption).foregroundStyle(
              .secondary)
          }
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).padding(14).accessibilityIdentifier("repository-\(inventory.id)").help(
        isExpanded ? "Collapse \(inventory.name)" : "Expand \(inventory.name)"
      ).contextMenu { Button("Clean Up…") { maintenance.cleanup(.repository(inventory.path)) } }.modifier(WorkHeader(height: 64))

      if isExpanded {
        Divider()
        VStack(alignment: .leading, spacing: 0) {
          if !pullRequests.isEmpty {
            SectionLabel(title: "Pull requests", count: pullRequests.count)
            ItemList(items: pullRequests, showTheme: true, showSession: true, onSetStatus: onSetStatus)
          }
          if !localBranches.isEmpty {
            SectionLabel(title: "Claimed local branches", count: localBranches.count)
            ItemList(items: localBranches, showTheme: true, showSession: true, onSetStatus: onSetStatus)
          }
          if !inventory.discoveries.isEmpty {
            SectionLabel(title: "Unclaimed discoveries", count: inventory.discoveries.count)
            DiscoveryList(items: inventory.discoveries)
          }
        }.padding(.bottom, 6)
      }
    }
  }
}

private struct RepositorySection: View {
  let repository: RepositoryGroup
  let showTheme: Bool
  let showSession: Bool
  var showHeader = true
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showHeader {
        HStack {
          Label(repository.name, systemImage: "shippingbox").font(.headline)
          Spacer()
          Text("\(repository.items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 6).modifier(WorkHeader(height: 36))
      }

      if !repository.pullRequests.isEmpty {
        SectionLabel(title: "Pull requests", count: repository.pullRequests.count)
        ItemList(items: repository.pullRequests, showTheme: showTheme, showSession: showSession, onSetStatus: onSetStatus)
      }

      if !repository.localBranches.isEmpty {
        SectionLabel(title: "Local branches", count: repository.localBranches.count)
        ItemList(items: repository.localBranches, showTheme: showTheme, showSession: showSession, onSetStatus: onSetStatus)
      }
    }.padding(.bottom, 6)
  }
}

private struct SessionCard: View {
  @Environment(\.openWindow) private var openWindow
  @Environment(\.activityEvaluationDate) private var activityEvaluationDate
  let group: SessionGroup
  let isExpanded: Bool
  let onToggle: () -> Void
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  var body: some View {
    Card {
      HStack(spacing: 12) {
        Button(action: onToggle) {
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .frame(width: 12, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("session-\(group.id)").help(
          isExpanded ? "Collapse \(group.harness.displayHarnessName) session" : "Expand \(group.harness.displayHarnessName) session")
        HarnessMark(harness: group.harness)
        VStack(alignment: .leading, spacing: 3) {
          Text(group.items.first?.sessionTitle ?? group.harness.displayHarnessName).font(.headline).help(
            group.items.first?.sessionTitle ?? group.harness.displayHarnessName)
          HStack(spacing: 6) {
            if group.items.first?.sessionTitle != nil { Text(group.harness.displayHarnessName).font(.caption) }
            Text(group.sessionID).font(.caption.monospaced()).lineLimit(1)
            Button {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(group.sessionID, forType: .string)
            } label: {
              Image(systemName: "doc.on.doc").font(.caption2)
            }.buttonStyle(.plain).help("Copy session ID")
          }.foregroundStyle(.secondary)
        }
        Spacer()
        Button("Message Session…", systemImage: "bubble.left") {
          openWindow(id: "compose-message", value: SessionAddress(harness: group.harness, sessionID: group.sessionID).key)
        }.labelStyle(.iconOnly).help("Message this session")
        if group.isDrifted(at: activityEvaluationDate) {
          Label("Session drifted", systemImage: "arrow.triangle.2.circlepath").font(.caption.weight(.medium)).foregroundStyle(.orange)
        } else if group.isStale(at: activityEvaluationDate) {
          Label("Session stale", systemImage: "zzz").font(.caption.weight(.medium)).foregroundStyle(.orange)
        } else {
          CalmRelativeTime(date: group.lastActivityAt).font(.caption).foregroundStyle(.secondary)
        }
      }.padding(14).modifier(WorkHeader(height: 64))

      if isExpanded {
        Divider()
        ItemList(items: group.items, showTheme: true, showSession: false, onSetStatus: onSetStatus)
      }
    }
  }
}

private struct PRAggregate: View {
  @Environment(\.maintenanceActions) private var maintenance
  let group: ThemeGroup

  var body: some View {
    HStack(spacing: 7) {
      if maintenance.showingReviewedClaims {
        Metric(value: group.pullRequests.count, label: "merged", color: .purple)
      } else if group.pullRequests.isEmpty {
        Text("No PRs").foregroundStyle(.secondary)
      } else {
        if group.openPullRequestCount > 0 { Metric(value: group.openPullRequestCount, label: "open", color: .green) }
        if group.mergedPullRequestCount > 0 { Metric(value: group.mergedPullRequestCount, label: "merged", color: .purple) }
        if group.failingCheckCount > 0 { Metric(value: group.failingCheckCount, label: "failing", color: .red) }
      }
    }.font(.caption)
  }
}

private struct Metric: View {
  let value: Int
  let label: String
  let color: Color

  var body: some View {
    Text("\(value) \(label)").fontWeight(.semibold).foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 4).background(
      color.opacity(0.11), in: Capsule())
  }
}

private struct SectionLabel: View {
  let title: String
  let count: Int

  var body: some View {
    HStack {
      Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
      Text("\(count)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
      Spacer()
    }.padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 2).modifier(WorkHeader(height: 24))
  }
}

/// Reserve the entire section so rendering a new page cannot move the scrollbar.
private struct WorkViewport<Content: View>: View {
  let count: Int
  let rowHeight: CGFloat
  @ViewBuilder let content: (_ range: Range<Int>) -> Content
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

  var body: some View {
    WorkViewportContent(count: count, rowHeight: rowHeight, voiceOver: voiceOver, switchControl: switchControl, content: content)
  }
}

/// Applies the viewport policy independently of the native assistive-service environment.
struct WorkViewportContent<Content: View>: View {
  let count: Int
  let rowHeight: CGFloat
  let voiceOver: Bool
  let switchControl: Bool
  @ViewBuilder let content: (_ range: Range<Int>) -> Content

  var body: some View {
    if voiceOver || switchControl {
      // Assistive navigation can reach a control before it is scrolled into view.
      content(0..<count)
    } else {
      GeometryReader { geometry in
        let viewport = geometry.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: geometry.size)
        // Keep neighboring controls ready for wheel events and keyboard focus.
        let start = min(count, max(0, Int(floor(viewport.minY / rowHeight)) - 2))
        let end = min(count, max(start, Int(ceil(viewport.maxY / rowHeight)) + 2))
        if start < end { content(start..<end).offset(y: CGFloat(start) * rowHeight) }
      }.frame(height: rowHeight * CGFloat(count))
    }
  }
}

private struct WorkHeader: ViewModifier {
  @ScaledMetric private var height: CGFloat

  init(height: CGFloat) { _height = ScaledMetric(wrappedValue: height, relativeTo: .body) }

  func body(content: Content) -> some View { WorkViewport(count: 1, rowHeight: height) { _ in content.lineLimit(1).frame(height: height) } }
}

private struct WorkRows<Item: Identifiable, Row: View>: View {
  let items: [Item]
  @ViewBuilder var row: (_ item: Item) -> Row
  @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 96

  var body: some View {
    WorkViewport(count: items.count, rowHeight: rowHeight) { range in
      VStack(spacing: 0) {
        ForEach(items[range]) { item in
          row(item).frame(height: rowHeight).overlay(alignment: .bottom) {
            if item.id != items.last?.id { Divider().padding(.leading, 50) }
          }
        }
      }
    }
  }
}

private struct ItemList: View {
  let items: [WorkItem]
  let showTheme: Bool
  let showSession: Bool
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  var body: some View {
    WorkRows(items: items) { item in WorkItemRow(item: item, showTheme: showTheme, showSession: showSession, onSetStatus: onSetStatus) }
  }
}

private struct DiscoveryList: View {
  let items: [DiscoveredWork]

  var body: some View { WorkRows(items: items) { item in DiscoveredWorkRow(item: item) } }
}

private struct DiscoveredWorkRow: View {
  @Environment(\.maintenanceActions) private var maintenance
  let item: DiscoveredWork

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: item.worktreePath == nil ? "arrow.triangle.branch" : "square.stack.3d.up").frame(width: 22).foregroundStyle(.orange)
        .padding(.top, 2)
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Text(item.lastCommitSubject).font(.body.weight(.medium)).lineLimit(2)
          Spacer(minLength: 12)
          Text("Unclaimed").font(.caption.weight(.semibold)).foregroundStyle(.orange).padding(.horizontal, 8).padding(.vertical, 3)
            .background(.orange.opacity(0.12), in: Capsule())
        }
        HStack(spacing: 7) {
          Text(item.branch).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
          if item.worktreePath != nil { Chip(text: "Worktree", symbol: "square.stack.3d.up") }
          if item.isDirty { Chip(text: "Modified", symbol: "circle.fill") }
          if item.isOutsideWorkspace { Chip(text: "Outside workspace", symbol: "arrow.up.right.square") }
        }
        HStack(spacing: 10) {
          if let upstream = item.upstream { Label(upstream, systemImage: "arrow.up.arrow.down").lineLimit(1) }
          if let date = item.lastCommitAt {
            Label {
              CalmRelativeTime(date: date)
            } icon: {
              Image(systemName: "clock")
            }
          }
          if let worktreePath = item.worktreePath {
            Label(worktreePath.abbreviatedPath, systemImage: "folder").lineLimit(1).truncationMode(.middle)
          }
        }.font(.caption).foregroundStyle(.secondary)
      }
    }.padding(.horizontal, 14).padding(.vertical, 9).contextMenu {
      Button("Clean Up…") {
        maintenance.cleanup(
          .entry(repository: item.repositoryPath, branch: item.isDetachedCheckout ? nil : item.branch, worktreePath: item.worktreePath))
      }
      Button("Open in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.worktreePath ?? item.repositoryPath)])
      }
      Button("Copy Branch Name") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.branch, forType: .string)
      }
    }
  }
}

private struct WorkItemRow: View {
  @Environment(\.openWindow) private var openWindow
  @Environment(\.maintenanceActions) private var maintenance
  @Environment(\.activityEvaluationDate) private var activityEvaluationDate
  let item: WorkItem
  let showTheme: Bool
  let showSession: Bool
  let onSetStatus: (_ status: WorkStatus, _ item: WorkItem) -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: item.isPullRequest ? "arrow.triangle.pull" : "arrow.triangle.branch").font(.title3).frame(width: 22)
        .foregroundStyle(item.isPullRequest ? Color.accentColor : Color.secondary).padding(.top, 2)

      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Text(item.summary).font(.body.weight(.medium)).lineLimit(2)
          Spacer(minLength: 12)
          StatusBadge(status: item.status, activityState: item.activityState(at: activityEvaluationDate))
        }

        HStack(spacing: 7) {
          if let value = item.pullRequestURL, let url = URL(string: value) {
            Link(destination: url) { Text(pullRequestLabel(value)).font(.callout.weight(.semibold)) }.pointingHandCursor().help(
              "Open \(pullRequestLabel(value)) in your browser")
            if let state = maintenance.showingReviewedClaims ? .merged : item.pullRequestState { PRStateBadge(state: state) }
          } else {
            Text("Branch").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          }
          Text(item.branch).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
          if showTheme { Chip(text: item.theme, symbol: "square.grid.2x2") }
          if showSession {
            Button {
              openWindow(id: "compose-message", value: SessionAddress(harness: item.harness, sessionID: item.sessionID).key)
            } label: {
              Chip(text: item.sessionLabel, symbol: "bubble.left")
            }.buttonStyle(.plain).pointingHandCursor().help("Message session · \(item.sessionID)").accessibilityIdentifier(
              "message-session-\(item.id)"
            ).accessibilityLabel("Message \(item.sessionLabel) · \(item.harness.displayHarnessName) · \(item.sessionID)")
          }
        }

        HStack(spacing: 10) {
          if let row = maintenance.reviewedClaim(item) {
            if let scope = CleanupScope.reviewed([row]) {
              CheckoutIndicator(association: maintenance.association(item))
              Button("Clean Up Local Git…") { maintenance.cleanup(scope) }.controlSize(.small).accessibilityIdentifier(
                "ready-cleanup-\(item.id)")
            } else {
              Label("No local branch", systemImage: "checkmark.circle")
            }
          } else {
            CheckoutIndicator(association: maintenance.association(item))
          }
          if item.isPullRequest, item.checkStatus != .unknown { CheckBadge(status: item.checkStatus) }
          Label {
            CalmRelativeTime(date: item.heartbeatAt)
          } icon: {
            Image(systemName: "waveform.path.ecg")
          }
        }.font(.caption).foregroundStyle(.secondary)
      }
    }.padding(.horizontal, 14).padding(.vertical, 9).contextMenu {
      Button("Clean Up…") {
        maintenance.cleanup(.entry(repository: item.repositoryPath, branch: item.branch, worktreePath: item.worktreePath))
      }
      Button("Open Repository in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.repositoryPath)]) }
      Button("Copy Branch Name") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.branch, forType: .string)
      }
      Divider()
      Menu("Set Status") { ForEach(WorkStatus.allCases, id: \.self) { status in Button(status.displayName) { onSetStatus(status, item) } } }
    }
  }

  private func pullRequestLabel(_ value: String) -> String {
    guard let url = URL(string: value) else { return "Pull request" }
    let parts = url.pathComponents
    if let marker = parts.firstIndex(of: "pull"), marker + 1 < parts.count { return "PR #\(parts[marker + 1])" }
    return "Pull request"
  }
}

struct CalmRelativeTime: View {
  let date: Date

  var body: some View {
    TimelineView(.periodic(from: .now, by: 60)) { context in Text(date.calmRelativeDescription(relativeTo: context.date)) }
  }
}

@MainActor extension Date {
  private static let dayHourFormatter = relativeFormatter(units: [.day, .hour])
  private static let hourMinuteFormatter = relativeFormatter(units: [.hour, .minute])
  private static let minuteFormatter = relativeFormatter(units: [.minute])

  private static func relativeFormatter(units: NSCalendar.Unit) -> DateComponentsFormatter {
    let formatter = DateComponentsFormatter()
    formatter.calendar = .autoupdatingCurrent
    formatter.unitsStyle = .abbreviated
    formatter.maximumUnitCount = 2
    formatter.zeroFormattingBehavior = .dropAll
    formatter.allowedUnits = units
    return formatter
  }

  func calmRelativeDescription(relativeTo now: Date) -> String {
    let elapsed = now.timeIntervalSince(self)
    guard elapsed >= 60 else { return "Just now" }
    let formatter: DateComponentsFormatter
    if elapsed >= 86_400 {
      formatter = Self.dayHourFormatter
    } else if elapsed >= 3_600 {
      formatter = Self.hourMinuteFormatter
    } else {
      formatter = Self.minuteFormatter
    }
    return formatter.string(from: elapsed) ?? "Just now"
  }
}

private struct Chip: View {
  let text: String
  let symbol: String

  var body: some View {
    Label(text, systemImage: symbol).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 7).padding(.vertical, 2).background(
      .quaternary, in: Capsule())
  }
}

private struct PRStateBadge: View {
  let state: PullRequestState
  var body: some View { Text(state.rawValue.capitalized).font(.caption2.weight(.semibold)).foregroundStyle(state.color) }
}

private struct CheckBadge: View {
  let status: CheckStatus
  var body: some View { Label(status.label, systemImage: status.symbol).font(.caption2.weight(.semibold)).foregroundStyle(status.color) }
}

private struct Card<Content: View>: View {
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(spacing: 0, content: content).background(
      Color(nsColor: .underPageBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
    ).overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.separator.opacity(0.38), lineWidth: 1) }
      .accessibilityElement(children: .contain)
  }
}

private struct Mark: View {
  let symbol: String
  let color: Color
  var body: some View {
    Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(color).frame(width: 32, height: 32).background(
      color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

private struct HarnessMark: View {
  let harness: String
  var body: some View { Mark(symbol: harness.harnessSymbol, color: harness.harnessColor) }
}

private struct StatusBadge: View {
  let status: WorkStatus
  let activityState: WorkActivityState
  var body: some View {
    Text(label).font(.caption.weight(.semibold)).foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 3).background(
      color.opacity(0.12), in: Capsule())
  }
  private var label: String {
    switch activityState {
    case .current: status.displayName
    case .stale: "Stale"
    case .drifted: "Drifted"
    }
  }
  private var color: Color {
    if activityState == .drifted { return .orange }
    if activityState == .stale { return .secondary }
    return switch status {
    case .active: .green
    case .waiting: .blue
    case .blocked: .red
    case .completed: .gray
    case .abandoned: .orange
    }
  }
}

extension WorkStatus { var displayName: String { rawValue.capitalized } }

extension String { var abbreviatedPath: String { (self as NSString).abbreviatingWithTildeInPath } }

private extension PullRequestState {
  var color: Color {
    switch self {
    case .draft: .gray
    case .open: .green
    case .merged: .purple
    case .closed: .red
    }
  }
}

private extension CheckStatus {
  var label: String {
    switch self {
    case .unknown: "Unknown"
    case .pending: "Checks pending"
    case .passing: "Checks passing"
    case .failing: "Checks failing"
    }
  }
  var symbol: String {
    switch self {
    case .unknown: "questionmark.circle"
    case .pending: "clock"
    case .passing: "checkmark.circle.fill"
    case .failing: "xmark.circle.fill"
    }
  }
  var color: Color {
    switch self {
    case .unknown: .gray
    case .pending: .orange
    case .passing: .green
    case .failing: .red
    }
  }
}

extension String {
  var displayHarnessName: String {
    switch lowercased() {
    case "codex": "Codex"
    case "claude", "claude-code": "Claude Code"
    case "grok", "grok-build": "Grok Build"
    case "cursor": "Cursor"
    case "opencode": "OpenCode"
    default: capitalized
    }
  }
  var harnessSymbol: String {
    switch lowercased() {
    case "codex": "terminal.fill"
    case "claude", "claude-code": "sparkles"
    case "grok", "grok-build": "asterisk"
    case "cursor": "cursorarrow.rays"
    default: "cpu"
    }
  }
  var harnessColor: Color {
    switch lowercased() {
    case "codex": .green
    case "claude", "claude-code": .orange
    case "grok", "grok-build": .purple
    case "cursor": .blue
    default: .gray
    }
  }
}

private extension View { func pointingHandCursor() -> some View { modifier(CursorModifier(cursor: .pointingHand)) } }

private struct CursorModifier: ViewModifier {
  let cursor: NSCursor
  @State private var isActive = false

  func body(content: Content) -> some View {
    content.onContinuousHover { phase in
      switch phase {
      case .active:
        guard !isActive else { return }
        cursor.push()
        isActive = true
      case .ended: resetCursor()
      }
    }.onDisappear(perform: resetCursor)
  }

  private func resetCursor() {
    guard isActive else { return }
    NSCursor.pop()
    isActive = false
  }
}

private extension WorkItem { var sessionLabel: String { "\(harness.displayHarnessName) · \(sessionTitle ?? String(sessionID.suffix(8)))" } }
