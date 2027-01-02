import CSQLite
import Foundation

/// A branch of a repository, which is what a review is about.
public struct ReviewSubject: Codable, Hashable, Sendable {
  /// The folder of the repository, whichever checkout the branch is in.
  public let repositoryPath: String
  public let branch: String

  public init(repositoryPath: String, branch: String) {
    self.repositoryPath = repositoryPath
    self.branch = branch
  }

  /// Git tells two spellings of a letter apart.
  public static func == (left: Self, right: Self) -> Bool {
    left.repositoryPath.utf8.elementsEqual(right.repositoryPath.utf8) && left.branch.utf8.elementsEqual(right.branch.utf8)
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(Data(repositoryPath.utf8))
    hasher.combine(Data(branch.utf8))
  }
}

/// What the user says about one line that a branch changes.
public struct ReviewComment: Codable, Equatable, Identifiable, Sendable {
  public struct Position: Codable, Hashable, Sendable {
    public let path: String
    /// The line is one that the branch removes, and `line` counts in the file as it was.
    public let isRemoved: Bool
    public let line: Int
    /// What the line says. It is found again by this when lines were added above it.
    public let code: String

    public init(path: String, isRemoved: Bool = false, line: Int, code: String) {
      self.path = path
      self.isRemoved = isRemoved
      self.line = line
      self.code = code
    }
  }

  /// What an agent made of it.
  public struct Answer: Codable, Equatable, Sendable {
    public let harness: String
    public let text: String?
    /// The commit in which it did what the comment asks for.
    public let commit: String?
    public let isSolved: Bool
    public let answeredAt: Date
  }

  public let id: String
  public let subject: ReviewSubject
  public let position: Position
  public fileprivate(set) var text: String
  public let createdAt: Date
  /// Nil while only the user can see it.
  public fileprivate(set) var sentAt: Date?
  /// The claim of the session it was sent to.
  public fileprivate(set) var workID: String?
  public fileprivate(set) var answer: Answer?

  public var isSolved: Bool { answer?.isSolved ?? false }
}

/// An agent would like the user to look at what it did.
public struct ReviewRequest: Codable, Equatable, Sendable {
  public let workID: String
  /// What to look at, in the agent’s words.
  public let note: String?
  public let requestedAt: Date
  /// When the user was done with it.
  public fileprivate(set) var reviewedAt: Date?

  public var isOpen: Bool { reviewedAt == nil }
}

/// A file the user has looked at. Once it changes, it is another one.
public struct ViewedFile: Codable, Hashable, Sendable {
  public let subject: ReviewSubject
  public let path: String
  /// What the branch changes in it, as `Comparison.contents` names it.
  public let contents: String

  public init(subject: ReviewSubject, path: String, contents: String) {
    self.subject = subject
    self.path = path
    self.contents = contents
  }
}

/// Everything that is kept about reviews.
public struct ReviewSnapshot: Equatable, Sendable {
  /// In the order they were written.
  public var comments: [ReviewComment] = []
  /// In the order they were asked for. Asking again moves one to the end.
  public var requests: [ReviewRequest] = []
  public var viewed: Set<ViewedFile> = []

  public init() {}
}

/// What one session is told of the review of its work.
public struct WorkReview: Equatable, Sendable {
  public let work: WorkItem
  public let request: ReviewRequest?
  /// Those that were sent.
  public let comments: [ReviewComment]
}

extension LogbookStore {
  /// Counted from the last change.
  public static let reviewRetention: TimeInterval = 90 * 24 * 60 * 60
  public static let maximumCommentBytes = 4 * 1_024
  /// On one branch.
  static let maximumComments = 500

  func migrateReviews(_ database: OpaquePointer) throws {
    for table in [
      """
      review_comments (
        id TEXT PRIMARY KEY, repository TEXT NOT NULL, branch TEXT NOT NULL, work_id TEXT, touched_at REAL NOT NULL, payload TEXT NOT NULL
      )
      """, "review_requests (work_id TEXT PRIMARY KEY, touched_at REAL NOT NULL, payload TEXT NOT NULL)",
      """
      viewed_files (
        repository TEXT NOT NULL, branch TEXT NOT NULL, path TEXT NOT NULL, touched_at REAL NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY(repository, branch, path)
      )
      """, "check_runs (checkout TEXT PRIMARY KEY, touched_at REAL NOT NULL, payload TEXT NOT NULL)",
    ] { try executeRaw(database, sql: "CREATE TABLE IF NOT EXISTS " + table) }
  }

