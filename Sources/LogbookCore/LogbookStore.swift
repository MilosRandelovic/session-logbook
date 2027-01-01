import CSQLite
import Foundation

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class ObservationBudget: Sendable {
  private let timeSource: @Sendable () -> ContinuousClock.Instant
  let busyHandlerEntered: (@Sendable () -> Void)?
  let busyWait: @Sendable (_ milliseconds: Int32) -> Void
  let deadline: ContinuousClock.Instant

  init(
    timeSource: @escaping @Sendable () -> ContinuousClock.Instant, busyHandlerEntered: (@Sendable () -> Void)? = nil,
    busyWait: @escaping @Sendable (_ milliseconds: Int32) -> Void
  ) {
    self.timeSource = timeSource
    self.busyHandlerEntered = busyHandlerEntered
    self.busyWait = busyWait
    self.deadline = timeSource().advanced(by: .seconds(3))
  }

  var expired: Bool { timeSource() >= deadline }

  func check() throws { if expired { throw LogbookError.database("Harness activity observation timed out") } }

  func timeout(maximum: TimeInterval = .infinity, reserving cleanup: TimeInterval = 0) throws -> TimeInterval {
    try check()
    let remaining = timeSource().duration(to: deadline).components
    let available = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18 - cleanup
    guard available > 0 else { throw LogbookError.database("Harness activity observation timed out") }
    return min(maximum, available)
  }
}

// The lock protects the connection table; callbacks are removed before releasing their immutable budget and closing the connection.
private final class ConnectionBudgets: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [OpaquePointer: ObservationBudget] = [:]
  func set(_ budget: ObservationBudget?, for database: OpaquePointer) { lock.withLock { values[database] = budget } }
  func budget(for database: OpaquePointer) -> ObservationBudget? { lock.withLock { values[database] } }
  var count: Int { lock.withLock { values.count } }
}

func sqliteObservationBusyHandler(_ context: UnsafeMutableRawPointer?, _: Int32) -> Int32 {
  guard let context else { return 0 }
  let budget = Unmanaged<ObservationBudget>.fromOpaque(context).takeUnretainedValue()
  budget.busyHandlerEntered?()
  guard let remaining = try? budget.timeout(maximum: 0.01) else { return 0 }
  budget.busyWait(Int32(min(10, max(0, remaining * 1_000))))
  return budget.expired ? 0 : 1
}

func sqliteObservationProgressHandler(_ context: UnsafeMutableRawPointer?) -> Int32 {
  guard let context else { return 1 }
  return Unmanaged<ObservationBudget>.fromOpaque(context).takeUnretainedValue().expired ? 1 : 0
}

public enum LogbookError: LocalizedError, Sendable {
  case invalid(String)
  case database(String)
  case notFound(String)

  /// Somebody has committed since the user saw the commit that is to be amended.
  public static let isNotLastCommit = LogbookError.invalid(
    "There is another commit by now, so the last one isn’t the one you chose to amend.")

  public var errorDescription: String? {
    switch self {
    case .invalid(let message), .database(let message), .notFound(let message): message
    }
  }
}

enum LogbookStoreReadKind: Sendable { case workspaces, aliases, items, item, workspace, scalar, columns, authorization }
enum LogbookStoreCleanupStage: Sendable { case handlersRemoved, budgetRemoved }

struct LogbookStoreTestHooks: Sendable {
  var mailboxWillWrite: (@Sendable () -> Void)?
  var sharedCache = false
  var columnMissing: (@Sendable (_ table: String, _ column: String) -> Void)?
  var columnAdding: (@Sendable (_ table: String, _ column: String) -> Void)?
  var registrationConverged: (@Sendable (_ item: WorkItem) -> Void)?
  var snapshotRootsRead: (@Sendable () throws -> Void)?
  var connectionPrepared: (@Sendable (_ database: OpaquePointer) -> Void)?
  var workspaceMigrationIdentityWillChoose: (@Sendable (_ workspace: WorkspaceRoot, _ stable: Bool) -> Void)?
  var workspaceMigrationIdentityDidChoose: (@Sendable (_ workspace: WorkspaceRoot, _ identity: String) -> Void)?
  var beforeReadStep: (@Sendable (_ database: OpaquePointer, _ kind: LogbookStoreReadKind) -> Void)?
  var beforeRawExecution: (@Sendable (_ database: OpaquePointer, _ sql: String) -> Void)?
  var rawRetry: (@Sendable (_ result: Int32, _ milliseconds: Int32) -> Void)?
  var connectionCleanup: (@Sendable (_ database: OpaquePointer, _ stage: LogbookStoreCleanupStage, _ budgetCount: Int) -> Void)?
}

public final class LogbookStore: Sendable {
  private static let claimIdentityPredicate = """
    substr(repository_path, 1, 1) = '/' AND instr(CAST(repository_path AS BLOB), X'00') = 0
    AND (worktree_path IS NULL OR (substr(worktree_path, 1, 1) = '/' AND instr(CAST(worktree_path AS BLOB), X'00') = 0))
    """

  let codexTitleDirectory: URL?
  public let databaseURL: URL
  let now: @Sendable () -> Date
  private let mutationReadHook: (@Sendable () -> Void)?
  private let activityCheckoutHook: (@Sendable () throws -> Void)?
  private let busyTimeoutMilliseconds: Int32
  private let connectionBudgets = ConnectionBudgets()
  private let observationOptions: ActivityObservationOptions
  let testHooks: LogbookStoreTestHooks

  public convenience init(runtime: LogbookRuntime, databaseURL: URL, codexTitleDirectory: URL? = nil) {
    self.init(runtime: runtime, databaseURL: databaseURL, codexTitleDirectory: codexTitleDirectory, initializationNow: runtime.now)
  }

  convenience init(runtime: LogbookRuntime, databaseURL: URL, mutationReadHook: @escaping @Sendable () -> Void) {
    self.init(runtime: runtime, databaseURL: databaseURL, mutationReadHook: mutationReadHook, initializationNow: runtime.now)
  }

  convenience init(
    runtime: LogbookRuntime, databaseURL: URL, busyTimeoutMilliseconds: Int32, testHooks: LogbookStoreTestHooks = LogbookStoreTestHooks()
  ) {
    self.init(
      runtime: runtime, databaseURL: databaseURL, busyTimeoutMilliseconds: busyTimeoutMilliseconds, testHooks: testHooks,
      initializationNow: runtime.now)
  }

  convenience init(runtime: LogbookRuntime, databaseURL: URL, activityCheckoutHook: @escaping @Sendable () throws -> Void) {
    self.init(runtime: runtime, databaseURL: databaseURL, activityCheckoutHook: activityCheckoutHook, initializationNow: runtime.now)
  }

  convenience init(
    runtime: LogbookRuntime, databaseURL: URL, observationOptions: ActivityObservationOptions,
    activityCheckoutHook: (@Sendable () throws -> Void)? = nil, testHooks: LogbookStoreTestHooks = LogbookStoreTestHooks()
  ) {
    self.init(
      runtime: runtime, databaseURL: databaseURL, activityCheckoutHook: activityCheckoutHook, observationOptions: observationOptions,
      testHooks: testHooks, initializationNow: runtime.now)
  }

  convenience init(runtime: LogbookRuntime, databaseURL: URL, testHooks: LogbookStoreTestHooks) {
    self.init(runtime: runtime, databaseURL: databaseURL, testHooks: testHooks, initializationNow: runtime.now)
  }

