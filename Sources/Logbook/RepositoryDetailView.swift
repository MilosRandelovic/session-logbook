import LogbookCore
import SwiftUI

/// The details in the Repositories tab: the name and branch of a repository above its files and history, and its branches or
/// what a worktree has that the default branch lacks.
struct RepositoryDetailView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let preferences: UserDefaults
  let repository: RepositoryEntry
  /// Nil when the repository couldn’t be read.
  let checkout: CheckoutEntry?
  let open: () -> Void

  var body: some View {
    if repository.isMissing {
      UnreadRepositoryView(model: model, editor: editor, repository: repository).background(Color.detailBackground)
    } else {
      details
    }
  }

  private var details: some View {
    VStack(spacing: 0) {
      DetailHeader(
        title: repository.name, subtitle: repository.summary,
        branchMenu: checkout.map { BranchMenu(model: model, browser: browser, editor: editor, repository: repository, checkout: $0) }
      ) {
        if let checkout {
          CheckoutToolbar(model: model, browser: browser, editor: editor, repository: repository, checkout: checkout).id(checkout.id)
        }
        Button("Open in Tab", action: open).buttonStyle(.borderedProminent).fixedSize().accessibilityIdentifier("open-in-tab")
      }
      Divider()
      if let checkout {
        PlaceView(
          model: model, browser: browser, editor: editor, preferences: preferences, repository: repository, place: .checkout(checkout),
          actingOn: checkout, isInOwnTab: false, note: checkoutCount, show: { browser.show($0, of: repository) })
      } else {
        UnreadRepositoryView(model: model, editor: editor, repository: repository)
      }
    }.background(Color.detailBackground)
  }

  private var checkoutCount: String {
    repository.worktrees.isEmpty ? "" : "Main checkout and " + repository.worktrees.count.counted("worktree")
  }
}

extension LogbookModel {
  func showCleanup(of worktree: CheckoutEntry, in repository: RepositoryEntry) {
    showCleanup(.entry(repository: repository.path, branch: worktree.status.branch, worktreePath: worktree.id))
  }
}

/// Why there is nothing to show of a repository.
struct UnreadRepositoryView: View {
  let model: LogbookModel
  let editor: CheckoutEditor
  let repository: RepositoryEntry

  var body: some View {
    if repository.isMissing, let workspace = model.workspaces.first(where: { $0.id == repository.workspaceID }) {
      MissingRepositoryView(model: model, editor: editor, repository: repository, workspace: workspace)
    } else {
      reason
    }
  }

  private var reason: some View {
    ContentUnavailableView(repository.summary, systemImage: "folder.badge.questionmark", description: Text(explanation)).frame(
      maxHeight: .infinity)
  }

  private var explanation: String {
    switch repository.status?.condition {
    case nil: "Logbook is reading \(repository.path.abbreviatedPath)."
    case .absent: "It isn’t at \(repository.path.abbreviatedPath), and its workspace is no longer in the configuration."
    case .unreadable, .read: "Git couldn’t read \(repository.path.abbreviatedPath). The scan details say why."
    }
  }
}

/// The views of a checkout or a branch, one at a time.
struct PlaceView: View {
  let model: LogbookModel
  @Bindable var browser: RepositoryBrowser
  let editor: CheckoutEditor
  let preferences: UserDefaults
  let repository: RepositoryEntry
  let place: RepositoryPlace
  /// The checkout that actions change. For a branch without one it is the checkout that was shown last, or the main one.
  let actingOn: CheckoutEntry?
  let isInOwnTab: Bool
  var note = ""
  /// Picks another checkout.
  let show: (_ checkout: String) -> Void

  private var defaultBranch: String? { repository.status?.defaultBranch }
  private var offered: [RepositoryBrowser.Section] { repository.sections(of: place, inOwnTab: isInOwnTab, hasChecks: !checks.isEmpty) }
  private var checks: [String] { model.settings(of: repository).checks }
  private var claims: [WorkItem] { repository.claims(on: place) }
  private var shown: RepositoryBrowser.Section { browser.shownSection(of: offered) }