  private static let reviewTables = ["review_comments", "review_requests", "viewed_files", "check_runs"]
  private var oldestReview: TimeInterval { now().timeIntervalSince1970 - Self.reviewRetention }

  private func changeReviews<Value>(_ change: (_ database: OpaquePointer) throws -> Value) throws -> Value {
    try withDatabase { database in
      try withImmediateTransaction(database) {
        for table in Self.reviewTables { try execute(database, sql: "DELETE FROM \(table) WHERE touched_at <= ?", values: [oldestReview]) }
        return try change(database)
      }
    }
  }

  /// Writes only when something is old enough to be removed. The window reads every few seconds, and would keep the agents’ servers waiting.
  private func readReviews<Value>(_ read: (_ database: OpaquePointer) throws -> Value) throws -> Value {
    let oldest = oldestReview
    let hasOld = try withDatabase { database in
      try Self.reviewTables.contains { table in
        try scalarString(database, sql: "SELECT 1 FROM \(table) WHERE touched_at <= ? LIMIT 1", values: [oldest]) != nil
      }
    }
    return hasOld
      ? try changeReviews(read) : try withDatabase { database in try withTransaction(database, begin: "BEGIN") { try read(database) } }
  }

  public func reviews() throws -> ReviewSnapshot {
    try readReviews { database in
      var snapshot = ReviewSnapshot()
      snapshot.comments = try payloads(database, "SELECT payload FROM review_comments ORDER BY rowid")
      snapshot.requests = try payloads(database, "SELECT payload FROM review_requests ORDER BY rowid")
      snapshot.viewed = Set(try payloads(database, "SELECT payload FROM viewed_files"))
      return snapshot
    }
  }

  // MARK: What the user does

  @discardableResult public func addComment(_ text: String, at position: ReviewComment.Position, of subject: ReviewSubject) throws
    -> ReviewComment
  {
    let text = try validComment(text)
    return try changeReviews { database in
      let count = try scalarString(
        database, sql: "SELECT COUNT(*) FROM review_comments WHERE repository = ? AND branch = ?",
        values: [subject.repositoryPath, subject.branch])
      guard count.flatMap(Int.init) ?? 0 < Self.maximumComments else {
        throw LogbookError.invalid("This branch has too many comments. Delete some that are solved.")
      }
      let comment = ReviewComment(id: UUID().uuidString.lowercased(), subject: subject, position: position, text: text, createdAt: now())
      try save(comment, in: database)
      return comment
    }
  }

  public func changeComment(_ id: String, to text: String) throws {
    let text = try validComment(text)
    try changeReviews { database in
      var comment = try self.comment(id, in: database)
      guard comment.sentAt == nil else { throw LogbookError.invalid("This comment was sent already.") }
      comment.text = text
      try save(comment, in: database)
    }
  }

  /// The agent doesn’t see it any more when it was sent. What is in its inbox stays there.
  public func deleteComment(_ id: String) throws {
    try changeReviews { database in try execute(database, sql: "DELETE FROM review_comments WHERE id = ?", values: [id]) }
  }

  /// With no contents, the user hasn’t looked at it after all.
  public func setViewed(_ path: String, contents: String?, of subject: ReviewSubject) throws {
    try changeReviews { database in
      guard let contents else {
        return try execute(
          database, sql: "DELETE FROM viewed_files WHERE repository = ? AND branch = ? AND path = ?",
          values: [subject.repositoryPath, subject.branch, path])
      }
      try execute(
        database, sql: "INSERT OR REPLACE INTO viewed_files VALUES (?, ?, ?, ?, ?)",
        values: [
          subject.repositoryPath, subject.branch, path, now().timeIntervalSince1970,
          try payload(ViewedFile(subject: subject, path: path, contents: contents)),
        ])
    }
  }

