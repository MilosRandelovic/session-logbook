import Foundation

struct DefaultBranch {
  let name: String
  /// There is a copy of `origin`’s branch here. Once the branch is gone there, its copy stays until a fetch prunes it.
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
  /// Branches whose commits are all on the default branch, here or on the remote.
  let integratedBranches: Set<Data>
  let canonicalPath: (_ path: String) -> String
  let git: (_ arguments: [String]) -> String?

  func status(
    of worktree: WorktreeRecord, authorization: WorkspacePathAuthorization, branch: BranchRecord?, changes: CheckoutStatus.Changes?,
    latestChange: CheckoutStatus.LatestChange? = nil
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
      head: worktree.head, upstream: branch.flatMap { hasOwnUpstream($0) ? $0.upstreamStatus : nil },
      aheadOfDefault: branch.flatMap(aheadOfDefault), isMerged: branch.map(isMerged) ?? false, changes: changes, latestChange: latestChange,
      lastCommitSubject: branch?.subject, lastCommitAt: branch?.timestamp.map(Date.init(timeIntervalSince1970:)))
  }

  private func isDefault(_ branch: BranchRecord) -> Bool {
    defaultBranch.map { ActivityReconciler.sameIdentity(branch.name, as: $0.name) } == true
  }

  private func hasOwnUpstream(_ branch: BranchRecord) -> Bool {
    RepositoryStatus.hasOwnUpstream(branch.name, following: branch.upstreamStatus)
  }

  private func aheadOfDefault(_ branch: BranchRecord) -> Int? {
    guard let defaultBranch, !hasOwnUpstream(branch), !isDefault(branch) else { return nil }
    return git(["rev-list", "--count", "\(defaultBranch.reference)..refs/heads/\(branch.name)"]).flatMap { Int(GitOutput.line(from: $0)) }
  }

  private func isMerged(_ branch: BranchRecord) -> Bool {
    Self.isMerged(
      branch.name, isOnDefault: !isDefault(branch) && integratedBranches.contains(Data(branch.name.utf8)),
      hasOwnUpstream: hasOwnUpstream(branch), readHistory: git)
  }

  /// Git also counts a new branch as merged, because it has nothing the default branch lacks. What tells them apart is a branch of its own on
  /// the remote, which counts even when it was pushed before its first commit, or a commit in its history here. A history that can’t be read
  /// shows no commit.
  static func isMerged(_ branch: String, isOnDefault: Bool, hasOwnUpstream: Bool, readHistory: (_ arguments: [String]) -> String?) -> Bool {
    guard isOnDefault else { return false }
    if hasOwnUpstream { return true }
    let history = readHistory(["reflog", "show", "--no-show-signature", "--format=%gs", "refs/heads/" + branch, "--"]) ?? ""
    return history.split(separator: "\n").contains { entry in
      ["commit", "cherry-pick", "revert", "am"].contains { entry.utf8.starts(with: $0.utf8) }
    }
  }
}

struct BranchRecord {
  let name: String
  /// Without the part of Git’s name for it that says where it is.
  let upstream: String?
  private let isUpstreamHere: Bool
  /// What Git says of the branch against its upstream: `ahead 1, behind 2`, `gone`, or nothing when they are the same.
  let tracking: String
  let timestamp: TimeInterval?
  let subject: String

  /// `reference` is Git’s whole name for what the branch follows, or nothing.
  init(name: String, following reference: String, tracking: String, timestamp: TimeInterval?, subject: String) {
    let local = GitOutput.referenceName(reference, under: "refs/heads/")
    self.name = name
    self.upstream = reference.isEmpty ? nil : local ?? GitOutput.referenceName(reference, under: "refs/remotes/") ?? reference
    self.isUpstreamHere = local != nil
    self.tracking = tracking
    self.timestamp = timestamp
    self.subject = subject
  }

  var upstreamStatus: CheckoutStatus.Upstream? {
    guard let upstream else { return nil }
    let counts = tracking.components(separatedBy: ", ").map { $0.split(separator: " ") }
    let count: (_ side: String) -> Int = { side in counts.first { $0.count == 2 && $0[0] == side }.flatMap { Int($0[1]) } ?? 0 }
    return CheckoutStatus.Upstream(
      name: upstream, ahead: count("ahead"), behind: count("behind"), isGone: tracking == "gone", isHere: isUpstreamHere)
  }
}

struct WorktreeRecord {
  let path: String
  let head: String
  let branch: String?
  let isBare: Bool
}