  var body: some View {
    if let inspection = browser.inspections.last {
      FileInspectionView(
        browser: browser, inspection: inspection, repository: repository, workspaces: model.workspaces, revision: model.scanRevision,
        date: model.activityEvaluationDate, preferences: preferences
      ).id(inspection).feedback(of: actingOn, in: repository, model: model, browser: browser, editor: editor)
    } else {
      views
    }
  }

  private var views: some View {
    VStack(spacing: 0) {
      HStack {
        Picker("View", selection: Binding(get: { shown }, set: { browser.section = $0 })) {
          ForEach(offered) { Text($0.title(defaultBranch: defaultBranch)).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityIdentifier("repository-section")
        Spacer()
        Text(shown == .comparison ? comparisonNote : note).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("place-note")
        if shown == .history || shown == .changes {
          SearchField(prompt: "Message, author, path or contents", text: searchedText, identifier: "history-search").frame(
            minWidth: 90, maxWidth: 260
          ).onExitCommand { browser.searchedText = "" }
        }
      }.padding(.horizontal, 16).frame(height: 44)
      Divider()
      remoteQuestion
      if let upstream = repository.upstream(of: place), upstream.behind > 0 { newerCommits(upstream) }
      if let contents, let unfinished = contents.unfinished, let checkout = place.checkout {
        UnfinishedBar(unfinished: unfinished, conflictCount: contents.conflictCount, isBusy: editor[checkout.id].isWorking) {
          editor.request(.cancel(unfinished), protection: nil, in: checkout.id, of: model.workspaces)
        }
      }
      if shown == .comparison {
        expectedConflicts
        if let review { reviewBar(review) }
      }
      content.feedback(of: actingOn, in: repository, model: model, browser: browser, editor: editor)
      if let contents, let checkout = place.checkout, contents.canCommit(in: checkout.status) {
        Divider()
        CommitArea(
          editor: editor, checkout: checkout, contents: contents, protection: model.protection(of: checkout.status.branch, in: repository),
          workspaces: model.workspaces)
      }
    }.confirmsDeletion(in: model.reviews).confirmsChecks(
      of: model.checks, in: place.checkout, workspaces: model.workspaces, preferences: preferences)
  }

  /// What is looked for is found in the history, also when File Status was shown.
  private var searchedText: Binding<String> {
    Binding {
      shown == .history ? browser.searchedText : ""
    } set: { text in
      guard shown != .history else { return browser.searchedText = text }
      guard !text.isEmpty else { return }
      (browser.section, browser.searchedText) = (.history, text)
    }
  }

  /// Asked once for all checkouts, with the main one.
  @ViewBuilder private var remoteQuestion: some View {
    if let checkout = place.checkout, checkout.id == repository.path, let difference = repository.remoteDifference,
      !model.postponedRemotes.contains(repository.id)
    {
      RemoteQuestion(
        repository: repository, difference: difference, workspace: model.settings(of: repository).workspace ?? "",
        isBusy: editor[checkout.id].isWorking, keep: { model.keepRemote(of: repository) },
        change: { editor.perform(.setRemote($0), in: checkout.id, of: model.workspaces) },
        postpone: { model.postponedRemotes.insert(repository.id) })
      Divider()
    }
  }

  @ViewBuilder private func reviewBar(_ review: Review) -> some View {
    if let failure = review.model.failure {
      FailureNote(text: failure) { review.model.dismissFailure() }.padding(12)
      Divider()
    }
    ReviewBar(review: review, claims: claims, date: model.activityEvaluationDate, runChecks: place.checkout.flatMap(checksRunner))
  }

  /// Also for the default branch: a session that works on it can have asked, and wants an answer.
  private var review: Review? { model.reviews.subject(of: place, in: repository).map { Review(model: model.reviews, subject: $0) } }

  /// Runs the checks where their output is then shown. Nil where there are none to run.
  private func checksRunner(for checkout: CheckoutEntry) -> (() -> Void)? {
    guard !checks.isEmpty, checkout.status.location == .inWorkspace else { return nil }
    return {
      show(checkout.id)
      browser.section = .checks
      model.checks.request(checks, in: checkout, of: repository, workspaces: model.workspaces, preferences: preferences)
    }
  }

  /// What File Status shows, while it is shown.
  private var contents: ChangesBrowser.Contents? {
    guard shown == .changes, let checkout = place.checkout else { return nil }
    return browser.uncommitted.contents.value(for: .workingTree(checkout.id))
  }

  @ViewBuilder private var expectedConflicts: some View {
    if let checkout = place.checkout, let defaultBranch, let source = comparisonSource,
      let comparison = browser.compared.contents.value(for: source)?.comparison
    {
      if let conflicts = comparison.conflicts {
        if !conflicts.isEmpty { self.conflicts(conflicts, with: defaultBranch, in: checkout) }
      } else {
        Text("Logbook couldn’t try to merge \(defaultBranch), so it doesn’t know what would conflict.").font(.callout).foregroundStyle(
          .secondary
        ).padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).accessibilityIdentifier(
          "unknown-conflicts")
      }
    }
  }

  private func conflicts(_ conflicts: Set<String>, with defaultBranch: String, in checkout: CheckoutEntry) -> some View {
    let names = conflicts.sorted().map { $0.pathComponents.last ?? $0 }
    return HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
      Text(
        "Merging \(defaultBranch) now would conflict in \(names.count.counted("file")): \(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? "…" : "")"
      ).lineLimit(1).truncationMode(.tail).accessibilityIdentifier("expected-conflicts")
      Spacer()
      Button("Show Conflict") { editor[checkout.id].merge = .defaultBranch }.controlSize(.small).accessibilityIdentifier("show-conflict")
    }.font(.callout).foregroundStyle(.orange).padding(.horizontal, 16).frame(height: 36).background(Color.orange.opacity(0.12))
  }

