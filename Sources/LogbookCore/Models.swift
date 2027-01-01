import Foundation

public enum WorkStatus: String, Codable, CaseIterable, Hashable, Sendable {
  case active
  case waiting
  case blocked
  case completed
  case abandoned

  public var isOpen: Bool {
    switch self {
    case .active, .waiting, .blocked: true
    case .completed, .abandoned: false
    }
  }
}

public enum PullRequestState: String, Codable, CaseIterable, Hashable, Sendable {
  case draft
  case open
  case merged
  case closed
}

public enum CheckStatus: String, Codable, CaseIterable, Hashable, Sendable {
  case unknown
  case pending
  case passing
  case failing
}

public enum WorkActivityState: String, Codable, Hashable, Sendable {
  case current
  case stale
  case drifted
}

public enum HeartbeatPolicy: Equatable, Sendable {
  case refresh
  case preserve
}

public struct WorkRegistration: Sendable {
  public var sessionID: String
  public var sessionTitle: String? = nil
  public var harness: String
  public var theme: String?
  public var repositoryPath: String
  public var branch: String
  public var summary: String
  public var worktreePath: String?
  public var pullRequestURL: String?
  public var pullRequestState: PullRequestState?
  public var checkStatus: CheckStatus?

  public init(
    sessionID: String, harness: String, sessionTitle: String? = nil, theme: String? = nil, repositoryPath: String, branch: String,
    summary: String, worktreePath: String? = nil, pullRequestURL: String? = nil, pullRequestState: PullRequestState? = nil,
    checkStatus: CheckStatus? = nil
  ) {
    self.sessionID = sessionID
    self.sessionTitle = sessionTitle
    self.harness = harness
    self.theme = theme
    self.repositoryPath = repositoryPath
    self.branch = branch
    self.summary = summary
    self.worktreePath = worktreePath
    self.pullRequestURL = pullRequestURL
    self.pullRequestState = pullRequestState
    self.checkStatus = checkStatus
  }
}

public struct WorkItem: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public var sessionID: String
  public var sessionTitle: String? = nil
  public var harness: String
  public var theme: String
  public var repositoryPath: String
  public var repositoryName: String
  public var branch: String
  public var summary: String
  public var worktreePath: String?
  public var pullRequestURL: String?
  public var pullRequestState: PullRequestState?
  public var checkStatus: CheckStatus
  public var status: WorkStatus
  public var createdAt: Date
  public var updatedAt: Date
  public var heartbeatAt: Date
  public var harnessActivityAt: Date? = nil
  public var observedActivityAt: Date? = nil
  public var closedAt: Date?

  public static let staleInterval: TimeInterval = 2 * 24 * 60 * 60
  public static let logUpdateGraceInterval: TimeInterval = 60 * 60

  /// Whether its paths can be looked up. Those of an older claim can be relative, and then only say what the claim was about.
  public var hasEligiblePaths: Bool {
    repositoryPath.utf8.first == 0x2F && !repositoryPath.utf8.contains(0)
      && (worktreePath.map { $0.utf8.first == 0x2F && !$0.utf8.contains(0) } ?? true)
  }

  public func activityState(at date: Date) -> WorkActivityState {
    guard status.isOpen else { return .current }
    if date.timeIntervalSince(lastActivityAt) > Self.staleInterval { return .stale }
    let latestObservedActivity = max(harnessActivityAt ?? .distantPast, observedActivityAt ?? .distantPast)
    if latestObservedActivity > heartbeatAt, date.timeIntervalSince(heartbeatAt) > Self.logUpdateGraceInterval { return .drifted }
    return .current
  }

  public func isStale(at date: Date) -> Bool { activityState(at: date) == .stale }
  public func isDrifted(at date: Date) -> Bool { activityState(at: date) == .drifted }
  public var isPullRequest: Bool { pullRequestURL != nil }
  public var lastActivityAt: Date { max(heartbeatAt, max(harnessActivityAt ?? .distantPast, observedActivityAt ?? .distantPast)) }
}

public struct ThemeGroup: Identifiable, Hashable, Sendable {
  public var id: String { name }
  public let name: String
  public let items: [WorkItem]

