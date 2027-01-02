import Foundation
import LogbookCore
import Observation

package enum WorkspaceLens: String, CaseIterable, Identifiable {
  case themes = "Themes"
  case sessions = "Sessions"

  package var id: String { rawValue }

  var symbol: String {
    switch self {
    case .themes: "square.grid.2x2"
    case .sessions: "terminal"
    }
  }
}

enum EntryScope: String, CaseIterable, Identifiable {
  case current = "Current"
  case archived = "Archived"
  case all = "All"

  var id: String { rawValue }

  var explanation: String {
    switch self {
    case .current: "Active claims and discoveries"
    case .archived: "Archived themes, completed and abandoned claims"
    case .all: "Current and archived work"
    }
  }

  func includes(_ item: WorkItem, archivedThemes: Set<String> = []) -> Bool {
    switch self {
    case .current: item.status.isOpen && !archivedThemes.contains(item.theme)
    case .archived: !item.status.isOpen || archivedThemes.contains(item.theme)
    case .all: true
    }
  }
}

enum AttentionFilter: String, Identifiable {
  case unclaimed = "Unclaimed"
  case stale = "Stale"
  case drifted = "Drifted"
  case readyToClose = "Ready to close"

  var id: String { rawValue }

  var symbol: String {
    switch self {
    case .unclaimed: "person.crop.circle.badge.questionmark"
    case .stale: "zzz"
    case .drifted: "arrow.triangle.2.circlepath"
    case .readyToClose: "checklist"
    }
  }
}

enum SidebarScanStatus: Equatable {
  case unconfigured
  case ready
  case scanning
  case incomplete([String])
  case activityLimited([String])
  case storageError(String)
  case configurationError(String)

  var title: String {
    switch self {
    case .unconfigured: "Add a workspace"
    case .ready: "Ready"
    case .scanning: "Scanning…"
    case .incomplete: "Scan incomplete"
    case .activityLimited: "Activity limited"
    case .storageError: "Storage error"
    case .configurationError: "Configuration needs attention"
    }
  }

  var help: String {
    switch self {
    case .unconfigured: "Add a workspace to discover local branches and worktrees"
    case .ready: "Logbook is ready"
    case .scanning: "Scanning configured workspaces and recent harness activity"
    case .incomplete(let diagnostics): diagnostics.joined(separator: "\n")
    case .activityLimited(let diagnostics): diagnostics.joined(separator: "\n")
    case .storageError(let message): message
    case .configurationError(let message):
      "\(message)\nLogbook is still using the workspaces it loaded before. Open Settings → Workspaces to correct the file."
    }
  }
}

enum CleanupScope: Equatable, Sendable {
  case theme(String)
  case repository(String)
  case entry(repository: String, branch: String?, worktreePath: String? = nil)
  case reviewedClaims([CleanupTarget])
  /// The worktrees of a workspace whose branches are merged.
  case merged([CleanupTarget], in: String)

  static func reviewed(_ rows: [ReviewedClaim]) -> Self? {
    let targets = rows.compactMap { row -> CleanupTarget? in
      guard let head = row.localHead else { return nil }
      return CleanupTarget(
        repositoryPath: row.item.repositoryPath, branch: row.item.branch, worktreePath: row.item.worktreePath, reviewedHead: head)
    }
    return targets.isEmpty ? nil : .reviewedClaims(targets)
  }

  var title: String {
    switch self {
    case .reviewedClaims: "Reviewed Claims"
    case .theme(let name): name
    case .merged(_, let workspace): workspace
    case .repository(let path): URL(fileURLWithPath: path).lastPathComponent
    case .entry(_, let branch, let path): branch ?? path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Local worktree"
    }
  }
}

struct CleanupPresentation: Identifiable {
  let id = UUID()
  let scope: CleanupScope
  var includeIgnoredFiles = false
  var discardLocalChanges = false
}