  private func newerCommits(_ upstream: CheckoutStatus.Upstream) -> some View {
    let here = place.checkout == nil ? "branch" : "checkout"
    return HStack(spacing: 8) {
      Image(systemName: "arrow.down.circle")
      Text(
        upstream.behind == 1
          ? "1 newer commit on \(upstream.name) is not in this \(here) yet."
          : "\(upstream.behind) newer commits on \(upstream.name) are not in this \(here) yet.")
      Spacer()
    }.font(.callout).foregroundStyle(.orange).padding(.horizontal, 16).frame(height: 32).background(Color.orange.opacity(0.12))
  }

  @ViewBuilder private var content: some View {
    let date = model.activityEvaluationDate
    switch shown {
    case .changes:
      if let checkout = place.checkout, checkout.status.location == .inWorkspace {
        VStack(spacing: 0) {
          WorkingBar(checkout: checkout, date: date, runChecks: checksRunner(for: checkout))
          ChangesView(
            browser: browser.uncommitted, source: .workingTree(checkout.id), checkout: checkout,
            isMainCheckout: checkout.id == repository.path, editor: editor, workspaces: model.workspaces, revision: model.scanRevision,
            date: date, preferences: preferences, inspect: { browser.inspections = [$0] })
        }
      } else {
        ContentUnavailableView(
          place.checkout?.summary(at: date) ?? "", systemImage: "folder.badge.questionmark",
          description: Text(
            place.checkout?.status.location == .unreachable
              ? "Git still lists this worktree. If its folder was deleted, the command git worktree prune takes it off the list."
              : "Logbook only reads folders inside a workspace.")
        ).frame(maxHeight: .infinity)
      }
    case .history:
      HistoryView(
        model: model, browser: browser, editor: editor, repository: repository, place: place, actingOn: actingOn, preferences: preferences,
        checksRunner: checksRunner)
    case .branches:
      if let actingOn {
        BranchesView(model: model, browser: browser, editor: editor, repository: repository, checkout: actingOn, show: show)
      }
    case .comparison: comparison(at: date)
    case .checks:
      if let checkout = place.checkout {
        ChecksView(
          model: model.checks, checkout: checkout, isMainCheckout: checkout.id == repository.path, commands: checks,
          recipient: model.reviews.recipient(among: claims.filter { model.reviews.reachable.contains($0.id) }, at: date), date: date,
          preferences: preferences, run: checksRunner(for: checkout) ?? {})
      }
    }
  }