  public var repositories: [RepositoryGroup] { items.groupedByRepository() }
  public var pullRequests: [WorkItem] { items.filter(\.isPullRequest) }
  public var localBranches: [WorkItem] { items.filter { !$0.isPullRequest } }
  public var openPullRequestCount: Int { pullRequests.count { $0.pullRequestState == .open || $0.pullRequestState == .draft } }
  public var mergedPullRequestCount: Int { pullRequests.count { $0.pullRequestState == .merged } }
  public var failingCheckCount: Int { pullRequests.count { $0.checkStatus == .failing } }
  public var lastActivityAt: Date { items.map(\.lastActivityAt).max() ?? .distantPast }
}

public struct RepositoryGroup: Identifiable, Hashable, Sendable {
  public var id: String { path }
  public let name: String
  public let path: String
  public let items: [WorkItem]

  public var pullRequests: [WorkItem] { items.filter(\.isPullRequest) }
  public var localBranches: [WorkItem] { items.filter { !$0.isPullRequest } }
  public var themes: [String] { Array(Set(items.map(\.theme))).sorted() }
  public var lastActivityAt: Date { items.map(\.lastActivityAt).max() ?? .distantPast }
}

public struct SessionGroup: Identifiable, Hashable, Sendable {
  public var id: String { Self.identity(harness: harness, sessionID: sessionID) }
  public let sessionID: String
  public let harness: String
  public let items: [WorkItem]

  public var lastActivityAt: Date { items.map(\.lastActivityAt).max() ?? .distantPast }
  public func isStale(at date: Date) -> Bool {
    let openItems = items.filter { $0.status.isOpen }
    return !openItems.isEmpty && openItems.allSatisfy { $0.isStale(at: date) }
  }
  public func isDrifted(at date: Date) -> Bool { items.contains { $0.isDrifted(at: date) } }
  public var themes: [String] { Array(Set(items.map(\.theme))).sorted() }

  public static func identity(harness: String, sessionID: String) -> String {
    "\(Data(harness.utf8).base64EncodedString()):\(Data(sessionID.utf8).base64EncodedString())"
  }
}

public struct WorkspaceRoot: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let path: String
  public let name: String
  public let addedAt: Date
  public var lastScannedAt: Date?
  public var aliases: [String] = []
  /// True while the workspace is shown but never read: its folder isn’t on this Mac, or an old version stored it without proof of what was
  /// selected. Loading a configuration that names the folder grants it once the folder is there.
  public var isUngranted: Bool = false
  /// Absolute paths of the repositories the configuration lists here, in its order. Discovery looks at these and nowhere else.
  public var repositories: [String] = []

  private enum CodingKeys: String, CodingKey { case id, path, name, addedAt, lastScannedAt, aliases, isUngranted, repositories }

  public init(
    id: String, path: String, name: String, addedAt: Date, lastScannedAt: Date? = nil, aliases: [String] = [], isUngranted: Bool = false,
    repositories: [String] = []
  ) {
    self.repositories = repositories
    self.id = id
    self.path = path
    self.name = name
    self.addedAt = addedAt
    self.lastScannedAt = lastScannedAt
    self.aliases = aliases
    self.isUngranted = isUngranted
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try values.decode(String.self, forKey: .id), path: try values.decode(String.self, forKey: .path),
      name: try values.decode(String.self, forKey: .name), addedAt: try values.decode(Date.self, forKey: .addedAt),
      lastScannedAt: try values.decodeIfPresent(Date.self, forKey: .lastScannedAt),
      aliases: try values.decodeIfPresent([String].self, forKey: .aliases) ?? [],
      isUngranted: try values.decodeIfPresent(Bool.self, forKey: .isUngranted) ?? false,
      repositories: try values.decodeIfPresent([String].self, forKey: .repositories) ?? [])
  }
}

public struct DiscoveredWork: Identifiable, Codable, Hashable, Sendable {
  public var id: String {
    let repository = Data(repositoryPath.utf8).base64EncodedString()
    let reference = Data(branch.utf8).base64EncodedString()
    let checkout = worktreePath.map { "some:" + Data($0.utf8).base64EncodedString() } ?? "none"
    let identity = "\(repository):\(reference):\(checkout)"
    return isDetachedCheckout ? "detached:" + identity : identity
  }
  public let workspaceID: String
  public let repositoryPath: String
  public let repositoryName: String
  public let branch: String
  public let worktreePath: String?
  public let upstream: String?
  public let lastCommitSubject: String
  public let lastCommitAt: Date?
  public let workingTreeActivityAt: Date?
  public let isDirty: Bool
  public let isOutsideWorkspace: Bool
  public let isDetachedCheckout: Bool

