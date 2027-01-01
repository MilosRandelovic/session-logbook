import LogbookCore
import SwiftUI

/// One repository: its name and branch, and its files, history or branches.
struct RepositoryDetailView: View {
  let model: LogbookModel
  @Bindable var browser: RepositoryBrowser
  let preferences: UserDefaults
  let repository: RepositoryEntry
  /// Nil when the repository couldn’t be read.
  let checkout: CheckoutEntry?

  var body: some View {
    VStack(spacing: 0) {
      DetailHeader(
        title: repository.name, subtitle: checkout?.branchName ?? repository.summary,
        symbol: checkout == nil ? nil : "arrow.triangle.branch"
      ) { if let checkout { BadgeRow(badges: RepositoryBadge.badges(for: checkout, in: repository)) } }
      Divider()
      if let checkout {
        HStack {
          Picker("View", selection: $browser.section) { ForEach(RepositoryBrowser.Section.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("repository-section")
          Spacer()
          Text(checkoutCount).foregroundStyle(.secondary)
        }.padding(.horizontal, 16).frame(height: 44)
        Divider()
        if let upstream = checkout.status.upstream, upstream.behind > 0 { newerCommits(upstream) }
        content(checkout)
      } else {
        ContentUnavailableView(repository.summary, systemImage: "folder.badge.questionmark", description: Text(explanation)).frame(
          maxHeight: .infinity)
      }
    }.background(Color.detailBackground)
  }

  private var checkoutCount: String {
    switch repository.worktrees.count {
    case 0: ""
    case 1: "Main checkout and 1 worktree"
    case let count: "Main checkout and \(count) worktrees"
    }
  }

  private var explanation: String {
    switch repository.status?.condition {
    case nil: "Logbook is reading \(repository.path.abbreviatedPath)."
    case .absent: "\(repository.path.abbreviatedPath) is in the configuration, but there is no repository there."
    case .unreadable, .read: "Git couldn’t read \(repository.path.abbreviatedPath). The scan details say why."
    }
  }

  private func newerCommits(_ upstream: CheckoutStatus.Upstream) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.down.circle")
      Text(
        upstream.behind == 1
          ? "1 newer commit on \(upstream.name) is not in this checkout yet."
          : "\(upstream.behind) newer commits on \(upstream.name) are not in this checkout yet.")
      Spacer()
    }.font(.callout).foregroundStyle(.orange).padding(.horizontal, 16).frame(height: 32).background(Color.orange.opacity(0.12))
  }

  @ViewBuilder private func content(_ checkout: CheckoutEntry) -> some View {
    let date = model.activityEvaluationDate
    switch browser.section {
    case .changes:
      if checkout.status.location != .inWorkspace {
        ContentUnavailableView(
          checkout.summary(at: date), systemImage: "folder.badge.questionmark",
          description: Text("Logbook only reads folders inside a workspace.")
        ).frame(maxHeight: .infinity)
      } else if checkout.status.changes?.count == 0 {
        ContentUnavailableView("Nothing to Commit", systemImage: "checkmark.circle", description: Text("Every change is committed.")).frame(
          maxHeight: .infinity)
      } else {
        ChangesView(
          browser: browser.uncommitted, source: .workingTree(checkout.id), checkout: checkout, workspaces: model.workspaces,
          revision: model.scanRevision, date: date, preferences: preferences)
      }
    case .history:
      HistoryView(
        browser: browser, repository: repository, checkout: checkout, workspaces: model.workspaces, revision: model.scanRevision,
        date: date, preferences: preferences)
    case .branches:
      BranchesView(browser: browser, repository: repository, workspaces: model.workspaces, revision: model.scanRevision, date: date)
    }
  }
}

private struct BranchesView: View {
  let browser: RepositoryBrowser
  let repository: RepositoryEntry
  let workspaces: [WorkspaceRoot]
  let revision: Int
  let date: Date

  private struct Key: Equatable {
    let subject: RepositoryBrowser.Subject?
    let revision: Int
  }

  var body: some View {
    Group {
      if let failure = browser.branches.failure {
        ContentUnavailableView("Branches Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
      } else if let branches = browser.branches.value {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            group("On This Mac", branches.filter { !$0.isRemote })
            group("On a Remote", branches.filter(\.isRemote))
          }.padding(.bottom, 12)
        }
      } else {
        Color.clear
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: Key(subject: browser.subject, revision: revision)) {
      await browser.loadBranches(of: repository, in: workspaces)
    }
  }

  @ViewBuilder private func group(_ title: String, _ branches: [Branch]) -> some View {
    if !branches.isEmpty {
      Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
      ForEach(branches) { branch in row(branch) }
    }
  }

  private func row(_ branch: Branch) -> some View {
    let place = branch.isRemote ? nil : repository.checkouts.first { $0.status.branch == branch.name }
    return HStack(spacing: 12) {
      HStack(spacing: 6) {
        Image(systemName: branch.isRemote ? "cloud" : "arrow.triangle.branch").foregroundStyle(.secondary).frame(width: 18)
        Text(branch.name).fontWeight(place == nil ? .regular : .semibold).lineLimit(1).truncationMode(.middle)
        if let upstream = repository.ownUpstream(of: branch) { BadgeRow(badges: RepositoryBadge.badges(for: upstream)) }
      }.frame(width: 300, alignment: .leading)
      Text(branch.lastCommitSubject).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
      Text(place.map { $0.id == repository.path ? "Main checkout" : $0.id.abbreviatedPath } ?? "").foregroundStyle(.secondary).lineLimit(1)
        .truncationMode(.head).frame(width: 190, alignment: .leading)
      Text(branch.lastCommitAt?.briefly(at: date) ?? "").foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
    }.padding(.horizontal, 16).frame(height: 28).accessibilityElement(children: .combine).accessibilityIdentifier("branch-\(branch.id)")
  }
}