  private init(
    runtime: LogbookRuntime, databaseURL: URL, mutationReadHook: (@Sendable () -> Void)? = nil,
    activityCheckoutHook: (@Sendable () throws -> Void)? = nil, busyTimeoutMilliseconds: Int32 = 5_000,
    observationOptions: ActivityObservationOptions? = nil, testHooks: LogbookStoreTestHooks = LogbookStoreTestHooks(),
    codexTitleDirectory: URL? = nil, initializationNow: @escaping @Sendable () -> Date
  ) {
    self.codexTitleDirectory = codexTitleDirectory
    self.databaseURL = databaseURL
    self.now = initializationNow
    self.mutationReadHook = mutationReadHook
    self.activityCheckoutHook = activityCheckoutHook
    self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
    self.observationOptions =
      observationOptions ?? ActivityObservationOptions(runtime: runtime, timeSource: runtime.monotonicNow, busyWait: runtime.wait)
    self.testHooks = testHooks
  }

  public func prepare() throws { try withDatabase { _ in () } }

  private func setSessionTitle(_ value: String, sessionID: String, harness: String, database: OpaquePointer) throws -> String {
    guard let title = SessionTitles.normalized(value) else {
      throw LogbookError.invalid("sessionTitle must be one line of 1–512 UTF-8 bytes")
    }
    try execute(
      database, sql: "INSERT OR REPLACE INTO session_titles (harness, session_id, title) VALUES (?, ?, ?)",
      values: [harness, sessionID, title])
    return title
  }

  private func applyingSessionTitles(_ items: [WorkItem]) -> [WorkItem] {
    let ids = Set(items.lazy.filter { $0.harness == "codex" && $0.sessionTitle == nil }.map(\.sessionID))
    let titles = SessionTitles.codex(in: codexTitleDirectory, matching: ids)
    guard !titles.isEmpty else { return items }
    return items.map { item in
      var result = item
      if item.harness == "codex", item.sessionTitle == nil { result.sessionTitle = titles[item.sessionID] }
      return result
    }
  }

  @discardableResult public func register(_ registration: WorkRegistration) throws -> WorkItem {
    let sessionID = registration.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
    let harness = registration.harness.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawRepositoryPath = registration.repositoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let branch = registration.branch.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
    let summary = registration.summary.trimmingCharacters(in: .whitespacesAndNewlines)
    let theme = registration.theme?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedTheme = theme.map { $0.isEmpty ? "Unsorted" : $0 }
    let rawWorktreePath = registration.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines)
    let pullRequestURL = registration.pullRequestURL?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionID.isEmpty else { throw LogbookError.invalid("sessionId is required") }
    guard !harness.isEmpty else { throw LogbookError.invalid("harness is required") }
    guard !rawRepositoryPath.isEmpty else { throw LogbookError.invalid("repositoryPath is required") }
    guard !branch.isEmpty else { throw LogbookError.invalid("branch is required") }
    guard !summary.isEmpty else { throw LogbookError.invalid("summary is required") }
    guard pullRequestURL != "" || registration.pullRequestState == nil else {
      throw LogbookError.invalid("pullRequestState cannot be set while clearing pullRequestUrl")
    }