  private enum CodingKeys: String, CodingKey {
    case workspaceID, repositoryPath, repositoryName, branch, worktreePath, upstream, lastCommitSubject, lastCommitAt
    case workingTreeActivityAt, isDirty, isOutsideWorkspace, isDetachedCheckout
  }

  public var detectedActivityAt: Date? { detectedActivityAt(noLaterThan: nil) }

  public func detectedActivityAt(noLaterThan evaluationTime: Date?) -> Date? {
    [lastCommitAt, workingTreeActivityAt].compactMap { $0 }.filter { candidate in
      guard let evaluationTime else { return true }
      return candidate.timeIntervalSince1970.isFinite && candidate <= evaluationTime
    }.max()
  }

  public init(
    workspaceID: String, repositoryPath: String, repositoryName: String, branch: String, worktreePath: String? = nil,
    upstream: String? = nil, lastCommitSubject: String, lastCommitAt: Date? = nil, workingTreeActivityAt: Date? = nil,
    isDirty: Bool = false, isOutsideWorkspace: Bool = false, isDetachedCheckout: Bool = false
  ) {
    self.workspaceID = workspaceID
    self.repositoryPath = repositoryPath
    self.repositoryName = repositoryName
    self.branch = branch
    self.worktreePath = worktreePath
    self.upstream = upstream
    self.lastCommitSubject = lastCommitSubject
    self.lastCommitAt = lastCommitAt
    self.workingTreeActivityAt = workingTreeActivityAt
    self.isDirty = isDirty
    self.isOutsideWorkspace = isOutsideWorkspace
    self.isDetachedCheckout = isDetachedCheckout
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      workspaceID: try values.decode(String.self, forKey: .workspaceID),
      repositoryPath: try values.decode(String.self, forKey: .repositoryPath),
      repositoryName: try values.decode(String.self, forKey: .repositoryName), branch: try values.decode(String.self, forKey: .branch),
      worktreePath: try values.decodeIfPresent(String.self, forKey: .worktreePath),
      upstream: try values.decodeIfPresent(String.self, forKey: .upstream),
      lastCommitSubject: try values.decode(String.self, forKey: .lastCommitSubject),
      lastCommitAt: try values.decodeIfPresent(Date.self, forKey: .lastCommitAt),
      workingTreeActivityAt: try values.decodeIfPresent(Date.self, forKey: .workingTreeActivityAt),
      isDirty: try values.decode(Bool.self, forKey: .isDirty),
      isOutsideWorkspace: try values.decode(Bool.self, forKey: .isOutsideWorkspace),
      isDetachedCheckout: try values.decodeIfPresent(Bool.self, forKey: .isDetachedCheckout) ?? false)
  }
}

public extension Array where Element == WorkItem {
  func groupedByTheme() -> [ThemeGroup] {
    Dictionary(grouping: self) { $0.theme.isEmpty ? "Unsorted" : $0.theme }.map { name, items in
      ThemeGroup(name: name, items: items.sorted { $0.updatedAt > $1.updatedAt })
    }.sorted { $0.lastActivityAt > $1.lastActivityAt }
  }

  func groupedByRepository() -> [RepositoryGroup] {
    Dictionary(grouping: self, by: \.repositoryPath).compactMap { path, items in
      guard let first = items.first else { return nil }
      return RepositoryGroup(name: first.repositoryName, path: path, items: items.sorted { $0.updatedAt > $1.updatedAt })
    }.sorted { $0.lastActivityAt > $1.lastActivityAt }
  }

  func groupedBySession() -> [SessionGroup] {
    let groups = Dictionary(grouping: self) { SessionGroup.identity(harness: $0.harness, sessionID: $0.sessionID) }
    return groups.values.compactMap { items in
      guard let first = items.first else { return nil }
      return SessionGroup(sessionID: first.sessionID, harness: first.harness, items: items.sorted { $0.updatedAt > $1.updatedAt })
    }.sorted { $0.lastActivityAt == $1.lastActivityAt ? $0.id < $1.id : $0.lastActivityAt > $1.lastActivityAt }
  }
}
