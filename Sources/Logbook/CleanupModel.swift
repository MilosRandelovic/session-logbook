import Foundation
import LogbookCore
import Observation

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

/// The sheet that removes branches and worktrees: what it lists, what GitHub says about it, and what came of it.
@Observable @MainActor final class CleanupModel {
  /// What it needs from the rest of the app.
  struct Surroundings {
    /// Runs something that is waited for before the app lets go of its database.
    let start: @MainActor (_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>
    let loadConfiguration: @MainActor () async throws -> Void
    /// Blocks the branches that the configuration protects.
    let protecting: @MainActor (_ candidates: [LocalCleanupCandidate]) -> [LocalCleanupCandidate]
    /// Looks at the repositories again, which have changed.
    let finish: @MainActor () async -> Void
  }

  var presentation: CleanupPresentation?
  private(set) var candidates: [LocalCleanupCandidate] = []
  private(set) var results: [LocalCleanupResult] = []
  private(set) var error: String?
  private(set) var isCheckingMerges = false
  private(set) var verificationIssues: [String: String] = [:]
  private(set) var isPreparing = false
  private(set) var isExecuting = false
  @ObservationIgnored private var mergeEvidence: [CleanupMergeEvidence] = []
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored var maintenance: LocalGitMaintenance
  @ObservationIgnored var inspectionFinished: (@Sendable () -> Void)?
  private let store: LogbookStore
  private let reviewService: ClaimReviewService?
  private let surroundings: Surroundings

  init(store: LogbookStore, reviewService: ClaimReviewService?, maintenance: LocalGitMaintenance, surroundings: Surroundings) {
    self.store = store
    self.reviewService = reviewService
    self.maintenance = maintenance
    self.surroundings = surroundings
  }

  func show(_ scope: CleanupScope, includeIgnoredFiles: Bool = false, discardLocalChanges: Bool = false) {
    guard !isExecuting else { return }
    task?.cancel()
    if presentation?.scope != scope { mergeEvidence = [] }
    let cachedEvidence = mergeEvidence
    let presentation = CleanupPresentation(scope: scope, includeIgnoredFiles: includeIgnoredFiles, discardLocalChanges: discardLocalChanges)
    self.presentation = presentation
    candidates = []
    results = []
    error = nil
    verificationIssues = [:]
    isCheckingMerges = false
    isPreparing = true
    task = surroundings.start { [self] in
      defer {
        if self.presentation?.id == presentation.id {
          isPreparing = false
          isCheckingMerges = false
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
        let found = try await ownedBackgroundTask { [maintenance, inspectionFinished] in
          defer { inspectionFinished?() }
          return try maintenance.preview(
            targets: targets, items: snapshot.items, workspaces: snapshot.workspaces, includeIgnoredFiles: includeIgnoredFiles,
            discardLocalChanges: discardLocalChanges, verifiedMerges: cachedEvidence)
        }
        guard !Task.isCancelled, self.presentation?.id == presentation.id else { return }
        candidates = surroundings.protecting(found)
        isPreparing = false
        let pending = found.filter(\.needsMergeVerification)
        guard !pending.isEmpty else { return }
        guard let reviewService else {
          verificationIssues = Dictionary(
            uniqueKeysWithValues: pending.map { ($0.id, "GitHub verification is unavailable. Check GitHub settings and reopen Clean Up.") })
          return
        }
        isCheckingMerges = true
        let report = try await reviewService.check(
          items: claims(for: pending), workspaces: snapshot.workspaces, maintenance: maintenance, purpose: .cleanup)
        let evidence =
          cachedEvidence + report.rows.values.compactMap { row in row.localHead.map { CleanupMergeEvidence(item: row.item, head: $0) } }
        // Remote proof may unlock a blocked branch; it must not replace resources the user could already select.
        let refreshed = try await ownedBackgroundTask { [maintenance] in
          try found.compactMap { candidate in
            if !candidate.needsMergeVerification { return candidate }
            return try maintenance.refreshPendingBranch(
              candidate, items: snapshot.items, workspaces: snapshot.workspaces, verifiedMerges: evidence)
          }
        }
        guard !Task.isCancelled, self.presentation?.id == presentation.id, !isExecuting else { return }
        mergeEvidence = evidence
        candidates = surroundings.protecting(refreshed)
        verificationIssues = Dictionary(
          uniqueKeysWithValues: pending.compactMap { candidate in
            let issues = candidate.owners.compactMap { report.issues[$0.id] }.joined(separator: "\n")
            return issues.isEmpty ? nil : (candidate.id, issues)
          })
      } catch is CancellationError {} catch {
        if !Task.isCancelled, self.presentation?.id == presentation.id { self.error = error.localizedDescription }
      }
    }
  }

  func dismiss() {
    guard !isExecuting else { return }
    task?.cancel()
    presentation = nil
    candidates = []
    isPreparing = false
    isCheckingMerges = false
    mergeEvidence = []
    verificationIssues = [:]
  }

  private func claims(for candidates: [LocalCleanupCandidate]) -> [WorkItem] {
    var seen = Set<String>()
    return candidates.flatMap(\.owners).filter { seen.insert($0.id).inserted }
  }

  func execute(ids: Set<String>) {
    guard let presentation else { return }
    execute(selected: candidates.filter { ids.contains($0.id) }, presentationID: presentation.id)
  }

  func execute(selected: [LocalCleanupCandidate], presentationID: UUID) {
    guard !isPreparing, !isExecuting, let presentation, presentation.id == presentationID else { return }
    let currentIDs = Set(candidates.map(\.id))
    let chosen = selected.filter { $0.canSelect && currentIDs.contains($0.id) }
    guard !chosen.isEmpty else { return }
    task?.cancel()
    isCheckingMerges = false
    isExecuting = true
    task = surroundings.start { [self] in
      defer { if self.presentation?.id == presentation.id { isExecuting = false } }
      do {
        // The file can say by now that a branch is protected.
        try await surroundings.loadConfiguration()
        let chosen = surroundings.protecting(chosen)
        let selected = chosen.filter(\.canSelect)
        let dependent = selected.filter { $0.verifiedMerge != nil }
        var verified = selected.filter { $0.verifiedMerge == nil }
        var refused = chosen.filter { !$0.canSelect }.map { $0.refusal($0.blockers.last ?? "") }
        if !dependent.isEmpty {
          let snapshot = try await ownedBackgroundTask { [store] in try store.snapshot() }
          let report = try await reviewService?.check(
            items: claims(for: dependent), workspaces: snapshot.workspaces, maintenance: maintenance, purpose: .cleanup)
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
        guard !Task.isCancelled, self.presentation?.id == presentation.id else { return }
        self.results = results
        candidates = []
        isExecuting = false
        await surroundings.finish()
      } catch is CancellationError {} catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
  }
}
