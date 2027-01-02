import Foundation

/// Reads what Git prints for `RepositoryReader`. Anything unexpected is an error rather than a guess, because a half-read list would look
/// complete.
enum RepositoryContentsParser {
  static let historyFormat = "%H%n%P%n%an%n%at%n%D%n%s"
  static let detailsFormat = "%H%n%an%n%ae%n%at%n%B"
  static let branchFormat =
    "%(refname)%00%(symref)%00%(objectname)%00%(upstream:short)%00%(upstream:track,nobracket)%00%(committerdate:unix)%00%(subject)"
  static let stashFormat = "%H%n%P%n%ct%n%gs"
  static let tagFormat = "%(refname)%00%(objecttype)%00%(objectname)%00%(*objecttype)%00%(*objectname)%00%(creatordate:unix)%00%(subject)"

  static func history(_ output: Data) throws -> [Commit] { try records(output).map(commit) }

  private static func commit(_ record: String) throws -> Commit {
    let fields = lines(record)
    guard fields.count == 6, isHash(fields[0]), let authoredAt = TimeInterval(fields[3]) else { throw unreadable("history") }
    let parents = fields[1].split(separator: " ").map(String.init)
    guard parents.allSatisfy(isHash) else { throw unreadable("history") }
    return Commit(
      id: fields[0], parents: parents, subject: fields[5], author: fields[2], authoredAt: Date(timeIntervalSince1970: authoredAt),
      references: references(fields[4]))
  }

  /// The output of `git log -z --raw`, in which the files follow their commit.
  static func historyWithFiles(_ output: Data) throws -> [CommitWithFiles] {
    var records = records(output)[...]
    var commits: [CommitWithFiles] = []
    while let header = records.popFirst() {
      // Git puts a line break between a commit and its files.
      if let first = records.first, first.hasPrefix("\n:") { records[records.startIndex] = String(first.dropFirst()) }
      commits.append(
        CommitWithFiles(
          commit: try commit(header),
          files: try rawFiles(&records).map { ChangedFile(path: $0.path, previousPath: $0.previousPath, kind: $0.kind) }))
    }
    return commits
  }