@Observable @MainActor package final class LogbookModel {
  @ObservationIgnored private var actionTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var workspaceOrderTask: Task<Void, Never>?
  @ObservationIgnored private var workspaceOrderID: UUID?
  private var inventory = WorkspaceInventory()
  @ObservationIgnored private var storeRequest = 0
  @ObservationIgnored private var storeRevision = 0
  private(set) var claimReview = ClaimReviewService.Report()
  private(set) var checkingClaims = false
  var claimReviewRevision = 0
  private var claimReviewGeneration = UUID()
  private var lastClaimReview: Date?
  private(set) var claimCompletionRefreshError: String?
  private(set) var skippedClaimReasons: [String: String] = [:]
  private var claimReviewBasis = ScanBasis([])
  private let reviewService: ClaimReviewService?
  let reviews: ReviewModel
  let checks: CheckModel
  private let store: LogbookStore
  private let discovery: any WorkDiscovering
  private let harnessActivityDiscovery: any HarnessActivityDiscovering
  private let now: @Sendable () -> Date
  private(set) var items: [WorkItem] = []
  private(set) var workspaces: [WorkspaceRoot] = []
  private(set) var discoveredWork: [DiscoveredWork] = []
  private var repositoryStatuses: [RepositoryStatus] = []
  var repositories: [RepositoryEntry] { inventory.repositories }
  var unlistedRepositories: [UnlistedRepository] { inventory.unlisted }
  private(set) var detectedHarnessActivity: [DetectedHarnessActivity] = []
  private(set) var archivedThemes: Set<String> = []
  private(set) var checkoutAssociations: [String: CheckoutAssociation] = [:]
  private var associationItems: [String: WorkItem] = [:]
  var cleanupPresentation: CleanupPresentation?
  private(set) var cleanupCandidates: [LocalCleanupCandidate] = []
  private(set) var cleanupResults: [LocalCleanupResult] = []
  private(set) var cleanupError: String?
  private(set) var isCheckingCleanupMerges = false
  private(set) var cleanupVerificationIssues: [String: String] = [:]
  @ObservationIgnored private var cleanupMergeEvidence: [CleanupMergeEvidence] = []
  private(set) var isPreparingCleanup = false
  private(set) var isExecutingCleanup = false
  @ObservationIgnored private var cleanupTask: Task<Void, Never>?
  @ObservationIgnored var maintenance: LocalGitMaintenance
  @ObservationIgnored private let runtime: LogbookRuntime
  @ObservationIgnored private let configuration: ConfigurationStore
  @ObservationIgnored private let findRepositories: @Sendable (_ folder: URL) throws -> [String]
  private(set) var configurationError: String?
  /// What the file said when it could last be read.
  ///
  /// Nil until the file could be read. The workspaces of an earlier one are in use then, but nobody knows what it says about them.
  private(set) var configured: LogbookConfiguration?
  /// Repositories whose remote the user wants to decide about later, for as long as Logbook is running.
  var postponedRemotes: Set<RepositoryEntry.ID> = []
  /// Why the last change from the sidebar was not saved. Separate from `configurationError`, which every refresh decides again, so the reason
  /// stays until the user dismisses it.
  var refusedChange: String?
  /// What the user is asked about.
  var removal: Removal?
  @ObservationIgnored var cleanupInspectionFinished: (@Sendable () -> Void)?
  private(set) var isRefreshing = false
  private(set) var isDiscovering = false
  /// Changes when a scan has been published, so that what is read beside the scan can be read again.
  private(set) var scanRevision = 0
  private(set) var errorMessage: String?
  private(set) var discoveryIssues: [ScanDiagnostic] = []
  var discoveryDiagnostics: [String] { discoveryIssues.map(\.message) }
  private(set) var lastDiscoveryAt: Date?
  private var scanPersistenceError: String?
  private var lastScanBasis: ScanBasis?
  @ObservationIgnored private var hasChangedDuringScan = false
  enum InventorySource { case store, scan }
  @ObservationIgnored var inventoryPrepared: (@Sendable (InventorySource) -> Void)?
  @ObservationIgnored var beforeScanPublication: (() -> Void)?
  @ObservationIgnored var scanTimestampsPersisted: (() -> Void)?
  package var selectedLens: WorkspaceLens = .themes
  var selectedScope: EntryScope = .current
  /// Without one, everything is listed.
  var selectedAttention: AttentionFilter?
  var selectedWorkspaceID: String?
  package var searchText = ""

  package init(
    runtime: LogbookRuntime, store: LogbookStore, discovery: any WorkDiscovering, harnessActivityDiscovery: any HarnessActivityDiscovering,
    configuration: ConfigurationStore, findRepositories: @escaping @Sendable (_ folder: URL) throws -> [String], checkRunner: CheckRunner,
    queueCodex: @escaping @Sendable (_ sessionID: String, _ notice: String) throws -> Bool, reviewService: ClaimReviewService? = nil
  ) {
    let notify = { @Sendable (message: SessionMessage) in
      if message.recipient.harness == WakeHarness.codex.rawValue { try store.deliverCodexMessage(message, queue: queueCodex) }
    }
    reviews = ReviewModel(store: store, notify: notify)
    checks = CheckModel(runtime: runtime, store: store, reader: RepositoryReader(runtime: runtime), runner: checkRunner, notify: notify)
    self.configuration = configuration
    self.findRepositories = findRepositories
    self.reviewService = reviewService
    self.runtime = runtime
    self.store = store
    self.discovery = discovery
    self.harnessActivityDiscovery = harnessActivityDiscovery
    self.now = runtime.now
    self.maintenance = LocalGitMaintenance(runtime: runtime)
  }

  func waitForRefresh() async throws { try await runtime.sleep(.seconds(2)) }

  package var selectedWorkspace: WorkspaceRoot? { workspaces.first { $0.id == selectedWorkspaceID } }
  private var hasCurrentScan: Bool { lastDiscoveryAt != nil && lastScanBasis == ScanBasis(workspaces) }
  /// For Activity, which also says when a scan is under way.
  var sidebarScanStatus: SidebarScanStatus {
    switch lastScanStatus {
    case .storageError, .configurationError, .unconfigured: lastScanStatus
    case .ready, .scanning, .incomplete, .activityLimited: isDiscovering ? .scanning : lastScanStatus
    }
  }
  /// What is wrong, or how the last scan went. It is `.scanning` only while the first scan for these workspaces runs. The other tabs go by this
  /// one, because a problem that lasts would otherwise disappear during each scan.
  var lastScanStatus: SidebarScanStatus {
    if let errorMessage = errorMessage ?? scanPersistenceError { return .storageError(errorMessage) }
    if let configurationError { return .configurationError(configurationError) }
    if workspaces.isEmpty { return .unconfigured }
    guard hasCurrentScan else {
      return isDiscovering ? .scanning : .incomplete(["No completed scan for the current workspaces; reload to retry."])
    }
    if discoveryIssues.contains(where: { $0.kind == .inventory }) { return .incomplete(discoveryDiagnostics) }
    if !discoveryIssues.isEmpty { return .activityLimited(discoveryDiagnostics) }
    return .ready
  }
  var currentScanIssues: [ScanDiagnostic] {
    if hasCurrentScan { return discoveryIssues }
    return [ScanDiagnostic(message: "No completed scan for the current workspaces; reload to retry.")]
  }
  /// What the scan couldn’t read of a workspace. Limited activity only concerns what sessions did.
  func unreadParts(of workspace: WorkspaceRoot) -> [ScanDiagnostic] {
    currentScanIssues.filter { $0.kind == .inventory && workspaces.concerned(by: $0.scope).map(\.id).contains(workspace.id) }
  }
  var activityEvaluationDate: Date { now() }
  private var scopedInventory: WorkspaceInventory.Contents {
    guard let selectedWorkspace else { return inventory.all }
    return inventory.byWorkspace[selectedWorkspace.id] ?? WorkspaceInventory.Contents()
  }
  var workspaceFilteredItems: [WorkItem] { scopedInventory.items }
  var workspaceFilteredDiscoveries: [DiscoveredWork] { scopedInventory.discoveries }
  var visibleItems: [WorkItem] {
    let activityEvaluationDate = now()
    return workspaceFilteredItems.filter { selectedScope.includes($0, archivedThemes: archivedThemes) }.filter { item in
      switch selectedAttention {
      case .none: true
      case .unclaimed: false
      case .readyToClose: readyClaim(item) != nil
      case .stale: item.isStale(at: activityEvaluationDate)
      case .drifted: item.isDrifted(at: activityEvaluationDate)
      }
    }.filter(matchesSearch)
  }
  var visibleDiscoveries: [DiscoveredWork] {
    guard selectedScope != .archived, selectedAttention == nil || selectedAttention == .unclaimed else { return [] }
    return unclaimedDiscoveries.filter(matchesSearch)
  }
  package func title(for address: SessionAddress) -> String? {
    inventory.all.items.first {
      ActivityReconciler.sameIdentity($0.sessionID, as: address.sessionID)
        && ActivityReconciler.sameIdentity($0.harness, as: address.harness)
    }?.sessionTitle
  }

  var themeGroups: [ThemeGroup] { visibleItems.groupedByTheme() }
  var sessionGroups: [SessionGroup] { visibleItems.groupedBySession() }
  var isSearching: Bool { !searchTerms.isEmpty }
  var currentCount: Int { scopedInventory.currentCount(archivedThemes: archivedThemes) }
  var staleCount: Int {
    let activityEvaluationDate = now()
    return workspaceFilteredItems.count { !archivedThemes.contains($0.theme) && $0.isStale(at: activityEvaluationDate) }
  }
  var driftedCount: Int {
    let activityEvaluationDate = now()
    return workspaceFilteredItems.count { !archivedThemes.contains($0.theme) && $0.isDrifted(at: activityEvaluationDate) }
  }
  var unclaimedCount: Int { unclaimedDiscoveries.count }
  var hasVisibleContent: Bool {
    switch selectedLens {
    case .themes: !themeGroups.isEmpty || !visibleDiscoveries.isEmpty
    case .sessions: !sessionGroups.isEmpty || !visibleDiscoveries.isEmpty
    }
  }

  var unclaimedDiscoveries: [DiscoveredWork] { scopedInventory.unclaimed }

  func count(for lens: WorkspaceLens) -> Int {
    switch lens {
    case .themes: themeGroups.count + (visibleDiscoveries.isEmpty ? 0 : 1)
    case .sessions: sessionGroups.count + (visibleDiscoveries.isEmpty ? 0 : 1)
    }
  }

  func workCount(in workspace: WorkspaceRoot) -> Int {
    inventory.byWorkspace[workspace.id]?.currentCount(archivedThemes: archivedThemes) ?? 0
  }

  var allWorkspaceWorkCount: Int { inventory.all.currentCount(archivedThemes: archivedThemes) }

  /// Nothing archived needs attention, so a filter also goes back to current work.
  func selectAttention(_ filter: AttentionFilter?) {
    selectedAttention = filter
    if filter != nil { selectedScope = .current }
  }

  // Prepare the window's path memberships and inferred activity off the main actor. A scan
  // and a database refresh can finish in either order, so retry against the newly published input.
  private func refreshStoreSnapshot(recovering orderID: UUID? = nil) async throws {
    storeRequest += 1
    let request = storeRequest
    while true {
      let revision = scanRevision
      let snapshot = try await ownedBackgroundTask { [store] in try store.snapshot() }
      guard request == storeRequest else { return }
      let applicable = ScanBasis(snapshot.workspaces) == lastScanBasis
      let discoveries = applicable ? discoveredWork : []
      let statuses = applicable ? repositoryStatuses : []
      let activity = applicable ? detectedHarnessActivity : []
      let prepared = try await ownedBackgroundTask { [now, inventoryPrepared, configured] in
        defer { inventoryPrepared?(.store) }
        return WorkspaceInventory(
          items: snapshot.items, workspaces: snapshot.workspaces, discoveries: discoveries, repositories: statuses,
          harnessActivity: activity, configuration: configured ?? LogbookConfiguration(), at: now())
      }
      guard request == storeRequest, orderID == nil || orderID == workspaceOrderID else { return }
      try Task.checkCancellation()
      guard revision == scanRevision else { continue }
      items = snapshot.items
      workspaces = snapshot.workspaces
      archivedThemes = snapshot.archivedThemes
      inventory = prepared
      storeRevision += 1
      return
    }
  }

  /// What was read before stays when the file can’t be read any more.
  private func loadConfiguration() async throws {
    do {
      configured =
        try await ownedBackgroundTask { [store, configuration] in try configuration.synchronize(store) } ?? LogbookConfiguration()
      configurationError = nil
    } catch let error as CancellationError { throw error } catch { configurationError = error.localizedDescription }
  }

  package func refresh() async {
    if selectedAttention == .readyToClose, !checkingClaims, let lastClaimReview, now().timeIntervalSince(lastClaimReview) >= 300 {
      self.lastClaimReview = nil
      claimReviewRevision += 1
    }
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    do {
      try await loadConfiguration()
      try await refreshStoreSnapshot()
      if let selectedWorkspaceID, !workspaces.contains(where: { $0.id == selectedWorkspaceID }) { self.selectedWorkspaceID = nil }
      errorMessage = scanPersistenceError

      if workspaces.isEmpty || scanPersistenceError != nil || lastScanBasis != ScanBasis(workspaces) || lastDiscoveryAt == nil
        || now().timeIntervalSince(lastDiscoveryAt!) >= 60 || hasChangedDuringScan
      {
        await rescan()
      }
    } catch is CancellationError { return } catch { errorMessage = error.localizedDescription }
    do { try await ownedBackgroundTask { [store] in try store.maintainMailbox() } } catch is CancellationError { return } catch {
      errorMessage = [errorMessage, "Message cleanup: \(error.localizedDescription)"].compactMap { $0 }.joined(separator: "\n")
    }
    do { try await reviews.refresh() } catch is CancellationError { return } catch {
      errorMessage = [errorMessage, "Reviews: \(error.localizedDescription)"].compactMap { $0 }.joined(separator: "\n")
    }
  }

  /// Scans after the user changed a repository here. A scan that is under way can have read it before that, so another one follows, with the
  /// next refresh when that one is given up.
  func rescanAfterChange() { if isDiscovering { hasChangedDuringScan = true } else { startAction { [self] in await rescan() } } }

  func rescan() async {
    guard !isDiscovering else { return }
    isDiscovering = true
    defer { isDiscovering = false }
    scanLoop: while !Task.isCancelled {
      hasChangedDuringScan = false
      let roots = workspaces
      guard !roots.isEmpty else {
        discoveredWork = []
        repositoryStatuses = []
        detectedHarnessActivity = []
        discoveryIssues = []
        lastDiscoveryAt = nil
        lastScanBasis = nil
        scanRevision += 1
        if errorMessage == scanPersistenceError { errorMessage = nil }
        scanPersistenceError = nil
        return
      }
      let scannedAt = now()
      let scannedItems = items
      let scan: (DiscoveryScan<DiscoveredWork>, DiscoveryScan<DetectedHarnessActivity>, [String: CheckoutAssociation])
      do {
        scan = try await ownedBackgroundTask { [discovery, harnessActivityDiscovery, runtime] in
          let git = await discovery.scan(in: roots)
          try Task.checkCancellation()
          let harness = harnessActivityDiscovery.scan(in: roots, since: scannedAt.addingTimeInterval(-WorkItem.staleInterval))
          let associations = LocalGitMaintenance(runtime: runtime).associations(items: scannedItems, workspaces: roots)
          try Task.checkCancellation()
          return (git, harness, associations)
        }
      } catch is CancellationError { return } catch {
        errorMessage = error.localizedDescription
        return
      }
      beforeScanPublication?()
      guard !Task.isCancelled else { return }
      let scannedIDs = Set(roots.map(\.id))
      let scannedBasis = ScanBasis(roots)
      guard scannedBasis == ScanBasis(workspaces) else { continue }
      let diagnostics = scan.0.diagnostics + scan.1.diagnostics
      var timestampError: String?
      if diagnostics.isEmpty {
        do {
          try await ownedBackgroundTask { [store] in try store.markWorkspacesScanned(ids: roots.map(\.id), at: scannedAt) }
          scanTimestampsPersisted?()
          guard !Task.isCancelled else { return }
          guard scannedBasis == ScanBasis(workspaces) else { continue }
        } catch is CancellationError { return } catch {
          guard !Task.isCancelled else { return }
          guard scannedBasis == ScanBasis(workspaces) else { continue }
          timestampError = error.localizedDescription
        }
      }
      guard !Task.isCancelled else { return }
      guard scannedBasis == ScanBasis(workspaces) else { continue }
      let prepared: WorkspaceInventory
      while true {
        let revision = storeRevision
        let candidate: WorkspaceInventory
        do {
          candidate = try await ownedBackgroundTask { [items, now, inventoryPrepared, configured] in
            defer { inventoryPrepared?(.scan) }
            return WorkspaceInventory(
              items: items, workspaces: roots, discoveries: scan.0.items, repositories: scan.0.repositories, harnessActivity: scan.1.items,
              configuration: configured ?? LogbookConfiguration(), at: now())
          }
        } catch { return }
        guard !Task.isCancelled else { return }
        guard scannedBasis == ScanBasis(workspaces) else { continue scanLoop }
        guard revision == storeRevision else { continue }
        prepared = candidate
        break
      }
      if diagnostics.isEmpty {
        if let timestampError {
          scanPersistenceError = timestampError
          errorMessage = timestampError
        } else {
          workspaces = workspaces.map { workspace in
            guard scannedIDs.contains(workspace.id) else { return workspace }
            var workspace = workspace
            workspace.lastScannedAt = scannedAt
            return workspace
          }
          if errorMessage == scanPersistenceError { errorMessage = nil }
          scanPersistenceError = nil
        }
      }
      guard !Task.isCancelled else { return }
      inventory = prepared
      scanRevision += 1
      discoveredWork = scan.0.items
      repositoryStatuses = scan.0.repositories
      detectedHarnessActivity = scan.1.items
      checkoutAssociations = scan.2
      associationItems = Dictionary(uniqueKeysWithValues: scannedItems.map { ($0.id, $0) })
      discoveryIssues = scan.0.issues + scan.1.issues
      lastDiscoveryAt = now()
      lastScanBasis = scannedBasis
      guard hasChangedDuringScan else { return }
    }
  }

  /// Scans the workspaces now, and checks claims again when those ready to close are shown.
  package func reloadScan() {
    claimReviewRevision += 1
    startAction { [self] in await rescan() }
  }

  func readyClaim(_ item: WorkItem) -> ReviewedClaim? {
    guard item.status.isOpen, !archivedThemes.contains(item.theme), let row = claimReview.rows[item.id],
      row.item.matchesReviewedClaim(item), claimReviewBasis == ScanBasis(workspaces)
    else { return nil }
    return row
  }

  var readyCount: Int { workspaceFilteredItems.count { readyClaim($0) != nil } }

  func checkReadyClaims() async {
    let generation = UUID()
    claimReviewGeneration = generation
    // Keep still-matching results actionable while refreshing. Both actions inspect current state before writing.
    claimReview.issues.removeAll()
    if claimReviewBasis != ScanBasis(workspaces) { claimReview.rows.removeAll() }
    guard let reviewService else { return }
    checkingClaims = true
    defer { if claimReviewGeneration == generation { checkingClaims = false } }
    let roots = workspaces
    let candidates = workspaceFilteredItems.filter { $0.status.isOpen && !archivedThemes.contains($0.theme) }
    do {
      let report = try await reviewService.check(items: candidates, workspaces: roots, maintenance: maintenance)
      try Task.checkCancellation()
      guard claimReviewGeneration == generation, ScanBasis(roots) == ScanBasis(workspaces) else { return }
      lastClaimReview = now()
      claimReview = report
      claimReviewBasis = ScanBasis(roots)
    } catch {}
  }

  func closeReviewed(_ selected: [ReviewedClaim], roots: [WorkspaceRoot]) async throws -> Set<String> {
    guard let reviewService else { throw LogbookError.invalid("GitHub checking is unavailable.") }
    claimCompletionRefreshError = nil
    let fresh = try await reviewService.check(items: selected.map(\.item), workspaces: roots, maintenance: maintenance)
    let verified = selected.filter { row in
      guard let current = fresh.rows[row.id] else { return false }
      return current.localHead == row.localHead && current.mergedHead == row.mergedHead
    }
    var skipped = fresh.issues
    let (completed, localIssues) = try await ownedBackgroundTask { [store, maintenance] in
      var issues: [String: String] = [:]
      let unchanged = verified.filter { row in
        do {
          if try maintenance.reviewedLocalHead(item: row.item, link: row.link, workspaces: roots) == row.localHead { return true }
          issues[row.id] = "Local branch tip changed."
        } catch { issues[row.id] = error.localizedDescription }
        return false
      }
      try Task.checkCancellation()
      let completed = try store.completeReviewedClaims(unchanged, workspaces: roots)
      for row in unchanged where !completed.contains(row.id) { issues[row.id] = "The claim was edited, closed or archived." }
      return (completed, issues)
    }
    skipped.merge(localIssues) { _, new in new }
    for row in selected {
      claimReview.rows.removeValue(forKey: row.id)
      if !completed.contains(row.id), skipped[row.id] == nil { skipped[row.id] = "The PR or branch no longer matches the reviewed merge." }
    }
    skippedClaimReasons = skipped
    do { try await refreshStoreSnapshot() } catch is CancellationError {} catch {
      claimCompletionRefreshError = "Claims were processed, but refreshing the logbook failed: " + error.localizedDescription
    }
    return completed
  }

  func checkoutAssociation(for item: WorkItem) -> CheckoutAssociation {
    guard hasCurrentScan, let scanned = associationItems[item.id], scanned.repositoryPath == item.repositoryPath,
      ActivityReconciler.sameIdentity(scanned.branch, as: item.branch), scanned.worktreePath == item.worktreePath
    else { return .unknown }
    return checkoutAssociations[item.id] ?? .unknown
  }

  func setThemeArchived(_ theme: String, archived: Bool) {
    startAction { [self] in
      do {
        try await ownedBackgroundTask { [store] in try store.setThemeArchived(theme, archived: archived) }
        try await refreshStoreSnapshot()
      } catch is CancellationError {} catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
    }
  }

  func showCleanup(_ scope: CleanupScope, includeIgnoredFiles: Bool = false, discardLocalChanges: Bool = false) {
    guard !isExecutingCleanup else { return }
    cleanupTask?.cancel()
    if cleanupPresentation?.scope != scope { cleanupMergeEvidence = [] }
    let cachedEvidence = cleanupMergeEvidence
    let presentation = CleanupPresentation(scope: scope, includeIgnoredFiles: includeIgnoredFiles, discardLocalChanges: discardLocalChanges)
    cleanupPresentation = presentation
    cleanupCandidates = []
    cleanupResults = []
    cleanupError = nil
    cleanupVerificationIssues = [:]
    isCheckingCleanupMerges = false
    isPreparingCleanup = true
    cleanupTask = startAction { [self] in
      defer {
        if cleanupPresentation?.id == presentation.id {
          isPreparingCleanup = false
          isCheckingCleanupMerges = false
        }
      }
      do {
        let snapshot = try await ownedBackgroundTask { [store] in try store.snapshot() }
        let targets: [CleanupTarget] = try await ownedBackgroundTask {
          let targets: [CleanupTarget]
          switch scope {
          case .reviewedClaims(let listed), .merged(let listed, _): targets = listed
          case .theme(let name):
            targets = snapshot.items.filter { $0.theme == name }.map {
              CleanupTarget(repositoryPath: $0.repositoryPath, branch: $0.branch, worktreePath: $0.worktreePath)
            }
          case .repository(let path): targets = [CleanupTarget(repositoryPath: path)]
          case .entry(let repository, let branch, let path):
            targets = [CleanupTarget(repositoryPath: repository, branch: branch, worktreePath: path)]
          }
          return Array(Set(targets))
        }
        let candidates = try await ownedBackgroundTask { [maintenance, cleanupInspectionFinished] in
          defer { cleanupInspectionFinished?() }
          return try maintenance.preview(
            targets: targets, items: snapshot.items, workspaces: snapshot.workspaces, includeIgnoredFiles: includeIgnoredFiles,
            discardLocalChanges: discardLocalChanges, verifiedMerges: cachedEvidence)
        }
        guard !Task.isCancelled, cleanupPresentation?.id == presentation.id else { return }
        cleanupCandidates = protecting(candidates)
        isPreparingCleanup = false
        let pending = candidates.filter(\.needsMergeVerification)
        guard !pending.isEmpty else { return }
        guard let reviewService else {
          cleanupVerificationIssues = Dictionary(
            uniqueKeysWithValues: pending.map { ($0.id, "GitHub verification is unavailable. Check GitHub settings and reopen Clean Up.") })
          return
        }
        isCheckingCleanupMerges = true
        let report = try await reviewService.check(
          items: cleanupClaims(for: pending), workspaces: snapshot.workspaces, maintenance: maintenance, purpose: .cleanup)
        let evidence =
          cachedEvidence + report.rows.values.compactMap { row in row.localHead.map { CleanupMergeEvidence(item: row.item, head: $0) } }
        // Remote proof may unlock a blocked branch; it must not replace resources the user could already select.
        let refreshed = try await ownedBackgroundTask { [maintenance] in
          try candidates.compactMap { candidate in
            if !candidate.needsMergeVerification { return candidate }
            return try maintenance.refreshPendingBranch(
              candidate, items: snapshot.items, workspaces: snapshot.workspaces, verifiedMerges: evidence)
          }
        }
        guard !Task.isCancelled, cleanupPresentation?.id == presentation.id, !isExecutingCleanup else { return }
        cleanupMergeEvidence = evidence
        cleanupCandidates = protecting(refreshed)
        cleanupVerificationIssues = Dictionary(
          uniqueKeysWithValues: pending.compactMap { candidate in
            let issues = candidate.owners.compactMap { report.issues[$0.id] }.joined(separator: "\n")
            return issues.isEmpty ? nil : (candidate.id, issues)
          })
      } catch is CancellationError {} catch {
        if !Task.isCancelled, cleanupPresentation?.id == presentation.id { cleanupError = error.localizedDescription }
      }
    }
  }

  func dismissCleanup() {
    guard !isExecutingCleanup else { return }
    cleanupTask?.cancel()
    cleanupPresentation = nil
    cleanupCandidates = []
    isPreparingCleanup = false
    isCheckingCleanupMerges = false
    cleanupMergeEvidence = []
    cleanupVerificationIssues = [:]
  }

  private func cleanupClaims(for candidates: [LocalCleanupCandidate]) -> [WorkItem] {
    var seen = Set<String>()
    return candidates.flatMap(\.owners).filter { seen.insert($0.id).inserted }
  }

  func executeCleanup(ids: Set<String>) {
    guard let presentation = cleanupPresentation else { return }
    executeCleanup(selected: cleanupCandidates.filter { ids.contains($0.id) }, presentationID: presentation.id)
  }

  func executeCleanup(selected: [LocalCleanupCandidate], presentationID: UUID) {
    guard !isPreparingCleanup, !isExecutingCleanup, let presentation = cleanupPresentation, presentation.id == presentationID else {
      return
    }
    let currentIDs = Set(cleanupCandidates.map(\.id))
    let chosen = selected.filter { $0.canSelect && currentIDs.contains($0.id) }
    guard !chosen.isEmpty else { return }
    cleanupTask?.cancel()
    isCheckingCleanupMerges = false
    isExecutingCleanup = true
    cleanupTask = startAction { [self] in
      defer { if cleanupPresentation?.id == presentation.id { isExecutingCleanup = false } }
      do {
        // The file can say by now that a branch is protected.
        try await loadConfiguration()
        let chosen = protecting(chosen)
        let selected = chosen.filter(\.canSelect)
        let dependent = selected.filter { $0.verifiedMerge != nil }
        var verified = selected.filter { $0.verifiedMerge == nil }
        var refused = chosen.filter { !$0.canSelect }.map { $0.refusal($0.blockers.last ?? "") }
        if !dependent.isEmpty {
          let snapshot = try await ownedBackgroundTask { [store] in try store.snapshot() }
          let report = try await reviewService?.check(
            items: cleanupClaims(for: dependent), workspaces: snapshot.workspaces, maintenance: maintenance, purpose: .cleanup)
          for var candidate in dependent {
            let row = candidate.owners.compactMap { report?.rows[$0.id] }.first {
              $0.localHead == candidate.head && candidate.branch?.utf8.elementsEqual($0.item.branch.utf8) == true
            }
            if let row, let head = row.localHead {
              candidate.verifiedMerge = CleanupMergeEvidence(item: row.item, head: head)
              verified.append(candidate)
            } else {
              let issues = candidate.owners.compactMap { report?.issues[$0.id] }.joined(separator: "\n")
              refused.append(
                candidate.refusal(issues.isEmpty ? "GitHub could not reconfirm this merged branch. Reopen Clean Up to review it." : issues))
            }
          }
        }
        let approved = verified
        let results =
          try await ownedBackgroundTask { [store, maintenance] in maintenance.execute(selected: approved, store: store) } + refused
        guard !Task.isCancelled, cleanupPresentation?.id == presentation.id else { return }
        cleanupResults = results
        cleanupCandidates = []
        isExecutingCleanup = false
        claimReviewRevision += 1
        // One that is under way can have read the worktrees while they were still there.
        if isDiscovering { rescanAfterChange() } else { await rescan() }
      } catch is CancellationError {} catch { if !Task.isCancelled { cleanupError = error.localizedDescription } }
    }
  }

  /// Adds each folder to the configuration with the repositories found below it, because a workspace holds only what the file lists.
  func addWorkspaces(_ urls: [URL]) {
    changeConfiguration(finding: urls) { configuration, found in
      found.reduce(into: []) { edits, item in
        let added = edits.compactMap { edit -> LogbookConfiguration.Workspace? in
          if case .addWorkspace(let value) = edit { value } else { nil }
        }
        let workspaces = configuration.workspaces + added
        guard !workspaces.contains(where: { $0.usesFolder(item.folder) }) else { return }
        edits.append(.addWorkspace(.init(folder: item.folder, besides: workspaces, repositories: item.repositories)))
      }
    }
  }

  /// Lists each repository in the workspace closest around it.
  @discardableResult func addRepositories(_ folders: [URL]) -> Task<Void, Never> {
    let workspaces = workspaces
    return changeConfiguration { configuration, _ in
      var added: [(workspace: String, names: [String])] = []
      for folder in folders {
        let path = canonicalWorkspacePath(folder.path)
        guard let owner = workspaces.closest(where: { path.path(below: canonicalWorkspacePath($0.path)) != nil }),
          let name = path.path(below: canonicalWorkspacePath(owner.path)),
          let workspace = configuration.workspaces.first(where: { $0.name == owner.name })
        else {
          throw RefusedChange(reason: "\(path.abbreviatedPath) isn’t inside a workspace. Add a workspace for the folder it is in first.")
        }
        try Self.requireRepository(at: path)
        guard !workspace.repositories.contains(where: { $0.name == name }) else { continue }
        if let index = added.firstIndex(where: { $0.workspace == owner.name }) {
          added[index].names.append(name)
        } else {
          added.append((owner.name, [name]))
        }
      }
      return added.map { .addRepositories($0.names, to: $0.workspace) }
    }
  }

  /// The workspace of a repository, and the name that the configuration has for it there.
  private func listing(of repository: RepositoryEntry) -> (workspace: WorkspaceRoot, name: String)? {
    guard let workspace = workspaces.first(where: { $0.id == repository.workspaceID }) else { return nil }
    return repository.path.path(below: workspace.path).map { (workspace, $0) }
  }

  /// Writes down the remote that a repository has, so that it is the one it should have.
  @discardableResult func keepRemote(of repository: RepositoryEntry) -> Task<Void, Never>? {
    guard let (workspace, name) = listing(of: repository), let difference = repository.remoteDifference else { return nil }
    let remote = difference.current.map(LogbookConfiguration.Remote.address) ?? .noRemote
    return changeConfiguration { _, _ in [.setRepository(name, in: workspace.name, .remote(remote))] }
  }

  /// Lists a repository by the folder it turned out to be in, and keeps its settings.
  @discardableResult func relocate(_ repository: RepositoryEntry, to folder: URL) -> Task<Void, Never>? {
    guard let (workspace, name) = listing(of: repository) else { return nil }
    return changeConfiguration { _, _ in
      let path = canonicalWorkspacePath(folder.path)
      guard let newName = path.path(below: canonicalWorkspacePath(workspace.path)) else {
        throw RefusedChange(
          reason: "\(path.abbreviatedPath) isn’t inside \(workspace.path.abbreviatedPath), where the repositories of \(workspace.name) are."
        )
      }
      try Self.requireRepository(at: path)
      return [.renameRepository(name, in: workspace.name, to: newName)]
    }
  }

  func askToRemove(_ repository: RepositoryEntry) {
    if let (workspace, name) = listing(of: repository) { removal = .repository(name, from: workspace.name) }
  }

  func askToRemove(_ workspace: WorkspaceRoot) { removal = .workspace(workspace.name) }

  func remove(_ removal: Removal) {
    changeConfiguration { configuration, _ in removal.isPossible(in: configuration) ? [removal.edit] : [] }
  }

  private typealias ConfigurationChange =
    @Sendable (_ configuration: LogbookConfiguration, _ found: [(folder: URL, repositories: [String])]) throws -> [ConfigurationEdit]

  @discardableResult private func changeConfiguration(finding folders: [URL] = [], _ edits: @escaping ConfigurationChange) -> Task<
    Void, Never
  > {
    startAction { [self] in
      do {
        try await writeConfiguration(finding: folders, edits)
        try await refreshStoreSnapshot()
        discoveredWork.removeAll { discovery in !workspaces.contains { WorkspaceInventory.contains(discovery, in: $0) } }
        if let selectedWorkspaceID, !workspaces.contains(where: { $0.id == selectedWorkspaceID }) { self.selectedWorkspaceID = nil }
        errorMessage = nil
        await rescan()
      } catch is CancellationError {} catch { if !Task.isCancelled { reportConfigurationChange(error) } }
    }
  }

  /// The file is as it was.
  private struct RefusedChange: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
  }

  private nonisolated static func requireRepository(at path: String) throws {
    guard FileManager.default.fileExists(atPath: path + "/.git") else {
      throw RefusedChange(reason: "\(path.abbreviatedPath) isn’t a Git repository.")
    }
  }

  private func reportConfigurationChange(_ error: any Error) {
    switch error {
    case let refused as RefusedChange: refusedChange = refused.reason
    // The change is in the file, and the file is what can't be used.
    case is ConfigurationError: configurationError = error.localizedDescription
    default: errorMessage = error.localizedDescription
    }
  }

  func settings(of repository: RepositoryEntry) -> LogbookConfiguration.Settings {
    knownSettings(of: repository) ?? LogbookConfiguration.Settings()
  }

  /// Nil while the configuration file couldn’t be read since Logbook was opened. Use this where the defaults would do something wrong, such as
  /// making a worktree in another folder.
  func knownSettings(of repository: RepositoryEntry) -> LogbookConfiguration.Settings? {
    configured?.settings(ofRepositoryAt: repository.path, in: workspaces.first { $0.id == repository.workspaceID })
  }

  /// Nil for a branch that isn’t protected.
  func protection(of branch: String?, in repository: RepositoryEntry) -> BranchProtection? {
    protection(of: branch, ofRepositoryAt: repository.path)
  }

  private func protection(of branch: String?, ofRepositoryAt path: String) -> BranchProtection? {
    guard let branch else { return nil }
    guard let configured else { return .unknown(branch) }
    return configured.isProtected(branch, ofRepositoryAt: path, in: workspaces) ? .protected(branch) : nil
  }

  /// Clean Up knows the default branch by itself, and the others only from the configuration.
  private func protecting(_ candidates: [LocalCleanupCandidate]) -> [LocalCleanupCandidate] {
    candidates.map { candidate in
      guard candidate.kind == .branch else { return candidate }
      let path = canonicalWorkspacePath(candidate.repositoryPath)
      let listed = repositories.first { canonicalWorkspacePath($0.path) == path }
      guard let protection = protection(of: candidate.branch, ofRepositoryAt: listed?.path ?? path) else { return candidate }
      return candidate.blocked(protection.reason)
    }
  }

  private func writeConfiguration(finding folders: [URL] = [], _ edits: @escaping ConfigurationChange) async throws {
    configured =
      try await ownedBackgroundTask { [store, configuration, findRepositories] in
        do {
          // Found before the update, which works the change out again when the file changed meanwhile and would repeat the walk.
          let found = try folders.map { (folder: $0, repositories: try findRepositories($0)) }
          try configuration.update(for: store) { try edits($0, found) }
        } catch { throw RefusedChange(reason: error.localizedDescription) }
        return try configuration.synchronize(store)
      } ?? LogbookConfiguration()
    configurationError = nil
  }

  package func askToRemoveSelectedWorkspace() { if let selectedWorkspace { askToRemove(selectedWorkspace) } }

  func moveWorkspaces(fromOffsets source: IndexSet, toOffset destination: Int) {
    let moving = source.sorted().compactMap { workspaces.indices.contains($0) ? workspaces[$0] : nil }
    guard !moving.isEmpty else { return }
    var reordered = workspaces.enumerated().filter { !source.contains($0.offset) }.map(\.element)
    let removedBeforeDestination = source.count { $0 < destination }
    let insertion = max(0, min(reordered.count, destination - removedBeforeDestination))
    reordered.insert(contentsOf: moving, at: insertion)
    workspaces = reordered
    let orderedNames = workspaces.map(\.name)
    let precedingOrder = workspaceOrderTask
    let orderID = UUID()
    workspaceOrderID = orderID
    workspaceOrderTask = startAction { [self] in
      defer {
        if workspaceOrderID == orderID {
          workspaceOrderTask = nil
          workspaceOrderID = nil
        }
      }
      await precedingOrder?.value
      do {
        try Task.checkCancellation()
        try await writeConfiguration { configuration, _ in
          // Workspaces the file gained since the drag keep their place after the ones that were moved.
          var names = configuration.workspaces.map(\.name)
          return orderedNames.filter(names.contains).enumerated().compactMap { index, name in
            guard names[index] != name else { return nil }
            names.removeAll { $0 == name }
            names.insert(name, at: index)
            return .moveWorkspace(name, to: index)
          }
        }
        guard workspaceOrderID == orderID, !Task.isCancelled else { return }
        errorMessage = nil
      } catch is CancellationError {} catch {
        guard workspaceOrderID == orderID, !Task.isCancelled else { return }
        reportConfigurationChange(error)
        try? await refreshStoreSnapshot(recovering: orderID)
      }
    }
  }

  @discardableResult func moveWorkspace(id: String, onto targetID: String) -> Bool {
    guard let source = workspaces.firstIndex(where: { $0.id == id }), let target = workspaces.firstIndex(where: { $0.id == targetID }),
      source != target
    else { return false }
    moveWorkspaces(fromOffsets: IndexSet(integer: source), toOffset: source < target ? target + 1 : target)
    return true
  }

  func setStatus(_ status: WorkStatus, for item: WorkItem) {
    startAction { [self] in
      do {
        _ = try await ownedBackgroundTask { [store] in try store.update(id: item.id, status: status, heartbeatPolicy: .preserve) }
        await refresh()
      } catch is CancellationError {} catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
    }
  }

  @discardableResult private func startAction(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    let id = UUID()
    let task = Task {
      await operation()
      actionTasks.removeValue(forKey: id)
    }
    actionTasks[id] = task
    return task
  }

  func cancelActions() async {
    let owned = Array(actionTasks.values)
    for task in owned { task.cancel() }
    for task in owned { await task.value }
  }

  private var searchTerms: [String] { searchText.split(whereSeparator: { $0.isWhitespace }).map(String.init) }

  private func matchesSearch(_ item: WorkItem) -> Bool {
    let activityState = item.activityState(at: now())
    return matchesSearch(values: [
      item.theme, item.repositoryName, item.repositoryPath, item.worktreePath, item.branch, item.summary, item.sessionTitle, item.sessionID,
      item.harness, item.pullRequestURL,
      selectedAttention == .readyToClose ? PullRequestState.merged.rawValue : item.pullRequestState?.rawValue, item.checkStatus.rawValue,
      item.status.rawValue, item.isPullRequest ? "pull request pr" : "local branch", activityState == .stale ? "stale" : nil,
      activityState == .drifted ? "drifted drift needs update" : nil,
    ])
  }

  private func matchesSearch(_ item: DiscoveredWork) -> Bool {
    matchesSearch(values: [
      item.repositoryName, item.repositoryPath, item.worktreePath, item.branch, item.upstream, item.lastCommitSubject, "unclaimed",
      item.worktreePath == nil ? "branch" : "worktree", item.isDirty ? "modified dirty" : nil,
      item.isOutsideWorkspace ? "outside workspace" : nil,
    ])
  }

  private func matchesSearch(values: [String?]) -> Bool {
    guard !searchTerms.isEmpty else { return true }
    let searchableText = values.compactMap { $0 }.joined(separator: " ")
    return searchTerms.allSatisfy { searchableText.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
  }

}

func ownedBackgroundTask<Result: Sendable>(priority: TaskPriority = .utility, _ operation: @escaping @Sendable () async throws -> Result)
  async throws -> Result
{
  try Task.checkCancellation()
  let child = Task.detached(priority: priority) {
    try Task.checkCancellation()
    let result = try await operation()
    try Task.checkCancellation()
    return result
  }
  return try await withTaskCancellationHandler {
    let result = await child.result
    try Task.checkCancellation()
    return try result.get()
  } onCancel: {
    child.cancel()
  }
}