  @ViewBuilder private func comparison(at date: Date) -> some View {
    if place.head == nil {
      ContentUnavailableView(
        "No Commits Yet", systemImage: "arrow.triangle.branch", description: Text("\(place.title) has nothing to compare yet.")
      ).frame(maxHeight: .infinity)
    } else if let defaultBranch, !repository.isDefaultBranch(place.branchName) {
      ChangesView(
        browser: browser.compared, source: comparisonSource, heading: "Changed against \(defaultBranch)", workspaces: model.workspaces,
        revision: model.scanRevision, date: date, preferences: preferences, review: review, inspect: { browser.inspections = [$0] })
    } else {
      ContentUnavailableView(
        "This Is \(defaultBranch ?? "the Default Branch")", systemImage: "arrow.triangle.branch",
        description: Text("Choose another branch to see everything it changes.")
      ).frame(maxHeight: .infinity)
    }
  }

  private var comparisonNote: String {
    guard let source = comparisonSource, let comparison = browser.compared.contents.value(for: source)?.comparison else { return "" }
    let ahead = comparison.ahead.counted("commit") + " ahead"
    return comparison.behind == 0 ? ahead : "\(ahead), \(comparison.behind) behind"
  }

  private var comparisonSource: ChangesBrowser.Source? {
    guard let defaultBranch, !repository.isDefaultBranch(place.branchName), let head = place.head,
      let path = repository.readablePath(preferring: place.id)
    else { return nil }
    return .comparison(head, with: defaultBranch, at: path)
  }
}

private struct BranchesView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  /// Where another branch is merged into.
  let checkout: CheckoutEntry
  let show: (_ checkout: String) -> Void
  @State private var newBranch: NewBranchRequest?

  private struct Key: Equatable {
    let repository: String
    let revision: Int
  }

  var body: some View {
    let subject = RepositoryBrowser.Subject(repository: repository.id)
    Group {
      if let failure = browser.branches.failure(for: subject) {
        ContentUnavailableView("Branches Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure))
      } else if let branches = browser.branches.value(for: subject) {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            group("On This Mac", branches.filter { !$0.isRemote }, of: branches)
            group("On a Remote", branches.filter(\.isRemote), of: branches)
          }.padding(.bottom, 12)
        }
      } else {
        LoadingMark()
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: Key(repository: repository.id, revision: model.scanRevision)) {
      await browser.loadBranches(of: repository, in: model.workspaces)
    }.sheet(item: $newBranch) { request in
      NewBranchForm(browser: browser, editor: editor, repository: repository, checkout: checkout, model: model, start: request.start) {
        newBranch = nil
      }
    }
  }

  @ViewBuilder private func group(_ title: String, _ shown: [Branch], of branches: [Branch]) -> some View {
    if !shown.isEmpty {
      Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
      ForEach(shown) { branch in
        row(branch).contextMenu {
          BranchActions(
            model: model, editor: editor, repository: repository, branch: branch, branches: branches, checkout: checkout, show: show,
            startBranch: { newBranch = NewBranchRequest(start: $0) })
        }
      }
    }
  }

  private func row(_ branch: Branch) -> some View {
    let place = repository.checkout(of: branch)
    return HStack(spacing: 12) {
      HStack(spacing: 6) {
        Image(systemName: branch.isRemote ? "cloud" : "arrow.triangle.branch").foregroundStyle(.secondary).frame(width: 18)
        Text(branch.name).fontWeight(place == nil ? .regular : .semibold).lineLimit(1).truncationMode(.middle)
        BadgeRow(badges: RepositoryBadge.badges(for: branch, in: repository))
      }.frame(width: 300, alignment: .leading)
      Text(branch.lastCommitSubject).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
      Text(place.map { $0.id == repository.path ? "Main checkout" : $0.id.abbreviatedPath } ?? "").foregroundStyle(.secondary).lineLimit(1)
        .truncationMode(.head).frame(width: 190, alignment: .leading)
      Text(branch.lastCommitAt?.briefly(at: model.activityEvaluationDate) ?? "").foregroundStyle(.secondary).frame(
        width: 96, alignment: .leading)
    }.padding(.horizontal, 16).frame(height: 28).contentShape(Rectangle()).accessibilityElement(children: .combine).accessibilityIdentifier(
      "branch-\(branch.id)")
  }
}