  static func details(_ output: Data) throws -> CommitDetails {
    var records = records(output)[...]
    guard let header = records.popFirst() else { throw unreadable("commit") }
    let fields = header.split(separator: "\n", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
    guard fields.count == 5, isHash(fields[0]), let authoredAt = TimeInterval(fields[3]) else { throw unreadable("commit") }
    // Git puts a line break between the message and the files.
    if let first = records.first, first.utf8.first == UInt8(ascii: "\n") {
      records[records.startIndex] = String(decoding: first.utf8.dropFirst(), as: UTF8.self)
    }
    return CommitDetails(
      id: fields[0], message: fields[4].trimmingCharacters(in: .newlines), author: fields[1], authorEmail: fields[2],
      authoredAt: Date(timeIntervalSince1970: authoredAt), files: try files(records))
  }

  private static func rawFiles(_ records: inout ArraySlice<String>, limit: Int = .max) throws -> [(
    path: String, previousPath: String?, kind: ChangedFile.Kind
  )] {
    var files: [(path: String, previousPath: String?, kind: ChangedFile.Kind)] = []
    while files.count < limit, let record = records.first, record.utf8.first == UInt8(ascii: ":") {
      records.removeFirst()
      guard let letter = record.split(separator: " ").last?.first, let kind = kind(letter), let first = records.popFirst() else {
        throw unreadable("commit")
      }
      if kind == .renamed || kind == .copied {
        guard let path = records.popFirst() else { throw unreadable("commit") }
        files.append((path, first, kind))
      } else {
        files.append((first, nil, kind))
      }
    }
    return files
  }

  /// What is in each file before and after, from the output of `git diff -z --raw` with whole hashes.
  static func contents(_ output: Data) throws -> [String: String] {
    var records = records(output)[...]
    var contents: [String: String] = [:]
    while let record = records.first, record.utf8.first == UInt8(ascii: ":") {
      let fields = record.split(separator: " ")
      guard fields.count == 5, let file = try rawFiles(&records, limit: 1).first else { throw unreadable("commit") }
      contents[file.path] = fields[2] + ".." + fields[3]
    }
    return contents
  }

  /// The output of `git diff -z --raw --numstat`.
  static func files(_ output: Data) throws -> [ChangedFile] { try files(records(output)[...]) }

  private static func files(_ output: ArraySlice<String>) throws -> [ChangedFile] {
    var records = output
    let files = try rawFiles(&records)
    var counts: [String: ChangedFile.LineCounts] = [:]
    while let record = records.popFirst() {
      let values = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
      guard values.count == 3 else { throw unreadable("commit") }
      var path = values[2]
      if path.isEmpty {
        guard records.popFirst() != nil, let current = records.popFirst() else { throw unreadable("commit") }
        path = current
      }
      if let added = Int(values[0]), let removed = Int(values[1]) { counts[path] = .init(added: added, removed: removed) }
    }
    return files.map { ChangedFile(path: $0.path, previousPath: $0.previousPath, kind: $0.kind, lines: counts[$0.path]) }
  }

  /// What both the list of changes and the scan that counts them ask for, so that they agree.
  static let statusArguments = ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--find-renames"]

  /// The answer to `statusArguments`: what is staged, and then what isn’t.
  static func changes(_ output: Data) throws -> [ChangedFile] {
    var records = records(output)[...]
    var staged: [ChangedFile] = []
    var unstaged: [ChangedFile] = []
    while let record = records.popFirst() {
      let bytes = Array(record.utf8)
      guard bytes.count > 3, bytes[2] == UInt8(ascii: " ") else { throw unreadable("changes") }
      let (index, folder) = (Character(UnicodeScalar(bytes[0])), Character(UnicodeScalar(bytes[1])))
      let path = String(decoding: bytes.dropFirst(3), as: UTF8.self)
      let hasMoved: (_ letter: Character) -> Bool = { $0 == "R" || $0 == "C" }
      var previousPath: String?
      if hasMoved(index) || hasMoved(folder) {
        guard let origin = records.popFirst() else { throw unreadable("changes") }
        previousPath = origin
      }
      switch (index, folder) {
      case ("?", "?"): unstaged.append(ChangedFile(path: path, kind: .untracked))
      case ("U", _), (_, "U"), ("D", "D"), ("A", "A"): unstaged.append(ChangedFile(path: path, kind: .conflicted))
      case (" ", " "): throw unreadable("changes")
      default:
        for (letter, isStaged) in [(index, true), (folder, false)] where letter != " " {
          guard let kind = self.kind(letter) else { throw unreadable("changes") }
          let file = ChangedFile(path: path, previousPath: hasMoved(letter) ? previousPath : nil, kind: kind, isStaged: isStaged)
          if isStaged { staged.append(file) } else { unstaged.append(file) }
        }
      }
    }
    return staged + unstaged
  }

  static func branches(_ output: Data) throws -> [Branch] {
    try output.split(separator: UInt8(ascii: "\n")).compactMap { line -> Branch? in
      let values = line.split(separator: 0, omittingEmptySubsequences: false)
      // A name has to be exact, while the subject, which comes last, can be in any encoding.
      let fields = values.dropLast().compactMap { String(data: $0, encoding: .utf8) }
      guard values.count == 7, fields.count == 6, isHash(fields[2]) else { throw unreadable("branches") }
      let subject = String(decoding: values[6], as: UTF8.self)
      // `origin/HEAD` only points at another branch in this list.
      guard fields[1].isEmpty else { return nil }
      let local = GitOutput.referenceName(fields[0], under: "refs/heads/")
      guard let name = local ?? GitOutput.referenceName(fields[0], under: "refs/remotes/") else { throw unreadable("branches") }
      let timestamp = TimeInterval(fields[5])
      let record = BranchRecord(
        name: name, upstream: fields[3].isEmpty ? nil : fields[3], tracking: fields[4], timestamp: timestamp, subject: subject)
      return Branch(
        name: name, isRemote: local == nil, head: fields[2], upstream: record.upstreamStatus, lastCommitSubject: subject,
        lastCommitAt: timestamp.map(Date.init(timeIntervalSince1970:)))
    }
  }

  /// How far each local branch is from each of `baseCount` commits: what it has and they don’t.
  /// Keyed by the bytes of the name, because Git tells names apart that Swift counts as equal.
  static func commitsAhead(_ output: Data, baseCount: Int) throws -> [Data: [Int]] {
    var ahead: [Data: [Int]] = [:]
    for line in output.split(separator: UInt8(ascii: "\n")) {
      let fields = line.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
      let counts = fields.dropFirst().compactMap { $0.split(separator: " ").first.flatMap { Int($0) } }
      guard let name = GitOutput.referenceName(fields[0], under: "refs/heads/"), counts.count == baseCount else {
        throw unreadable("branches")
      }
      ahead[Data(name.utf8)] = counts
    }
    return ahead
  }

  /// A commit stored more than once is one stash, listed where it comes first.
  static func stashes(_ output: Data) throws -> [Stash] {
    var listed: Set<String> = []
    return try records(output).compactMap { record in
      let fields = lines(record)
      guard fields.count == 4, isHash(fields[0]), let createdAt = TimeInterval(fields[2]) else { throw unreadable("stashes") }
      let parents = fields[1].split(separator: " ").map(String.init)
      guard parents.allSatisfy(isHash) else { throw unreadable("stashes") }
      guard listed.insert(fields[0]).inserted else { return nil }
      let (branch, message) = stashMessage(fields[3])
      return Stash(
        id: fields[0], untrackedCommit: parents.count > 2 ? parents[2] : nil, message: message, branch: branch,
        createdAt: Date(timeIntervalSince1970: createdAt))
    }
  }

  /// Git writes `On main: what it is for`, or `WIP on main: 1f6b671 Last commit` when nobody said. The name of a branch has no colon.
  private static func stashMessage(_ text: String) -> (branch: String?, message: String) {
    for (start, isNamed) in [("On ", true), ("WIP on ", false)] where text.hasPrefix(start) {
      let parts = text.dropFirst(start.count).split(separator: ": ", maxSplits: 1).map(String.init)
      guard parts.count == 2 else { break }
      let message = isNamed ? parts[1] : "WIP: " + (parts[1].split(separator: " ", maxSplits: 1).last.map(String.init) ?? "")
      return (parts[0] == "(no branch)" ? nil : parts[0], message)
    }
    return (nil, text)
  }

  /// The tags on commits. Git can also tag a file or a folder, which have no history to show.
  static func tags(_ output: Data) throws -> [Tag] {
    try output.split(separator: UInt8(ascii: "\n")).compactMap { line -> Tag? in
      let fields = line.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
      guard fields.count == 7, let name = GitOutput.referenceName(fields[0], under: "refs/tags/") else { throw unreadable("tags") }
      // A tag with a message is an object of its own, which leads to the commit.
      let (kind, commit) = fields[1] == "tag" ? (fields[3], fields[4]) : (fields[1], fields[2])
      guard isHash(commit) else { throw unreadable("tags") }
      return kind == "commit"
        ? Tag(
          name: name, commit: commit, subject: fields[6], createdAt: TimeInterval(fields[5]).map(Date.init(timeIntervalSince1970:)),
          object: fields[2]) : nil
    }
  }

  /// What each tag stands for, by its name as Git has it.
  static func objects(_ output: Data, separator: Character) -> [Data: String] {
    var objects: [Data: String] = [:]
    for line in output.split(separator: UInt8(ascii: "\n")) {
      let fields = line.split(separator: separator.asciiValue ?? 0, maxSplits: 1)
      guard fields.count == 2, fields[1].starts(with: Data("refs/tags/".utf8)) else { continue }
      objects[Data(fields[1].dropFirst("refs/tags/".utf8.count))] = String(decoding: fields[0], as: UTF8.self)
    }
    return objects
  }

  static func paths(_ output: Data) -> [String] { records(output) }

  /// For paths that are compared. Two that look the same can be different to Git.
  static func exactPaths(_ output: Data) -> Set<Data> { Set(output.split(separator: 0).map { Data($0) }) }

  static func isHash(_ text: String) -> Bool {
    [40, 64].contains(text.utf8.count)
      && text.utf8.allSatisfy {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
      }
  }

  // Old commits and file contents can be in any encoding. What isn’t UTF-8 shows as a replacement character instead of hiding the rest.
  private static func records(_ output: Data) -> [String] { output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }

  private static func lines(_ record: String) -> [String] {
    record.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { String(Substring($0)) }
  }

  private static func kind(_ letter: Character) -> ChangedFile.Kind? {
    switch letter {
    case "A": .added
    case "M": .modified
    case "D": .deleted
    case "R": .renamed
    case "C": .copied
    case "T": .typeChanged
    default: nil
    }
  }

  private static func references(_ decoration: String) -> [Commit.Reference] {
    decoration.components(separatedBy: ", ").compactMap { entry in
      let name = entry.components(separatedBy: " -> ").last ?? entry
      if let branch = GitOutput.referenceName(name, under: "refs/heads/") { return .init(kind: .branch, name: branch) }
      if let tag = GitOutput.referenceName(name, under: "tag: refs/tags/") { return .init(kind: .tag, name: tag) }
      guard let remote = GitOutput.referenceName(name, under: "refs/remotes/"), !remote.hasSuffix("/HEAD") else { return nil }
      return .init(kind: .remoteBranch, name: remote)
    }
  }

  static func unreadable(_ subject: String) -> LogbookError { .invalid("Git returned a \(subject) that Logbook can’t read.") }
}
