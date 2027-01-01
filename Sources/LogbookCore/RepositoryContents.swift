import Foundation

public struct Commit: Identifiable, Equatable, Sendable {
  public struct Reference: Hashable, Sendable {
    public enum Kind: Sendable { case branch, remoteBranch, tag }
    public let kind: Kind
    public let name: String

    public init(kind: Kind, name: String) {
      self.kind = kind
      self.name = name
    }
  }

  public let id: String
  public let parents: [String]
  public let subject: String
  public let author: String
  public let authoredAt: Date
  /// The branches and tags that point at this commit.
  public let references: [Reference]

  public init(id: String, parents: [String], subject: String, author: String, authoredAt: Date, references: [Reference] = []) {
    self.id = id
    self.parents = parents
    self.subject = subject
    self.author = author
    self.authoredAt = authoredAt
    self.references = references
  }
}

public struct History: Equatable, Sendable {
  public let commits: [Commit]
  /// There are older commits than the last one here.
  public let hasMore: Bool
  /// The commits it was read from. Some are given by the name of a branch, which can have moved on since.
  public let tips: [String]

  public init(commits: [Commit], hasMore: Bool = false, tips: [String] = []) {
    self.commits = commits
    self.hasMore = hasMore
    self.tips = tips
  }
}

public struct CommitDetails: Equatable, Sendable {
  public let id: String
  /// The whole message, with its subject.
  public let message: String
  public let author: String
  public let authorEmail: String
  public let authoredAt: Date
  /// What the commit changed, compared with its first parent when it has several.
  public let files: [ChangedFile]

  public init(id: String, message: String, author: String, authorEmail: String, authoredAt: Date, files: [ChangedFile]) {
    self.id = id
    self.message = message
    self.author = author
    self.authorEmail = authorEmail
    self.authoredAt = authoredAt
    self.files = files
  }
}

public struct ChangedFile: Identifiable, Hashable, Sendable {
  public enum Kind: Sendable { case added, modified, deleted, renamed, copied, typeChanged, untracked, conflicted }

  public struct LineCounts: Hashable, Sendable {
    public let added: Int
    public let removed: Int

    public init(added: Int, removed: Int) {
      self.added = added
      self.removed = removed
    }
  }

  /// Ends in a slash for an untracked folder, which Git lists once rather than file by file.
  public let path: String
  /// Where a renamed or copied file came from.
  public let previousPath: String?
  public let kind: Kind
  /// Nil for a file that isn’t text, and for a change that isn’t committed.
  public let lines: LineCounts?
  /// The next commit will have this change.
  public let isStaged: Bool

  /// A file can have one change that is staged and a later one that isn’t.
  public struct ID: Hashable, Sendable {
    public let path: String
    public let isStaged: Bool

    public init(path: String, isStaged: Bool = false) {
      self.path = path
      self.isStaged = isStaged
    }
  }

  public var id: ID { ID(path: path, isStaged: isStaged) }
  public var isFolder: Bool { path.utf8.last == UInt8(ascii: "/") }

  public init(path: String, previousPath: String? = nil, kind: Kind, lines: LineCounts? = nil, isStaged: Bool = false) {
    self.path = path
    self.previousPath = previousPath
    self.kind = kind
    self.lines = lines
    self.isStaged = isStaged
  }
}

extension [ChangedFile] {
  /// A file of which only a part is staged is there twice.
  public var pathCount: Int { Set(map { Data($0.path.utf8) }).count }
}

public enum FileDifference: Equatable, Sendable {
  case text([Hunk])
  case binary
  /// More than the window can show usefully.
  case tooLarge
  /// The files in an untracked folder.
  case folder([String])

  public struct Hunk: Equatable, Sendable {
    /// What Git names after the line numbers: usually the function the lines are in.
    public let heading: String
    public let lines: [Line]

    public init(heading: String, lines: [Line]) {
      self.heading = heading
      self.lines = lines
    }
  }

