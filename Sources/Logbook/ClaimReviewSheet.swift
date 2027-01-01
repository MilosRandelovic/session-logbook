import LogbookCore
import SwiftUI

struct ClaimCheckKey: Equatable {
  let workspace: String?
  let scanBasis: ScanBasis
  let revision: Int
  let claims: [WorkItem]

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.workspace == rhs.workspace && lhs.scanBasis == rhs.scanBasis && lhs.revision == rhs.revision
      && lhs.claims.elementsEqual(rhs.claims) { $0.matchesReviewedClaim($1) }
  }
}

struct ClaimReviewSelection: Identifiable {
  let id = UUID()
  let rows: [ReviewedClaim]
  let roots: [WorkspaceRoot]

  func cleanupScope(for ids: Set<String>) -> CleanupScope? { CleanupScope.reviewed(rows.filter { ids.contains($0.id) }) }

  private func rows(about target: CleanupTarget) -> [ReviewedClaim] {
    rows.filter { row in
      row.item.repositoryPath == target.repositoryPath && target.branch.map { row.item.branch.utf8.elementsEqual($0.utf8) } == true
        && row.item.worktreePath == target.worktreePath
    }
  }

  func restricting(_ scope: CleanupScope) -> CleanupScope {
    let matches: [ReviewedClaim]
    switch scope {
    case .reviewedClaims: return scope
    case .theme(let theme): matches = rows.filter { $0.item.theme == theme }
    case .repository(let path): matches = rows.filter { $0.item.repositoryPath == path }
    case .entry(let repository, let branch, let path):
      matches = rows(about: CleanupTarget(repositoryPath: repository, branch: branch, worktreePath: path))
    case .merged(let targets, _): matches = targets.flatMap(rows(about:))
    }
    return CleanupScope.reviewed(matches) ?? .reviewedClaims([])
  }
}

struct ClaimReviewSheet: View {
  let model: LogbookModel
  let review: ClaimReviewSelection
  let showLocalCleanup: (_ scope: CleanupScope) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selection: Set<String> = []
  @State private var submitting = false
  @State private var result: Set<String>?
  @State private var failure: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("Review claims to close", systemImage: AttentionFilter.readyToClose.symbol).font(.title2.weight(.semibold))
      Text("Select claims to close, or review their local branches and worktrees for cleanup.").font(.callout).foregroundStyle(.secondary)
      HStack {
        Text("\(selection.count) of \(review.rows.count) selected").font(.callout).foregroundStyle(.secondary)
        Spacer()
        Button("Select All") { selection = Set(review.rows.map(\.id)) }.accessibilityIdentifier("claims-select-all")
        Button("Clear Selection") { selection.removeAll() }.accessibilityIdentifier("claims-clear")
      }.disabled(submitting || result != nil)
      List(review.rows) { row in
        HStack(alignment: .top) {
          Toggle(
            "Select \(row.item.repositoryName) \(row.item.branch)",
            isOn: Binding(
              get: { selection.contains(row.id) }, set: { if $0 { selection.insert(row.id) } else { selection.remove(row.id) } })
          ).labelsHidden().disabled(submitting || result != nil).accessibilityIdentifier("claims-select-\(row.id)")
          VStack(alignment: .leading, spacing: 4) {
            Text(row.item.summary).font(.headline)
            Text("\(row.item.repositoryName) / \(row.item.branch)").font(.callout.monospaced()).textSelection(.enabled)
            Text("\(row.item.theme) · \(row.item.harness.displayHarnessName) · \(row.item.sessionTitle ?? row.item.sessionID)")
              .foregroundStyle(.secondary)
            HStack {
              if let url = row.item.pullRequestURL.flatMap(URL.init(string:)) {
                Link("Merged PR #\(String(row.link.number))", destination: url)
              }
              Text(row.localHead.map { "Local tip matches " + String($0.prefix(8)) } ?? "Local branch is gone")
            }
            if let result, selection.contains(row.id) {
              Text(result.contains(row.id) ? "Closed" : "Skipped — " + (model.skippedClaimReasons[row.id] ?? "verification unavailable"))
            }
          }.font(.callout)
        }.padding(.vertical, 4)
      }
      if let failure { Text(failure).foregroundStyle(.red) }
      HStack {
        if submitting { ProgressView("Rechecking selected claims…").controlSize(.small) }
        if let result { Text("\(result.count) closed · \(selection.count - result.count) skipped") }
        Spacer()
        let scope = review.cleanupScope(for: result ?? selection)
        Button("Clean Up Local Git…") { if let scope { showLocalCleanup(scope) } }.disabled(submitting || scope == nil)
          .accessibilityIdentifier("claims-local-cleanup").help("Preview local branches and worktrees for the selected claims.")
        Button(result == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
          .accessibilityIdentifier("claims-dismiss")
        if result == nil {
          Button("Close Selected (\(selection.count))") { submitting = true }.disabled(selection.isEmpty || submitting)
            .accessibilityIdentifier("claims-submit")
        }
      }
    }.padding(20).frame(minWidth: 620, minHeight: 440).interactiveDismissDisabled().task(id: submitting) {
      guard submitting else { return }
      do {
        result = try await model.closeReviewed(review.rows.filter { selection.contains($0.id) }, roots: review.roots)
        failure = model.claimCompletionRefreshError
      } catch { failure = error.localizedDescription }
      submitting = false
    }
  }
}

struct ClaimReviewIssuesView: View {
  let items: [WorkItem]
  let issues: [String: String]
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Verification issues").font(.title2.weight(.semibold)).padding()
      Divider()
      List(items.filter { issues[$0.id] != nil }) { item in
        VStack(alignment: .leading, spacing: 4) {
          Text(item.repositoryName).font(.headline)
          Text(item.branch).font(.callout.monospaced())
          Text(issues[item.id] ?? "").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(.vertical, 4)
      }
      Divider()
      HStack {
        Spacer();
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }.padding()
    }.frame(minWidth: 480, idealWidth: 560, minHeight: 320, idealHeight: 400)
  }
}