    var item = try withDatabase { database in
      try withImmediateTransaction(database) {
        let repositoryPath = try pathForIdentity(rawRepositoryPath, database: database)
        let worktreePath = try rawWorktreePath.map { path in try path.isEmpty ? "" : pathForIdentity(path, database: database) }
        try canonicalizeStoredClaims(database)
        let existingID = try scalarString(
          database,
          sql:
            "SELECT id FROM work_items WHERE session_id = ? AND repository_path = ? AND branch = ? AND \(Self.claimIdentityPredicate) LIMIT 1",
          values: [sessionID, repositoryPath, branch])
        let existing = try existingID.flatMap { try fetch(database, id: $0) }
        let effectivePullRequestURL = pullRequestURL ?? existing?.pullRequestURL
        guard registration.pullRequestState == nil || effectivePullRequestURL?.isEmpty == false else {
          throw LogbookError.invalid("pullRequestState requires a pullRequestUrl")
        }
        if let registrationConverged = testHooks.registrationConverged, let existingID, let item = try fetch(database, id: existingID) {
          registrationConverged(item)
        }
        let id = existingID ?? UUID().uuidString.lowercased()
        let now = now().timeIntervalSince1970
        let repositoryName = URL(fileURLWithPath: repositoryPath).lastPathComponent

        if existingID == nil {
          try execute(
            database,
            sql: """
              INSERT INTO work_items (
                id, session_id, harness, repository_path, repository_name, theme, branch, summary,
                worktree_path, pr_url, pr_state, check_status, status,
                created_at, updated_at, heartbeat_at, harness_activity_at, closed_at
              ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?, NULL, NULL)
              """,
            values: [
              id, sessionID, harness, repositoryPath, repositoryName, normalizedTheme ?? "Unsorted", branch, summary,
              worktreePath.flatMap { $0.isEmpty ? nil : $0 }, pullRequestURL.flatMap { $0.isEmpty ? nil : $0 },
              pullRequestURL == "" ? nil : registration.pullRequestState?.rawValue, (registration.checkStatus ?? .unknown).rawValue, now,
              now, now,
            ])
        } else {
          let replacesWorktree = worktreePath == nil ? 0 : 1
          let replacesPullRequestURL = pullRequestURL == nil ? 0 : 1
          let clearsPullRequestState = pullRequestURL == "" ? 1 : 0
          let changesPresentPullRequestURL = pullRequestURL != nil && pullRequestURL != "" ? 1 : 0
          try execute(
            database,
            sql: """
              UPDATE work_items SET harness = ?, repository_name = ?, theme = COALESCE(?, theme), summary = ?,
                worktree_path = CASE WHEN ? = 0 THEN worktree_path ELSE NULLIF(?, '') END,
                pr_url = CASE WHEN ? = 0 THEN pr_url ELSE NULLIF(?, '') END,
                pr_state = CASE WHEN ? = 1 THEN NULL WHEN ? = 1 AND pr_url IS NOT ? AND ? IS NULL THEN NULL ELSE COALESCE(?, pr_state) END,
                check_status = COALESCE(?, CASE WHEN ? = 1 AND pr_url IS NOT NULLIF(?, '') THEN 'unknown' ELSE check_status END),
                status = 'active',
                updated_at = ?, heartbeat_at = ?, closed_at = NULL
              WHERE id = ?
              """,
            values: [
              harness, repositoryName, normalizedTheme, summary, replacesWorktree, worktreePath, replacesPullRequestURL, pullRequestURL,
              clearsPullRequestState, changesPresentPullRequestURL, pullRequestURL, registration.pullRequestState?.rawValue,
              registration.pullRequestState?.rawValue, registration.checkStatus?.rawValue, replacesPullRequestURL, pullRequestURL, now, now,
              id,
            ])
        }
        if let title = registration.sessionTitle {
          _ = try setSessionTitle(title, sessionID: sessionID, harness: harness, database: database)
        }
        guard let item = try fetch(database, id: id) else { throw LogbookError.database("Registered work could not be read back") }
        return item
      }
    }
    if item.harness == "codex", item.sessionTitle == nil {
      item.sessionTitle = SessionTitles.codex(in: codexTitleDirectory, matching: [item.sessionID])[item.sessionID]
    }
    return item
  }

  public func list(statuses: Set<WorkStatus>? = nil, sessionID: String? = nil) throws -> [WorkItem] {
    return try withDatabase { database in
      let items = try fetchAll(database)
      return items.filter { item in
        (statuses == nil || statuses!.contains(item.status))
          && (sessionID.map { ActivityReconciler.sameIdentity(item.sessionID, as: $0) } ?? true)
      }
    }
  }

  public func repositoryPathForLookup(_ rawPath: String) throws -> String {
    try withDatabase { database in try pathForIdentity(rawPath, database: database) }
  }

  public func item(id: String) throws -> WorkItem {
    try withDatabase { database in
      guard let item = try fetch(database, id: id) else { throw LogbookError.notFound("No logbook entry found for \(id)") }
      return item
    }
  }

  /// Grants one folder outside any configuration. Only tests use it; the app and the server go through `apply`.
  @discardableResult func grantWorkspace(path: String) throws -> WorkspaceRoot {
    try withDatabase { database in try withImmediateTransaction(database) { try grantWorkspace(database, path: path) } }
  }

  /// Resolves the folder once and grants what it resolves to. Later changes to a link in the path do not move the grant.
  private func grantWorkspace(_ database: OpaquePointer, path: String) throws -> WorkspaceRoot {
    let expandedPath = NSString(string: path).expandingTildeInPath
    let lexicalPath = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
    let canonicalPath = URL(fileURLWithPath: expandedPath).standardizedFileURL.resolvingSymlinksInPath().path
    guard canonicalPath != "/" else { throw LogbookError.invalid("The filesystem root cannot be used as a workspace") }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: canonicalPath, isDirectory: &isDirectory), isDirectory.boolValue else {
      throw LogbookError.invalid("Workspace must be an existing directory")
    }
    if let existing = try fetchWorkspace(database, path: canonicalPath) {
      if existing.isUngranted { try execute(database, sql: "DELETE FROM workspace_aliases WHERE workspace_id = ?", values: [existing.id]) }
      if let prior = try fetchWorkspace(database, path: lexicalPath), prior.isUngranted, prior.id != existing.id {
        try execute(
          database,
          sql:
            "UPDATE workspaces SET sort_order = MIN(sort_order, (SELECT sort_order FROM workspaces WHERE id = ?)), added_at = MIN(added_at, ?) WHERE id = ?",
          values: [prior.id, prior.addedAt.timeIntervalSince1970, existing.id])
        try execute(database, sql: "DELETE FROM workspaces WHERE id = ?", values: [prior.id])
      }
      try execute(
        database, sql: "UPDATE workspaces SET requires_reselection = 0, last_scanned_at = NULL WHERE id = ? AND requires_reselection = 1",
        values: [existing.id])
      try recordWorkspaceAlias(database, lexicalPath: lexicalPath, workspace: existing)
      var workspace = try fetchWorkspace(database, path: canonicalPath) ?? existing
      workspace.isUngranted = false
      workspace.aliases = try workspaceAliases(database, id: existing.id)
      try canonicalizeStoredClaims(database)
      return workspace
    }
    if let prior = try fetchWorkspace(database, path: lexicalPath), prior.isUngranted {
      try execute(database, sql: "DELETE FROM workspace_aliases WHERE workspace_id = ?", values: [prior.id])
      try execute(
        database, sql: "UPDATE workspaces SET path = ?, requires_reselection = 0, last_scanned_at = NULL WHERE id = ?",
        values: [canonicalPath, prior.id])
      var workspace = WorkspaceRoot(id: prior.id, path: canonicalPath, name: prior.name, addedAt: prior.addedAt)
      try recordWorkspaceAlias(database, lexicalPath: lexicalPath, workspace: workspace)
      workspace.aliases = try workspaceAliases(database, id: prior.id)
      try canonicalizeStoredClaims(database)
      return workspace
    }
    let workspace = WorkspaceRoot(
      id: UUID().uuidString.lowercased(), path: canonicalPath, name: URL(fileURLWithPath: canonicalPath).lastPathComponent, addedAt: now())
    let sortOrder = Int(try scalarString(database, sql: "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM workspaces", values: []) ?? "0") ?? 0
    try execute(
      database, sql: "INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, sort_order) VALUES (?, ?, ?, ?, NULL, ?)",
      values: [workspace.id, workspace.path, workspace.name, workspace.addedAt.timeIntervalSince1970, sortOrder])
    try recordWorkspaceAlias(database, lexicalPath: lexicalPath, workspace: workspace)
    var storedWorkspace = workspace
    storedWorkspace.aliases = try workspaceAliases(database, id: workspace.id)
    try canonicalizeStoredClaims(database)
    return storedWorkspace
  }

  /// Makes the stored workspaces match the configuration in one transaction. A folder that was already granted keeps its identity and its grant.
  /// One that isn’t on this Mac is kept without a grant, so it is shown but never read, and is granted by a later call once it is there.
  public func apply(_ configuration: LogbookConfiguration) throws { try apply(configuration, budget: nil) }

  /// Throws what `apply` would, and leaves everything as it was. A file is checked with this before it is saved, so that one rule judges
  /// a save and a load. Only the store can tell whether two roots lead to one folder through a link, because it keeps the folder it granted when
  /// the link is pointed elsewhere. `LogbookConfiguration.init(text:)` and `usesFolder` compare roots without following links.
  func checkApplying(_ configuration: LogbookConfiguration) throws {
    struct Undo: Error {}
    do { try apply(configuration, budget: nil) { throw Undo() } } catch is Undo {}
  }

  func apply(_ configuration: LogbookConfiguration, budget: ObservationBudget?, beforeCommit: () throws -> Void = {}) throws {
    try withDatabase(budget: budget) { database in
      let unchanged = try withTransaction(database, begin: "BEGIN") { Self.matches(configuration, stored: try fetchWorkspaces(database)) }
      guard !unchanged else { return }
      try withImmediateTransaction(database) {
        var kept: Set<String> = []
        for (order, workspace) in configuration.workspaces.enumerated() {
          let root = LogbookConfiguration.expandedPath(workspace.root)
          let granted = try fetchWorkspaces(database).first { !$0.isUngranted && Self.hasRoot($0, root) }
          let stored = try granted ?? grantIfPresent(database, root: root, name: workspace.name)
          guard kept.insert(stored.id).inserted else { throw ConfigurationError.sameFolder(workspace.name) }
          try execute(
            database, sql: "UPDATE workspaces SET name = ?, sort_order = ? WHERE id = ?", values: [workspace.name, order, stored.id])
          try execute(database, sql: "DELETE FROM workspace_repositories WHERE workspace_id = ?", values: [stored.id])
          for (position, repository) in workspace.repositories.enumerated() {
            try execute(
              database, sql: "INSERT INTO workspace_repositories (workspace_id, path, sort_order) VALUES (?, ?, ?)",
              values: [stored.id, stored.path + "/" + repository.name, position])
          }
        }
        for workspace in try fetchWorkspaces(database) where !kept.contains(workspace.id) {
          try execute(database, sql: "DELETE FROM workspaces WHERE id = ?", values: [workspace.id])
        }
        try beforeCommit()
      }
    }
  }

  private static func hasRoot(_ workspace: WorkspaceRoot, _ root: String) -> Bool {
    ([workspace.path] + workspace.aliases).contains { $0.utf8.elementsEqual(root.utf8) }
  }

  private static func isFolder(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  private static func matches(_ configuration: LogbookConfiguration, stored: [WorkspaceRoot]) -> Bool {
    guard stored.count == configuration.workspaces.count else { return false }
    return zip(stored, configuration.workspaces).allSatisfy { workspace, configured in
      let root = LogbookConfiguration.expandedPath(configured.root)
      return workspace.name == configured.name && hasRoot(workspace, root)
        && workspace.repositories == configured.repositories.map { workspace.path + "/" + $0.name }
        && !(workspace.isUngranted && isFolder(root))
    }
  }

  private func grantIfPresent(_ database: OpaquePointer, root: String, name: String) throws -> WorkspaceRoot {
    if Self.isFolder(root) { return try grantWorkspace(database, path: root) }
    if let waiting = try fetchWorkspaces(database).first(where: { Self.hasRoot($0, root) }) { return waiting }
    let workspace = WorkspaceRoot(id: UUID().uuidString.lowercased(), path: root, name: name, addedAt: now(), isUngranted: true)
    try execute(
      database,
      sql: "INSERT INTO workspaces (id, path, name, added_at, last_scanned_at, requires_reselection) VALUES (?, ?, ?, ?, NULL, 1)",
      values: [workspace.id, workspace.path, workspace.name, workspace.addedAt.timeIntervalSince1970])
    return workspace
  }

  public func listWorkspaces() throws -> [WorkspaceRoot] { try listWorkspaces(budget: nil) }

  func listWorkspaces(budget: ObservationBudget?) throws -> [WorkspaceRoot] {
    try withDatabase(budget: budget) { database in try fetchWorkspaces(database) }
  }

  public func snapshot(repositoryPath: String? = nil) throws -> (
    items: [WorkItem], workspaces: [WorkspaceRoot], repositoryPath: String?, archivedThemes: Set<String>
  ) {
    let result = try withDatabase { database in
      try withTransaction(database, begin: "BEGIN") {
        let workspaces = try fetchWorkspaces(database)
        try testHooks.snapshotRootsRead?()
        let lookupPath = try repositoryPath.map { try pathForIdentity($0, database: database) }
        return (try fetchAll(database), workspaces, lookupPath, try fetchArchivedThemes(database))
      }
    }
    return (applyingSessionTitles(result.0), result.1, result.2, result.3)
  }

  public func setThemeArchived(_ theme: String, archived: Bool) throws {
    guard !theme.isEmpty, !theme.utf8.contains(0) else { throw LogbookError.invalid("Expected a theme name") }
    let name = theme.precomposedStringWithCanonicalMapping
    try withDatabase { database in
      try withImmediateTransaction(database) {
        try Task.checkCancellation()
        if archived {
          try execute(database, sql: "INSERT OR IGNORE INTO archived_themes(name) VALUES (?)", values: [name])
        } else {
          try execute(database, sql: "DELETE FROM archived_themes WHERE name = ?", values: [name])
        }
        try Task.checkCancellation()
      }
    }
  }

  private func fetchArchivedThemes(_ database: OpaquePointer) throws -> Set<String> {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT name FROM archived_themes", -1, &statement, nil) == SQLITE_OK, let statement else {
      throw databaseError(database)
    }
    defer { sqlite3_finalize(statement) }
    var themes: Set<String> = []
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return themes }
      guard result == SQLITE_ROW, let theme = string(statement, column: 0) else { throw databaseError(database) }
      themes.insert(theme)
    }
  }

  private func fetchWorkspaces(_ database: OpaquePointer) throws -> [WorkspaceRoot] {
    var statement: OpaquePointer?
    let sql = "SELECT id, path, name, added_at, last_scanned_at, requires_reselection FROM workspaces ORDER BY sort_order, added_at"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    var workspaces: [WorkspaceRoot] = []
    while true {
      let result = readStep(statement, database: database, kind: .workspaces)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      var workspace = decodeWorkspace(statement)
      workspace.aliases = try workspaceAliases(database, id: workspace.id)
      workspace.repositories = try workspaceRepositories(database, id: workspace.id)
      workspaces.append(workspace)
    }
    return workspaces
  }

  public func markWorkspaceScanned(id: String, at date: Date? = nil) throws { try markWorkspacesScanned(ids: [id], at: date ?? now()) }

  public func markWorkspacesScanned(ids: [String], at date: Date) throws {
    try Task.checkCancellation()
    try withDatabase { database in
      try Task.checkCancellation()
      try withImmediateTransaction(database) {
        for id in ids {
          try Task.checkCancellation()
          try execute(database, sql: "UPDATE workspaces SET last_scanned_at = ? WHERE id = ?", values: [date.timeIntervalSince1970, id])
        }
        try Task.checkCancellation()
      }
    }
  }

  @discardableResult public func update(
    id: String, status: WorkStatus? = nil, summary: String? = nil, theme: String? = nil, sessionTitle: String? = nil,
    pullRequestURL: String? = nil, pullRequestState: PullRequestState? = nil, checkStatus: CheckStatus? = nil,
    heartbeatPolicy: HeartbeatPolicy = .refresh
  ) throws -> WorkItem {
    let normalizedPullRequestURL = pullRequestURL?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard normalizedPullRequestURL != "" || pullRequestState == nil else {
      throw LogbookError.invalid("pullRequestState cannot be set while clearing pullRequestUrl")
    }
    return try withDatabase { database in
      try withImmediateTransaction(database) {
        guard var current = try fetch(database, id: id) else { throw LogbookError.notFound("No logbook entry found for \(id)") }
        mutationReadHook?()
        if let sessionTitle {
          current.sessionTitle = try setSessionTitle(
            sessionTitle, sessionID: current.sessionID, harness: current.harness, database: database)
        }
        if let status { current.status = status }
        if let summary {
          let value = summary.trimmingCharacters(in: .whitespacesAndNewlines)
          if !value.isEmpty { current.summary = value }
        }
        if let theme {
          let value = theme.trimmingCharacters(in: .whitespacesAndNewlines)
          if !value.isEmpty { current.theme = value }
        }
        if let normalizedPullRequestURL {
          let previousPullRequestURL = current.pullRequestURL
          current.pullRequestURL = normalizedPullRequestURL.isEmpty ? nil : normalizedPullRequestURL
          if normalizedPullRequestURL.isEmpty || previousPullRequestURL != current.pullRequestURL { current.pullRequestState = nil }
          if previousPullRequestURL != current.pullRequestURL, checkStatus == nil { current.checkStatus = .unknown }
        }
        if let pullRequestState {
          guard current.pullRequestURL?.isEmpty == false else { throw LogbookError.invalid("pullRequestState requires a pullRequestUrl") }
          current.pullRequestState = pullRequestState
        }
        if let checkStatus { current.checkStatus = checkStatus }
        let now = now()
        current.updatedAt = now
        if heartbeatPolicy == .refresh { current.heartbeatAt = now }
        current.closedAt = current.status.isOpen ? nil : now
        try persist(database, item: current)
        return current
      }
    }
  }

  /// Compares the rows and the scan basis under the same write lock as the selected completions.
  package func completeReviewedClaims(_ reviewed: [ReviewedClaim], workspaces: [WorkspaceRoot]) throws -> Set<String> {
    try withDatabase { database in
      try withImmediateTransaction(database) {
        guard ScanBasis(try fetchWorkspaces(database)) == ScanBasis(workspaces) else {
          throw LogbookError.invalid("Workspaces changed. Check the claims again.")
        }
        let archived = try fetchArchivedThemes(database)
        var completed = Set<String>()
        let date = now()
        for review in reviewed {
          try Task.checkCancellation()
          guard var current = try fetch(database, id: review.id), current.status.isOpen, !archived.contains(current.theme),
            current.matchesReviewedClaim(review.item)
          else { continue }
          current.status = .completed
          current.pullRequestState = .merged
          current.updatedAt = date
          current.closedAt = date
          try persist(database, item: current)
          completed.insert(current.id)
        }
        return completed
      }
    }
  }

  @discardableResult public func heartbeat(id: String) throws -> WorkItem {
    try withDatabase { database in
      try withImmediateTransaction(database) {
        guard var current = try fetch(database, id: id) else { throw LogbookError.notFound("No logbook entry found for \(id)") }
        mutationReadHook?()
        let now = now()
        current.heartbeatAt = now
        current.updatedAt = now
        try persist(database, item: current)
        return current
      }
    }
  }

  /// A hook passes the configuration to load here instead of loading it first, so that one deadline covers every wait. When the file can’t be
  /// loaded, the workspaces loaded before stay in use.
  @discardableResult public func observeActivity(
    sessionID: String, harness: String, workingDirectory: String, fallbackSessionID: String? = nil,
    loading configuration: ConfigurationStore? = nil
  ) throws -> [WorkItem] {
    let sessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
    let harness = harness.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawWorkingDirectory = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionID.isEmpty else { throw LogbookError.invalid("sessionId is required") }
    guard !harness.isEmpty else { throw LogbookError.invalid("harness is required") }
    guard !rawWorkingDirectory.isEmpty else { throw LogbookError.invalid("workingDirectory is required") }
    let budget = ObservationBudget(
      timeSource: observationOptions.timeSource, busyHandlerEntered: observationOptions.busyHandlerEntered,
      busyWait: observationOptions.busyWait)
    // Not reported from here: the app and `list_work` say what is wrong with the file, and the next database call throws when time has run out.
    _ = try? configuration?.synchronize(self, budget: budget)
    let authorization = try withDatabase(budget: budget) { database in try resolveStoredPath(rawWorkingDirectory, database: database) }
    guard let workspaceRoot = authorization.authorizedRoot else { return [] }
    let checkout =
      try observationOptions.checkout?(authorization.path, workspaceRoot, budget)
      ?? observationOptions.checkoutDiscovery.checkout(at: authorization.path, inside: workspaceRoot, budget: budget)
    try budget.check()
    guard let checkout else { return [] }
    try activityCheckoutHook?()
    return try withDatabase(budget: budget) { database in
      try withImmediateTransaction(database) {
        let currentAuthorization = try resolveStoredPath(rawWorkingDirectory, database: database)
        guard currentAuthorization.authorizedRoot.map(macOSRootAlias) == macOSRootAlias(workspaceRoot),
          currentAuthorization.path == authorization.path
        else { return [] }
        let openItems = try fetchAll(database).filter {
          $0.hasEligiblePaths && $0.status.isOpen
            && ActivityReconciler.canonicalHarness($0.harness) == ActivityReconciler.canonicalHarness(harness)
        }
        let pathMatches = try openItems.filter { item in
          guard ActivityReconciler.sameIdentity(item.branch, as: checkout.branch) else { return false }
          let path = item.worktreePath ?? item.repositoryPath
          let resolved = try resolveStoredPath(path, database: database)
          return resolved.authorizedRoot != nil && macOSRootAlias(resolved.path) == macOSRootAlias(checkout.path)
        }
        let ownedMatches = pathMatches.filter { ActivityReconciler.sameIdentity($0.sessionID, as: sessionID) }
        let matches: [WorkItem]
        if ownedMatches.count == 1 {
          matches = ownedMatches
        } else if !openItems.contains(where: { ActivityReconciler.sameIdentity($0.sessionID, as: sessionID) }), pathMatches.count == 1,
          fallbackSessionID.map({ ActivityReconciler.sameIdentity(pathMatches[0].sessionID, as: $0) }) == true
        {
          matches = pathMatches
        } else {
          matches = []
        }
        let timestamp = now()

        for var item in matches {
          if !ActivityReconciler.sameIdentity(item.sessionID, as: sessionID) {
            try execute(
              database,
              sql:
                "INSERT OR IGNORE INTO session_titles (harness, session_id, title) SELECT harness, ?, title FROM session_titles WHERE harness = ? AND session_id = ?",
              values: [sessionID, item.harness, item.sessionID])
            item.sessionID = sessionID
          }
          if item.harnessActivityAt == nil || timestamp.timeIntervalSince(item.harnessActivityAt!) >= 30 {
            item.harnessActivityAt = timestamp
          }
          try persist(database, item: item)
        }
        let refreshed = try matches.compactMap { try fetch(database, id: $0.id) }
        return refreshed
      }
    }
  }

  @discardableResult public func handoff(id: String, toSessionID: String, harness: String) throws -> WorkItem {
    let nextSession = toSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
    let nextHarness = harness.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !nextSession.isEmpty, !nextHarness.isEmpty else { throw LogbookError.invalid("toSessionId and harness are required") }
    return try withDatabase { database in
      try withImmediateTransaction(database) {
        guard var current = try fetch(database, id: id) else { throw LogbookError.notFound("No logbook entry found for \(id)") }
        mutationReadHook?()
        current.sessionTitle = try scalarString(
          database, sql: "SELECT title FROM session_titles WHERE harness = ? AND session_id = ?", values: [nextHarness, nextSession])
        current.sessionID = nextSession
        current.harness = nextHarness
        current.status = .active
        current.updatedAt = now()
        current.heartbeatAt = current.updatedAt
        current.closedAt = nil
        try persist(database, item: current)
        return current
      }
    }
  }

  func withImmediateTransaction<T>(_ database: OpaquePointer, body: () throws -> T) throws -> T {
    try withTransaction(database, begin: "BEGIN IMMEDIATE", body: body)
  }

  func withTransaction<T>(_ database: OpaquePointer, begin: String, body: () throws -> T) throws -> T {
    try executeRaw(database, sql: begin)
    do {
      let value = try body()
      try executeRaw(database, sql: "COMMIT")
      return value
    } catch {
      try? executeRaw(database, sql: "ROLLBACK")
      throw error
    }
  }

  func withDatabase<T>(budget: ObservationBudget? = nil, _ body: (_ database: OpaquePointer) throws -> T) throws -> T {
    try budget?.check()
    try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (testHooks.sharedCache ? SQLITE_OPEN_SHAREDCACHE : 0)
    guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let database = handle else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
      if let handle { sqlite3_close(handle) }
      throw LogbookError.database("Could not open logbook: \(message)")
    }
    connectionBudgets.set(budget, for: database)
    defer {
      sqlite3_busy_handler(database, nil, nil)
      sqlite3_progress_handler(database, 0, nil, nil)
      testHooks.connectionCleanup?(database, .handlersRemoved, connectionBudgets.count)
      connectionBudgets.set(nil, for: database)
      testHooks.connectionCleanup?(database, .budgetRemoved, connectionBudgets.count)
      sqlite3_close(database)
    }
    if let budget {
      let context = Unmanaged.passUnretained(budget).toOpaque()
      sqlite3_busy_handler(database, sqliteObservationBusyHandler, context)
      sqlite3_progress_handler(database, 1_000, sqliteObservationProgressHandler, context)
    } else {
      sqlite3_busy_timeout(database, busyTimeoutMilliseconds)
    }
    do {
      try executeRaw(database, sql: "PRAGMA journal_mode = WAL")
      try executeRaw(database, sql: "PRAGMA foreign_keys = ON")
      try migrate(database)
      try budget?.check()
      testHooks.connectionPrepared?(database)
      let value = try body(database)
      try budget?.check()
      return value
    } catch {
      try budget?.check()
      throw error
    }
  }

  private func migrate(_ database: OpaquePointer) throws {
    try executeRaw(
      database,
      sql:
        "CREATE TABLE IF NOT EXISTS session_titles (harness TEXT NOT NULL, session_id TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(harness, session_id))"
    )
    try migrateMailbox(database)
    try migrateReviews(database)
    try executeRaw(database, sql: "CREATE TABLE IF NOT EXISTS archived_themes (name TEXT PRIMARY KEY)")
    try executeRaw(
      database,
      sql: """
        CREATE TABLE IF NOT EXISTS work_items (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          harness TEXT NOT NULL,
          repository_path TEXT NOT NULL,
          repository_name TEXT NOT NULL,
          theme TEXT NOT NULL DEFAULT 'Unsorted',
          branch TEXT NOT NULL,
          summary TEXT NOT NULL,
          worktree_path TEXT,
          pr_url TEXT,
          pr_state TEXT,
          check_status TEXT NOT NULL DEFAULT 'unknown',
          status TEXT NOT NULL,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          heartbeat_at REAL NOT NULL,
          harness_activity_at REAL,
          closed_at REAL
        )
        """)
    try addColumnIfMissing(
      database, table: "work_items", column: "theme", statement: "ALTER TABLE work_items ADD COLUMN theme TEXT NOT NULL DEFAULT 'Unsorted'")
    try addColumnIfMissing(database, table: "work_items", column: "pr_state", statement: "ALTER TABLE work_items ADD COLUMN pr_state TEXT")
    try addColumnIfMissing(
      database, table: "work_items", column: "check_status",
      statement: "ALTER TABLE work_items ADD COLUMN check_status TEXT NOT NULL DEFAULT 'unknown'")
    try addColumnIfMissing(
      database, table: "work_items", column: "harness_activity_at", statement: "ALTER TABLE work_items ADD COLUMN harness_activity_at REAL")
    try executeRaw(database, sql: "CREATE INDEX IF NOT EXISTS idx_work_status_updated ON work_items(status, updated_at DESC)")
    try executeRaw(
      database,
      sql: """
        CREATE TABLE IF NOT EXISTS workspaces (
          id TEXT PRIMARY KEY,
          path TEXT NOT NULL UNIQUE,
          name TEXT NOT NULL,
          added_at REAL NOT NULL,
          last_scanned_at REAL,
          sort_order INTEGER NOT NULL DEFAULT 0
        )
        """)
    try addColumnIfMissing(
      database, table: "workspaces", column: "sort_order",
      statement: "ALTER TABLE workspaces ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0")
    try addColumnIfMissing(
      database, table: "workspaces", column: "requires_reselection",
      statement: "ALTER TABLE workspaces ADD COLUMN requires_reselection INTEGER NOT NULL DEFAULT 0")
    try executeRaw(
      database,
      sql:
        "CREATE TABLE IF NOT EXISTS workspace_aliases (path TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE)"
    )
    try executeRaw(
      database,
      sql:
        "CREATE TABLE IF NOT EXISTS workspace_repositories (workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE, path TEXT NOT NULL, sort_order INTEGER NOT NULL, PRIMARY KEY (workspace_id, path))"
    )
    if try schemaVersion(database) < 2 {
      try withImmediateTransaction(database) {
        let currentVersion = try schemaVersion(database)
        if currentVersion < 2 {
          try executeRaw(database, sql: "DROP INDEX IF EXISTS idx_work_identity")
          if currentVersion < 1 { try canonicalizeStoredWorkspaces(database) }
          try canonicalizeStoredClaims(database)
          try createClaimIdentityIndex(database)
          try executeRaw(database, sql: "PRAGMA user_version = 2")
        }
      }
    }
    try createClaimIdentityIndex(database)
  }

  private func createClaimIdentityIndex(_ database: OpaquePointer) throws {
    try executeRaw(
      database,
      sql:
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_work_identity ON work_items(session_id, repository_path, branch) WHERE \(Self.claimIdentityPredicate)"
    )
  }

  private func addColumnIfMissing(_ database: OpaquePointer, table: String, column: String, statement: String) throws {
    guard try !hasColumn(database, table: table, column: column) else { return }
    testHooks.columnMissing?(table, column)
    try withImmediateTransaction(database) {
      guard try !hasColumn(database, table: table, column: column) else { return }
      testHooks.columnAdding?(table, column)
      try executeRaw(database, sql: statement)
    }
  }

  private func schemaVersion(_ database: OpaquePointer) throws -> Int {
    Int(try scalarString(database, sql: "PRAGMA user_version", values: []) ?? "0") ?? 0
  }

  struct StoredIdentity: Hashable {
    let sessionID: String
    let repositoryPath: String
    let branch: String

    // SQLite identity columns use binary equality, not Swift String's canonical Unicode equality.
    static func == (left: StoredIdentity, right: StoredIdentity) -> Bool {
      ActivityReconciler.sameIdentity(left.sessionID, as: right.sessionID)
        && ActivityReconciler.sameIdentity(left.repositoryPath, as: right.repositoryPath)
        && ActivityReconciler.sameIdentity(left.branch, as: right.branch)
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(Data(sessionID.utf8))
      hasher.combine(Data(repositoryPath.utf8))
      hasher.combine(Data(branch.utf8))
    }
  }

  private func canonicalizeStoredClaims(_ database: OpaquePointer) throws {
    let items = try fetchAll(database, eligibleIdentitiesOnly: true)
    var itemGroups: [StoredIdentity: [WorkItem]] = [:]
    for item in items {
      let identity = StoredIdentity(
        sessionID: item.sessionID, repositoryPath: try pathForIdentity(item.repositoryPath, database: database), branch: item.branch)
      itemGroups[identity, default: []].append(item)
    }
    for (identity, group) in itemGroups {
      guard
        let survivor = group.max(by: { left, right in
          if left.updatedAt != right.updatedAt { return left.updatedAt < right.updatedAt }
          if left.createdAt != right.createdAt { return left.createdAt < right.createdAt }
          return left.id < right.id
        })
      else { continue }
      for duplicate in group where duplicate.id != survivor.id {
        try execute(database, sql: "DELETE FROM work_items WHERE id = ?", values: [duplicate.id])
      }
      let latestActivity = group.compactMap(\.harnessActivityAt).max()
      let latestHeartbeat = group.map(\.heartbeatAt).max()!
      try execute(
        database,
        sql: """
          UPDATE work_items SET repository_path = ?, repository_name = ?, worktree_path = ?,
            created_at = ?, heartbeat_at = ?, harness_activity_at = ? WHERE id = ?
          """,
        values: [
          identity.repositoryPath, NSString(string: identity.repositoryPath).lastPathComponent,
          try survivor.worktreePath.map { try pathForIdentity($0, database: database) },
          group.map(\.createdAt).min()!.timeIntervalSince1970, latestHeartbeat.timeIntervalSince1970, latestActivity?.timeIntervalSince1970,
          survivor.id,
        ])
    }
  }

  private func canonicalizeStoredWorkspaces(_ database: OpaquePointer) throws {
    var statement: OpaquePointer?
    let sql =
      "SELECT id, path, name, added_at, last_scanned_at, requires_reselection, sort_order FROM workspaces ORDER BY sort_order, added_at"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    var workspaceRows: [(workspace: WorkspaceRoot, order: Int32)] = []
    var inertWorkspaceIDs: [String] = []
    while true {
      let result = readStep(statement, database: database, kind: .workspaces)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      let workspace = decodeWorkspace(statement)
      if workspace.path.utf8.contains(0) {
        inertWorkspaceIDs.append(workspace.id)
      } else {
        workspaceRows.append((workspace, sqlite3_column_int(statement, 6)))
      }
    }
    for id in inertWorkspaceIDs { try execute(database, sql: "UPDATE workspaces SET requires_reselection = 1 WHERE id = ?", values: [id]) }
    var initialStability: [String: Bool] = [:]
    let workspaceGroups = Dictionary(grouping: workspaceRows) { row in
      let stable = row.workspace.hasStablePath
      initialStability[row.workspace.id] = stable
      testHooks.workspaceMigrationIdentityWillChoose?(row.workspace, stable)
      // A filesystem redirect between stability checks must never choose another durable grant.
      let candidate = stable ? canonicalPath(row.workspace.path) : row.workspace.path
      let lexicalIdentity = macOSRootAlias(URL(fileURLWithPath: row.workspace.path).standardizedFileURL.path)
      let identity = stable && macOSRootAlias(candidate) == lexicalIdentity ? candidate : row.workspace.path
      testHooks.workspaceMigrationIdentityDidChoose?(row.workspace, identity)
      return identity
    }
    for (path, group) in workspaceGroups {
      guard
        let survivor = group.min(by: { left, right in
          if left.order != right.order { return left.order < right.order }
          if left.workspace.addedAt != right.workspace.addedAt { return left.workspace.addedAt < right.workspace.addedAt }
          return left.workspace.id < right.workspace.id
        })?.workspace
      else { continue }
      for duplicate in group where duplicate.workspace.id != survivor.id {
        try execute(
          database, sql: "UPDATE workspace_aliases SET workspace_id = ? WHERE workspace_id = ?",
          values: [survivor.id, duplicate.workspace.id])
        try execute(database, sql: "DELETE FROM workspaces WHERE id = ?", values: [duplicate.workspace.id])
      }
      let earliestAddedAt = group.map { $0.workspace.addedAt }.min()!
      try execute(
        database, sql: "UPDATE workspaces SET path = ?, name = ?, added_at = ?, last_scanned_at = ?, requires_reselection = ? WHERE id = ?",
        values: [
          path, survivor.name, earliestAddedAt.timeIntervalSince1970,
          group.compactMap { $0.workspace.lastScannedAt }.max()?.timeIntervalSince1970,
          group.allSatisfy { initialStability[$0.workspace.id] == true && $0.workspace.hasStablePath } ? 0 : 1, survivor.id,
        ])
      let canonicalWorkspace = WorkspaceRoot(
        id: survivor.id, path: path, name: survivor.name, addedAt: earliestAddedAt,
        lastScannedAt: group.compactMap { $0.workspace.lastScannedAt }.max())
      for entry in group { try recordWorkspaceAlias(database, lexicalPath: entry.workspace.path, workspace: canonicalWorkspace) }
    }
  }

  private func recordWorkspaceAlias(_ database: OpaquePointer, lexicalPath: String, workspace: WorkspaceRoot) throws {
    guard lexicalPath != workspace.path else { return }
    try execute(
      database, sql: "INSERT OR REPLACE INTO workspace_aliases (path, workspace_id) VALUES (?, ?)", values: [lexicalPath, workspace.id])
  }

  private func workspaceAliases(_ database: OpaquePointer, id: String) throws -> [String] {
    try workspacePaths(database, id: id, sql: "SELECT path FROM workspace_aliases WHERE workspace_id = ? ORDER BY path")
  }

  private func workspaceRepositories(_ database: OpaquePointer, id: String) throws -> [String] {
    try workspacePaths(database, id: id, sql: "SELECT path FROM workspace_repositories WHERE workspace_id = ? ORDER BY sort_order")
  }

  private func workspacePaths(_ database: OpaquePointer, id: String, sql: String) throws -> [String] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    try bind(id, at: 1, to: statement, database: database)
    var aliases: [String] = []
    while true {
      let result = readStep(statement, database: database, kind: .aliases)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      if let path = string(statement, column: 0) { aliases.append(path) }
    }
    return aliases
  }

  private func fetchWorkspace(_ database: OpaquePointer, path: String) throws -> WorkspaceRoot? {
    var statement: OpaquePointer?
    let sql = "SELECT id, path, name, added_at, last_scanned_at, requires_reselection FROM workspaces WHERE path = ? LIMIT 1"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    try bind(path, at: 1, to: statement, database: database)
    let result = readStep(statement, database: database, kind: .workspace)
    if result == SQLITE_ROW { return decodeWorkspace(statement) }
    guard result == SQLITE_DONE else { throw databaseError(database) }
    return nil
  }

  private func fetchAll(_ database: OpaquePointer, eligibleIdentitiesOnly: Bool = false) throws -> [WorkItem] {
    let sql = """
      SELECT id, session_id, harness, repository_path, repository_name, theme, branch, summary,
        worktree_path, pr_url, pr_state, check_status, status,
        created_at, updated_at, heartbeat_at, harness_activity_at, closed_at,
        (SELECT title FROM session_titles s WHERE s.harness = work_items.harness AND s.session_id = work_items.session_id)
      FROM work_items \(eligibleIdentitiesOnly ? "WHERE \(Self.claimIdentityPredicate)" : "") ORDER BY updated_at DESC
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    var items: [WorkItem] = []
    while true {
      let result = readStep(statement, database: database, kind: .items)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      items.append(decode(statement))
    }
    return items
  }

  func fetch(_ database: OpaquePointer, id: String) throws -> WorkItem? {
    let sql = """
      SELECT id, session_id, harness, repository_path, repository_name, theme, branch, summary,
        worktree_path, pr_url, pr_state, check_status, status,
        created_at, updated_at, heartbeat_at, harness_activity_at, closed_at,
        (SELECT title FROM session_titles s WHERE s.harness = work_items.harness AND s.session_id = work_items.session_id)
      FROM work_items WHERE id = ? LIMIT 1
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    try bind(id, at: 1, to: statement, database: database)
    let result = readStep(statement, database: database, kind: .item)
    if result == SQLITE_ROW { return decode(statement) }
    guard result == SQLITE_DONE else { throw databaseError(database) }
    return nil
  }

  private func persist(_ database: OpaquePointer, item: WorkItem) throws {
    try execute(
      database,
      sql: """
        UPDATE work_items SET session_id = ?, harness = ?, theme = ?, summary = ?, pr_url = ?,
          pr_state = ?, check_status = ?, status = ?, updated_at = ?, heartbeat_at = ?,
          harness_activity_at = ?, closed_at = ? WHERE id = ?
        """,
      values: [
        item.sessionID, item.harness, item.theme, item.summary, item.pullRequestURL, item.pullRequestState?.rawValue,
        item.checkStatus.rawValue, item.status.rawValue, item.updatedAt.timeIntervalSince1970, item.heartbeatAt.timeIntervalSince1970,
        item.harnessActivityAt?.timeIntervalSince1970, item.closedAt?.timeIntervalSince1970, item.id,
      ])
  }

  func execute(_ database: OpaquePointer, sql: String, values: [Any?]) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() { try bind(value, at: Int32(offset + 1), to: statement, database: database) }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError(database) }
  }

  func scalarString(_ database: OpaquePointer, sql: String, values: [Any?]) throws -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() { try bind(value, at: Int32(offset + 1), to: statement, database: database) }
    let result = readStep(statement, database: database, kind: .scalar)
    if result == SQLITE_ROW { return string(statement, column: 0) }
    guard result == SQLITE_DONE else { throw databaseError(database) }
    return nil
  }

  private func hasColumn(_ database: OpaquePointer, table: String, column: String) throws -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK, let statement else {
      throw databaseError(database)
    }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = readStep(statement, database: database, kind: .columns)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      if string(statement, column: 1) == column { return true }
    }
    return false
  }

  func executeRaw(_ database: OpaquePointer, sql: String) throws {
    for attempt in 0..<50 {
      try connectionBudgets.budget(for: database)?.check()
      var error: UnsafeMutablePointer<CChar>?
      testHooks.beforeRawExecution?(database, sql)
      let result = sqlite3_exec(database, sql, nil, nil, &error)
      if result == SQLITE_OK { return }
      let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
      sqlite3_free(error)
      if (result == SQLITE_BUSY || result == SQLITE_LOCKED), attempt < 49 {
        let delay = Int32(min(10 * (attempt + 1), 100))
        if let budget = connectionBudgets.budget(for: database) {
          let remaining = try budget.timeout(maximum: Double(delay) / 1_000)
          let milliseconds = Int32(max(0, remaining * 1_000))
          testHooks.rawRetry?(result, milliseconds)
          budget.busyWait(milliseconds)
        } else {
          testHooks.rawRetry?(result, delay)
          sqlite3_sleep(delay)
        }
        continue
      }
      throw LogbookError.database(message)
    }
  }

  private func readStep(_ statement: OpaquePointer, database: OpaquePointer, kind: LogbookStoreReadKind) -> Int32 {
    testHooks.beforeReadStep?(database, kind)
    return sqlite3_step(statement)
  }

  func bind(_ value: Any?, at index: Int32, to statement: OpaquePointer, database: OpaquePointer) throws {
    let result: Int32
    switch value {
    case nil: result = sqlite3_bind_null(statement, index)
    case let value as String:
      result = value.withCString {
        sqlite3_bind_text64(statement, index, $0, UInt64(value.utf8.count), sqliteTransient, UInt8(SQLITE_UTF8))
      }
    case let value as Double: result = sqlite3_bind_double(statement, index, value)
    case let value as Int: result = sqlite3_bind_int64(statement, index, sqlite3_int64(value))
    default:
      try bind(String(describing: value!), at: index, to: statement, database: database)
      return
    }
    guard result == SQLITE_OK else {
      let cause = NSError(
        domain: "Logbook.SQLite", code: Int(result), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
      throw contextualError(cause, operation: "Could not bind database value at parameter \(index)")
    }
  }

  private func decode(_ statement: OpaquePointer) -> WorkItem {
    let pullRequestState = string(statement, column: 10).flatMap(PullRequestState.init(rawValue:))
    let checkStatus = CheckStatus(rawValue: string(statement, column: 11) ?? "") ?? .unknown
    let status = WorkStatus(rawValue: string(statement, column: 12) ?? "") ?? .active
    let harnessActivityAt: Date? =
      sqlite3_column_type(statement, 16) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 16))
    let closedAt: Date? =
      sqlite3_column_type(statement, 17) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 17))

    return WorkItem(
      id: string(statement, column: 0) ?? "", sessionID: string(statement, column: 1) ?? "", sessionTitle: string(statement, column: 18),
      harness: string(statement, column: 2) ?? "unknown", theme: string(statement, column: 5) ?? "Unsorted",
      repositoryPath: string(statement, column: 3) ?? "", repositoryName: string(statement, column: 4) ?? "Repository",
      branch: string(statement, column: 6) ?? "", summary: string(statement, column: 7) ?? "", worktreePath: string(statement, column: 8),
      pullRequestURL: string(statement, column: 9), pullRequestState: pullRequestState, checkStatus: checkStatus, status: status,
      createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 13)),
      updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 14)),
      heartbeatAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 15)), harnessActivityAt: harnessActivityAt,
      closedAt: closedAt)
  }

  private func decodeWorkspace(_ statement: OpaquePointer) -> WorkspaceRoot {
    let lastScannedAt: Date? =
      sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
    return WorkspaceRoot(
      id: string(statement, column: 0) ?? "", path: string(statement, column: 1) ?? "", name: string(statement, column: 2) ?? "Workspace",
      addedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)), lastScannedAt: lastScannedAt,
      isUngranted: sqlite3_column_int(statement, 5) != 0)
  }

  private func string(_ statement: OpaquePointer, column: Int32) -> String? {
    guard let text = sqlite3_column_text(statement, column) else { return nil }
    return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
  }

  private func canonicalPath(_ value: String) -> String {
    let expanded = NSString(string: value).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
  }

  /// The folder that a path of a caller stands for. Only one in a workspace is looked at; any other stays as it is written.
  func pathForIdentity(_ rawPath: String, database: OpaquePointer) throws -> String {
    try resolveStoredPath(rawPath, database: database).path
  }

  private func resolveStoredPath(_ rawPath: String, database: OpaquePointer) throws -> WorkspacePathResolution {
    guard rawPath.utf8.first == 0x2F else { throw LogbookError.invalid("Path must be absolute") }
    guard !rawPath.utf8.contains(0) else { throw LogbookError.invalid("Path must not contain NUL") }
    let expanded = NSString(string: rawPath).expandingTildeInPath
    let lexicalPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT path, path FROM workspaces WHERE requires_reselection = 0 UNION ALL SELECT a.path, w.path FROM workspace_aliases a JOIN workspaces w ON w.id = a.workspace_id WHERE w.requires_reselection = 0",
        -1, &statement, nil) == SQLITE_OK, let statement
    else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    var grants: [WorkspacePathGrant] = []
    while true {
      let result = readStep(statement, database: database, kind: .authorization)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw databaseError(database) }
      if let path = string(statement, column: 0), let canonical = string(statement, column: 1) {
        grants.append(WorkspacePathGrant(lexicalPath: path, canonicalRoot: canonical))
      }
    }
    return workspacePathResolution(lexicalPath, grants: grants)
  }

  func databaseError(_ database: OpaquePointer) -> LogbookError { .database(String(cString: sqlite3_errmsg(database))) }
}