  public struct Line: Equatable, Sendable {
    public enum Kind: Sendable { case context, added, removed }
    public let kind: Kind
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?

    public init(kind: Kind, text: String, oldNumber: Int? = nil, newNumber: Int? = nil) {
      self.kind = kind
      self.text = text
      self.oldNumber = oldNumber
      self.newNumber = newNumber
    }
  }
}

public struct Branch: Identifiable, Equatable, Sendable {
  public let name: String
  public let isRemote: Bool
  public let head: String
  /// Whatever Git says the branch follows, which can be the default branch.
  public let upstream: CheckoutStatus.Upstream?
  public let lastCommitSubject: String
  public let lastCommitAt: Date?
  /// As for `CheckoutStatus`: commits that are not on the default branch, for a local branch without an upstream of its own.
  public let aheadOfDefault: Int?
  /// The default branch has all of this branch’s commits, and it had some of its own. A branch with its own upstream counts as having had some.
  public let isMerged: Bool

  public var id: String { Self.id(name, isRemote: isRemote) }
  public static func id(_ name: String, isRemote: Bool = false) -> String { (isRemote ? "remote:" : "local:") + name }

  public init(
    name: String, isRemote: Bool = false, head: String, upstream: CheckoutStatus.Upstream? = nil, lastCommitSubject: String,
    lastCommitAt: Date? = nil, aheadOfDefault: Int? = nil, isMerged: Bool = false
  ) {
    self.name = name
    self.isRemote = isRemote
    self.head = head
    self.upstream = upstream
    self.lastCommitSubject = lastCommitSubject
    self.lastCommitAt = lastCommitAt
    self.aheadOfDefault = aheadOfDefault
    self.isMerged = isMerged
  }
}

/// Changes put aside with `git stash`.
public struct Stash: Identifiable, Hashable, Sendable {
  /// The commit Git keeps them in. Its first parent is the commit they were made on.
  public let id: String
  /// A second commit, with the files that weren’t tracked yet, when those were put aside too.
  public let untrackedCommit: String?
  public let message: String
  /// The branch they were made on, when Git’s message says so.
  public let branch: String?
  public let createdAt: Date

  public init(id: String, untrackedCommit: String? = nil, message: String, branch: String? = nil, createdAt: Date) {
    self.id = id
    self.untrackedCommit = untrackedCommit
    self.message = message
    self.branch = branch
    self.createdAt = createdAt
  }
}

/// A tag on a commit.
public struct Tag: Identifiable, Equatable, Sendable {
  public let name: String
  public let commit: String
  /// The message of the tag, or of the commit when the tag has none.
  public let subject: String
  public let createdAt: Date?

  public var id: String { name }

  public init(name: String, commit: String, subject: String, createdAt: Date? = nil) {
    self.name = name
    self.commit = commit
    self.subject = subject
    self.createdAt = createdAt
  }
}

/// What a commit has changed since it left the default branch, here or on the remote.
public struct Comparison: Equatable, Sendable {
  /// The last commit both have.
  public let base: String
  public let files: [ChangedFile]
  /// Those the default branch doesn’t have, the newest first. They can be fewer than `ahead`.
  public let commits: [Commit]
  public let ahead: Int
  /// Commits of the default branch that are missing here.
  public let behind: Int
  /// The files in which merging the default branch would conflict.
  public let conflicts: Set<String>
  /// What each file had in it and has now, as Git names both. It tells whether a file is still what it was.
  public let contents: [String: String]

  public init(
    base: String, files: [ChangedFile], commits: [Commit], ahead: Int, behind: Int, conflicts: Set<String> = [],
    contents: [String: String] = [:]
  ) {
    self.base = base
    self.files = files
    self.commits = commits
    self.ahead = ahead
    self.behind = behind
    self.conflicts = conflicts
    self.contents = contents
  }
}
