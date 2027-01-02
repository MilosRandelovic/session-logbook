import Foundation

/// What a scan found out about a repository the configuration lists. Every listed repository in a workspace that could be opened has one,
/// so that one that is missing or can’t be read still shows as such.
public struct RepositoryStatus: Identifiable, Equatable, Sendable {
  public enum Condition: Equatable, Sendable {
    case read
    /// Listed, but not on this Mac.
    case absent
    /// There, but Git couldn’t read it or it changed during the scan. The scan’s issues say why.
    case unreadable
  }

  public let workspaceID: String
  public let path: String
  public let condition: Condition
  public let defaultBranch: String?
  /// Nil when Git couldn’t say, which is different from having none.
  public let remotes: [String]?
  /// Where `origin` is, or else the first of its remotes.
  public let remoteAddress: String?
  /// The checkout at `path` first, then the other worktrees by path.
  public let checkouts: [CheckoutStatus]

  // The same folder can be listed by two workspaces, and shows in both.
  public var id: String { Self.id(workspaceID: workspaceID, path: path) }
  public static func id(workspaceID: String, path: String) -> String { workspaceID + ":" + path }
  public var name: String { URL(fileURLWithPath: path).lastPathComponent }
  public var mainCheckout: CheckoutStatus? { checkouts.first { $0.path == path } }
  public var worktrees: [CheckoutStatus] { checkouts.filter { $0.path != path } }

  public init(
    workspaceID: String, path: String, condition: Condition = .read, defaultBranch: String? = nil, remotes: [String]? = nil,
    remoteAddress: String? = nil, checkouts: [CheckoutStatus] = []
  ) {
    self.workspaceID = workspaceID
    self.path = path
    self.condition = condition
    self.defaultBranch = defaultBranch
    self.remotes = remotes
    self.remoteAddress = remoteAddress
    self.checkouts = checkouts
  }
}

/// One folder a repository is checked out in.
public struct CheckoutStatus: Identifiable, Equatable, Sendable {
  public struct Changes: Equatable, Sendable {
    /// As many files as `RepositoryReader.changes` lists: an untracked folder counts once, and so does a file that Git was told to forget and
    /// that is still there.
    public let count: Int
    public let conflictCount: Int

    public init(count: Int, conflictCount: Int = 0) {
      self.count = count
      self.conflictCount = conflictCount
    }
  }

  public struct Upstream: Equatable, Sendable {
    public let name: String
    public let ahead: Int
    public let behind: Int
    /// The branch is set to follow one that its remote no longer has.
    public let isGone: Bool
    /// It is a branch of this repository and not one on a remote.
    public let isHere: Bool

    public init(name: String, ahead: Int = 0, behind: Int = 0, isGone: Bool = false, isHere: Bool = false) {
      self.name = name
      self.ahead = ahead
      self.behind = behind
      self.isGone = isGone
      self.isHere = isHere
    }
  }

  public struct LatestChange: Equatable, Sendable {
    public let path: String
    public let modifiedAt: Date

    public init(path: String, modifiedAt: Date) {
      self.path = path
      self.modifiedAt = modifiedAt
    }
  }

  public enum Location: Equatable, Sendable {
    case inWorkspace
    /// Git names the folder, but no workspace grants it, so nothing in it was looked at.
    case outsideWorkspaces
    /// The folder can’t be reached, usually because it was deleted without telling Git.
    case unreachable
  }

  public let path: String
  public let location: Location
  /// Nil when no branch is checked out.
  public let branch: String?
  public let head: String
  /// Only the branch’s own, as `RepositoryStatus.hasOwnUpstream` tells it from one it was made from.
  public let upstream: Upstream?
  /// Commits that are not on the default branch, for a branch without an upstream of its own. Nil when it has one, is the default, or Git
  /// couldn’t say.
  public let aheadOfDefault: Int?
  /// The default branch has all of this branch’s commits, and it had some of its own. A branch with its own upstream counts as having had some.
  public let isMerged: Bool
  /// Nil when the folder wasn’t or couldn’t be looked at, which is different from having no changes.
  public let changes: Changes?
  /// The uncommitted file that was written last. Nil when there is none, or when it is gone.
  public let latestChange: LatestChange?
  public let lastCommitSubject: String?
  public let lastCommitAt: Date?

  public var id: String { path }
  public var hasCommits: Bool { !head.utf8.allSatisfy { $0 == UInt8(ascii: "0") } }

  public init(
    path: String, location: Location = .inWorkspace, branch: String?, head: String, upstream: Upstream? = nil, aheadOfDefault: Int? = nil,
    isMerged: Bool = false, changes: Changes? = nil, latestChange: LatestChange? = nil, lastCommitSubject: String? = nil,
    lastCommitAt: Date? = nil
  ) {
    self.path = path
    self.location = location
    self.branch = branch
    self.head = head
    self.upstream = upstream
    self.aheadOfDefault = aheadOfDefault
    self.isMerged = isMerged
    self.changes = changes
    self.latestChange = latestChange
    self.lastCommitSubject = lastCommitSubject
    self.lastCommitAt = lastCommitAt
  }

  /// What is still known when the folder can no longer be proven to be this checkout.
  var withoutChanges: Self {
    Self(
      path: path, location: location, branch: branch, head: head, upstream: upstream, aheadOfDefault: aheadOfDefault, isMerged: isMerged,
      lastCommitSubject: lastCommitSubject, lastCommitAt: lastCommitAt)
  }
}

extension RepositoryStatus {
  /// Whether a branch is on a remote itself. A new one often follows the branch it was made from, which says where its work will go and not
  /// that it was published.
  public static func hasOwnUpstream(_ branch: String, following upstream: CheckoutStatus.Upstream?) -> Bool {
    guard let upstream, !upstream.isHere, let slash = upstream.name.utf8.firstIndex(of: UInt8(ascii: "/")) else { return false }
    return upstream.name.utf8[slash...].dropFirst().elementsEqual(branch.utf8)
  }
}
