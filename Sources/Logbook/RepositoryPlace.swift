import LogbookCore

/// What the details of a repository are about: one of its checkouts, or a branch that has none.
enum RepositoryPlace: Identifiable, Equatable, Sendable {
  case checkout(CheckoutEntry)
  case branch(Branch)

  /// A checkout’s path, or what identifies the branch.
  var id: String {
    switch self {
    case .checkout(let checkout): checkout.id
    case .branch(let branch): branch.id
    }
  }
  var checkout: CheckoutEntry? { if case .checkout(let checkout) = self { checkout } else { nil } }
  var branchName: String? {
    switch self {
    case .checkout(let checkout): checkout.status.branch
    case .branch(let branch): branch.name
    }
  }
  var title: String {
    switch self {
    case .checkout(let checkout): checkout.branchName
    case .branch(let branch): branch.name
    }
  }
  /// Nil in a checkout without a commit.
  var head: String? {
    switch self {
    case .checkout(let checkout): checkout.status.hasCommits ? checkout.status.head : nil
    case .branch(let branch): branch.head
    }
  }
}

extension RepositoryEntry {
  /// A branch is shown through the checkout it is in, when it has one.
  func place(of branch: Branch) -> RepositoryPlace { checkout(of: branch).map(RepositoryPlace.checkout) ?? .branch(branch) }

  func checkout(of branch: Branch) -> CheckoutEntry? {
    branch.isRemote ? nil : checkouts.first { $0.status.branch.map { ActivityReconciler.sameIdentity($0, as: branch.name) } == true }
  }

  /// The views there are of a place. The Repositories tab has the branches with the main checkout, while a tab of its own has them in the
  /// sidebar. `hasChecks` says whether the configuration lists any.
  func sections(of place: RepositoryPlace, inOwnTab: Bool, hasChecks: Bool) -> [RepositoryBrowser.Section] {
    let hasBranches = !inOwnTab && place.id == path
    return RepositoryBrowser.Section.allCases.filter { section in
      switch section {
      // A branch that isn’t checked out has no files to look at.
      case .changes: place.checkout != nil
      case .history: true
      case .branches: hasBranches
      case .comparison: !hasBranches && status?.defaultBranch != nil
      case .checks: hasChecks && place.checkout?.status.location == .inWorkspace
      }
    }
  }

  func badges(for place: RepositoryPlace) -> [RepositoryBadge] {
    switch place {
    case .checkout(let checkout): RepositoryBadge.badges(for: checkout, in: self)
    case .branch(let branch): RepositoryBadge.badges(for: branch, in: self)
    }
  }

  func upstream(of place: RepositoryPlace) -> CheckoutStatus.Upstream? {
    switch place {
    case .checkout(let checkout): checkout.status.upstream
    case .branch(let branch): ownUpstream(of: branch)
    }
  }

  /// Everything the history of a place starts from. All checkouts have the same one. A branch has its own, so that it is at the top however
  /// old it is.
  func historyTips(of place: RepositoryPlace) -> [String] {
    switch place {
    case .checkout: historyTips
    case .branch(let branch): [branch.head]
    }
  }
}
