import Foundation

struct DefaultBranch {
  let name: String
  /// The remote names it as its default, rather than it being the usual name for one.
  let isOnRemote: Bool

  var localReference: String { "refs/heads/" + name }
  var remoteReference: String? { isOnRemote ? "refs/remotes/origin/" + name : nil }
  /// Where finished work ends up: the remote’s copy, when there is one, can be ahead of a default branch that hasn’t been pulled.
  var reference: String { remoteReference ?? localReference }
}

/// Decides what the repository list says about each checkout, from what the scan has read already and, only for a checkout that needs it,
/// one more query.
struct CheckoutStatusReader {
  let listedPath: String
  let defaultBranch: DefaultBranch?
  /// Checked out branches whose commits are all on the default branch, here or on the remote.
  let integratedBranches: Set<Data>
  let canonicalPath: (_ path: String) -> String
  let git: (_ arguments: [String]) -> String?

  func status(
    of worktree: WorktreeRecord, authorization: WorkspacePathAuthorization, branch: BranchRecord?, changes: CheckoutStatus.Changes?
  ) -> CheckoutStatus {
    let location: CheckoutStatus.Location =
      switch authorization {
      case .inside: .inWorkspace
      case .unresolved: .unreachable
      case .noMatchingGrant, .outside: .outsideWorkspaces
      }
    // Only a granted path may be resolved. The listed checkout keeps the path it is listed by, so that it can be told from the others.
    let resolvedPath = location == .inWorkspace ? canonicalPath(worktree.path) : macOSRootAlias(worktree.path)
    return CheckoutStatus(
      path: resolvedPath == canonicalPath(listedPath) ? listedPath : resolvedPath, location: location, branch: worktree.branch,
      head: worktree.head, upstream: branch.flatMap { ownUpstream(of: $0) == nil ? nil : $0.upstreamStatus },
      aheadOfDefault: branch.flatMap(aheadOfDefault), isMerged: branch.map(isMerged) ?? false, changes: changes,
      lastCommitSubject: branch?.subject, lastCommitAt: branch?.timestamp.map(Date.init(timeIntervalSince1970:)))
  }

  private func isDefault(_ branch: BranchRecord) -> Bool {
    defaultBranch.map { ActivityReconciler.sameIdentity(branch.name, as: $0.name) } == true
  }

  /// A new branch often follows the default branch it was made from. That says where its work will go, not that the branch is on a remote.
  private func ownUpstream(of branch: BranchRecord) -> String? {
    guard let defaultBranch, !isDefault(branch) else { return branch.upstream }
    return [defaultBranch.name, "origin/" + defaultBranch.name].contains(branch.upstream) ? nil : branch.upstream
  }

  private func aheadOfDefault(_ branch: BranchRecord) -> Int? {
    guard let defaultBranch, ownUpstream(of: branch) == nil, !isDefault(branch) else { return nil }
    return git(["rev-list", "--count", "\(defaultBranch.reference)..refs/heads/\(branch.name)"]).flatMap { Int(GitOutput.line(from: $0)) }
  }

  /// Git also counts a new branch as merged, because it has nothing the default branch lacks. What tells them apart is a branch of its own on
  /// the remote, or a commit in its history here.
  private func isMerged(_ branch: BranchRecord) -> Bool {
    guard !isDefault(branch), integratedBranches.contains(Data(branch.name.utf8)) else { return false }
    if ownUpstream(of: branch) != nil { return true }
    guard let history = git(["reflog", "show", "--format=%gs", "refs/heads/" + branch.name, "--"]) else { return false }
    return history.split(separator: "\n").contains { entry in
      ["commit", "cherry-pick", "revert", "am"].contains { entry.utf8.starts(with: $0.utf8) }
    }
  }
}

struct BranchRecord {
  let name: String
  let upstream: String?
  /// What Git says of the branch against its upstream: `ahead 1, behind 2`, `gone`, or nothing when they are the same.
  let tracking: String
  let timestamp: TimeInterval?
  let subject: String

  var upstreamStatus: CheckoutStatus.Upstream? {
    guard let upstream else { return nil }
    let counts = tracking.components(separatedBy: ", ").map { $0.split(separator: " ") }
    let count: (_ side: String) -> Int = { side in counts.first { $0.count == 2 && $0[0] == side }.flatMap { Int($0[1]) } ?? 0 }
    return CheckoutStatus.Upstream(name: upstream, ahead: count("ahead"), behind: count("behind"), isGone: tracking == "gone")
  }
}

struct WorktreeRecord {
  let path: String
  let head: String
  let branch: String?
  let isBare: Bool
}