  /// Gives a session the comments that weren’t sent yet, or tells it that there are none. That also answers its request.
  ///
  /// The session can read them with `review(ofWork:)` from then on. Returns the message in its inbox, which is nil when it has none.
  public func sendReview(of subject: ReviewSubject, toWork workID: String) throws -> SessionMessage? {
    try changeReviews { database in
      guard let work = try fetch(database, id: workID), work.status.isOpen else {
        throw LogbookError.notFound("The session no longer works on this.")
      }
      let all: [ReviewComment] = try payloads(
        database, "SELECT payload FROM review_comments WHERE repository = ? AND branch = ? ORDER BY rowid",
        [subject.repositoryPath, subject.branch])
      let drafts = all.filter { $0.sentAt == nil }.inReadingOrder
      let date = now()
      for var comment in drafts {
        (comment.sentAt, comment.workID) = (date, workID)
        try save(comment, in: database)
      }
      if var request = try request(ofWork: workID, in: database) {
        request.reviewedAt = date
        try save(request, in: database)
      }
      return try postFromUser(ReviewMessage.text(drafts, of: subject, for: workID), toWork: workID, in: database)
    }
  }

  // MARK: What an agent does

  @discardableResult public func requestReview(ofWork workID: String, note: String? = nil) throws -> ReviewRequest {
    let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let note, !note.isEmpty { _ = try validComment(note) }
    return try changeReviews { database in
      _ = try openWork(workID, in: database)
      let request = ReviewRequest(workID: workID, note: note?.isEmpty == false ? note : nil, requestedAt: now())
      try save(request, in: database)
      return request
    }
  }

  /// The comments that were sent to this claim, and those that an earlier one on the same branch got.
  public func review(ofWork workID: String) throws -> WorkReview {
    try readReviews { database in
      guard let work = try fetch(database, id: workID) else { throw LogbookError.notFound("No logbook entry found for \(workID)") }
      return WorkReview(work: work, request: try request(ofWork: workID, in: database), comments: try sentComments(to: work, in: database))
    }
  }

  /// Says what came of a comment. Another answer takes the place of the one before.
  @discardableResult public func answerComment(
    _ id: String, forWork workID: String, text: String? = nil, commit: String? = nil, isSolved: Bool
  ) throws -> ReviewComment {
    let text = try text.flatMap { $0.isEmpty ? nil : try validComment($0) }
    if let commit, !(7...64).contains(commit.utf8.count) || !commit.utf8.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) {
      throw LogbookError.invalid("commit must be the hash of a commit")
    }
    guard isSolved || text != nil else { throw LogbookError.invalid("An answer needs text, unless the comment is solved") }
    return try changeReviews { database in
      let work = try openWork(workID, in: database)
      guard var comment = try sentComments(to: work, in: database).first(where: { $0.id == id }) else {
        throw LogbookError.notFound("This work has no such comment")
      }
      comment.answer = .init(harness: work.harness, text: text, commit: commit, isSolved: isSolved, answeredAt: now())
      try save(comment, in: database)
      return comment
    }
  }

  // MARK: Checks

  /// Keeps how the checks of a checkout went last.
  public func save(_ run: CheckRun) throws {
    try changeReviews { database in
      try execute(
        database, sql: "INSERT OR REPLACE INTO check_runs VALUES (?, ?, ?)",
        values: [canonicalWorkspacePath(run.checkout), now().timeIntervalSince1970, try payload(run)])
    }
  }

  public func checkRun(in checkout: String) throws -> CheckRun? {
    try readReviews { database in
      try payloads(database, "SELECT payload FROM check_runs WHERE checkout = ?", [pathForIdentity(checkout, database: database)]).first
    }
  }

  // MARK: Rows

  private func validComment(_ text: String) throws -> String {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= Self.maximumCommentBytes, !text.utf8.contains(0) else {
      throw LogbookError.invalid("A comment needs some text, and has room for 4 KiB.")
    }
    return text
  }

  private func openWork(_ id: String, in database: OpaquePointer) throws -> WorkItem {
    guard let work = try fetch(database, id: id), work.status.isOpen else { throw LogbookError.notFound("An open work claim is required") }
    return work
  }

  private func comment(_ id: String, in database: OpaquePointer) throws -> ReviewComment {
    guard let comment: ReviewComment = try payloads(database, "SELECT payload FROM review_comments WHERE id = ?", [id]).first else {
      throw LogbookError.notFound("This comment no longer exists.")
    }
    return comment
  }

  private func request(ofWork id: String, in database: OpaquePointer) throws -> ReviewRequest? {
    try payloads(database, "SELECT payload FROM review_requests WHERE work_id = ?", [id]).first
  }

  private func sentComments(to work: WorkItem, in database: OpaquePointer) throws -> [ReviewComment] {
    // A review belongs to the main checkout, while a session can have claimed the worktree as its repository.
    let location = FolderLocation(work.repositoryPath, workspaces: try fetchWorkspaces(database))
    let main = if case .checkout(_, let main?) = location { main } else { work.repositoryPath }
    let comments: [ReviewComment] = try payloads(
      database, "SELECT payload FROM review_comments WHERE work_id = ? OR (repository IN (?, ?) AND branch = ?) ORDER BY rowid",
      [work.id, work.repositoryPath, main, work.branch])
    return comments.filter { $0.sentAt != nil }.inReadingOrder
  }

  private func save(_ comment: ReviewComment, in database: OpaquePointer) throws {
    // An upsert leaves the comment where it is in the order.
    try execute(
      database,
      sql: """
        INSERT INTO review_comments VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET work_id = excluded.work_id, touched_at = excluded.touched_at, payload = excluded.payload
        """,
      values: [
        comment.id, comment.subject.repositoryPath, comment.subject.branch, comment.workID, now().timeIntervalSince1970,
        try payload(comment),
      ])
  }

  private func save(_ request: ReviewRequest, in database: OpaquePointer) throws {
    try execute(
      database, sql: "INSERT OR REPLACE INTO review_requests VALUES (?, ?, ?)",
      values: [request.workID, now().timeIntervalSince1970, try payload(request)])
  }

  private func payload(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }

  private func payloads<Value: Decodable>(_ database: OpaquePointer, _ sql: String, _ values: [String] = []) throws -> [Value] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError(database) }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() { try bind(value, at: Int32(offset + 1), to: statement, database: database) }
    var found: [Value] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_DONE: return found
      case SQLITE_ROW:
        guard let text = sqlite3_column_text(statement, 0) else { throw LogbookError.database("Missing review payload") }
        found.append(try JSONDecoder().decode(Value.self, from: Data(bytes: text, count: Int(sqlite3_column_bytes(statement, 0)))))
      default: throw databaseError(database)
      }
    }
  }
}

extension [ReviewComment] {
  /// By file and line, as one reads them.
  public var inReadingOrder: [ReviewComment] {
    enumerated().sorted { left, right in
      let (one, other) = (left.element.position, right.element.position)
      if one.path != other.path { return one.path < other.path }
      return (one.line, left.offset) < (other.line, right.offset)
    }.map(\.element)
  }
}

/// Comments the way an agent gets them in its inbox.
public enum ReviewMessage {
  /// What fits in a message. The agent can read the rest as a whole.
  public static func text(_ comments: [ReviewComment], of subject: ReviewSubject, for workID: String) -> String {
    let name = subject.repositoryPath.split(separator: "/").last.map(String.init) ?? subject.repositoryPath
    guard !comments.isEmpty else { return "I reviewed \(subject.branch) in \(name) and have no comments." }
    let ending = """


      Answer each with answer_review_comment, and say in which commit you solved it. read_review has them all, with workId \(workID).
      """
    var text =
      "I reviewed \(subject.branch) in \(name). \(comments.count == 1 ? "There is 1 comment." : "There are \(comments.count) comments.")"
    for (index, comment) in comments.enumerated() {
      let part = "\n\n\(quoted(comment))\ncommentId: \(comment.id)"
      let omission = "\n\nThe other \(comments.count - index) did not fit here."
      guard text.utf8.count + part.utf8.count + omission.utf8.count + ending.utf8.count <= LogbookStore.maximumMessageBytes else {
        text += omission
        break
      }
      text += part
    }
    return text + ending
  }

  /// One comment with the line it is about.
  public static func quoted(_ comment: ReviewComment) -> String {
    let position = comment.position
    let code = position.code.count > 200 ? position.code.prefix(200) + "…" : position.code[...]
    return "\(position.path), \(position.isRemoved ? "removed line" : "line") \(position.line):\n> \(code)\n\(comment.text)"
  }
}
