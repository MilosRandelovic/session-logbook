import LogbookCore
import Observation

/// What one pane shows of a repository: the chosen place, the chosen view of it, and what was picked in each view.
@MainActor @Observable final class RepositoryBrowser {
  enum Section: String, CaseIterable, Identifiable {
    case changes = "File Status"
    case history = "History"
    case branches = "Branches"
    case comparison = "Comparison"
    case checks = "Checks"
    var id: String { rawValue }

    /// The comparison is named after what it compares with.
    func title(defaultBranch: String?) -> String { self == .comparison ? "Against \(defaultBranch ?? "Default")" : rawValue }
  }

  /// Something in a repository. As what was chosen and as a row of the sidebar it always has a place.
  struct Subject: Hashable, Sendable {
    let repository: String
    /// What identifies the place. Nil only as the subject of an answer that is the same in the whole repository.
    var place: String?
  }

  /// The chosen view. It stays chosen while something is shown that doesn’t have it.
  var section = Section.history { didSet { inspections = [] } }
  private(set) var subject: Subject?
  /// The picked row of the history. Nil until someone picks one.
  var pickedRow: HistoryTable.Row.ID?

  /// What is looked for in the history.
  var searchedText = ""
  var searchScope = HistoryQuery.Scope.everything
  /// The files that are looked at line by line. Each was opened from the one before, and the last is shown.
  var inspections: [FileInspection] = []

  /// A commit to show as soon as it is known whether the history that is read has it.
  @ObservationIgnored private var soughtCommit: String?

  let history = Loader<Subject, History>()
  @ObservationIgnored private var lastTable: (history: History, place: RepositoryPlace, repository: RepositoryEntry, table: HistoryTable)?
  let matches = Loader<SearchSubject, HistoryMatches>()
  let blame = Loader<FileInspection, BlameResult>()
  let fileHistory = Loader<FileInspection, [CommitWithFiles]>()
  /// What the commit that is picked in the history of a file changed in it.
  let fileDifference = Loader<FileChange, FileDifference>()
  let branches = Loader<Subject, [Branch]>()
  let stashes = Loader<Subject, [Stash]>()
  let tags = Loader<Subject, TagList>()
  /// Where a tag is that was moved on the remote, and where it is here.
  let tagComparison = Loader<TagSubject, TagComparison>()
  /// What the merge that the user is asked about would do.
  let merge = Loader<MergeSubject, MergePreview>()
  /// The files of the row picked in the history, of File Status, and of the comparison with the default branch.
  let picked: ChangesBrowser
  let uncommitted: ChangesBrowser
  let compared: ChangesBrowser

  private(set) var historyLimit = RepositoryBrowser.historyPage
  private let runtime: LogbookRuntime
  private let reader: RepositoryReader
  nonisolated static let historyPage = 200

  init(runtime: LogbookRuntime, reader: RepositoryReader) {
    self.runtime = runtime
    self.reader = reader
    picked = ChangesBrowser(reader: reader)
    uncommitted = ChangesBrowser(reader: reader)
    compared = ChangesBrowser(reader: reader)
  }

  /// Another repository starts from its own newest state; another place in the same one keeps the view.
  func show(_ place: String, of repository: RepositoryEntry) {
    let subject = Subject(repository: repository.id, place: place)
    guard self.subject != subject else { return }
    if self.subject?.repository != subject.repository {
      historyLimit = Self.historyPage
      searchedText = ""
      soughtCommit = nil
    }
    self.subject = subject
    pickedRow = nil
    inspections = []
  }

  /// The chosen checkout while it is there, and otherwise the main one. The choice stays, because a checkout can be gone for one scan only.
  func shownSubject(in repositories: [RepositoryEntry]) -> Subject? {
    guard let subject, let repository = repositories.first(where: { $0.id == subject.repository }) else { return nil }
    return repository.checkouts.contains { $0.id == subject.place } ? subject : Subject(repository: repository.id, place: repository.path)
  }

  /// The chosen view, or the history of something that doesn’t have it.
  func shownSection(of offered: [Section]) -> Section { offered.contains(section) ? section : .history }

  /// What the branches, stashes and tags are about.
  static func repositorySubject(of repository: RepositoryEntry) -> Subject { Subject(repository: repository.id) }

  /// Every checkout of a repository has the same history.
  static func historySubject(of place: RepositoryPlace, in repository: RepositoryEntry) -> Subject {
    Subject(repository: repository.id, place: place.checkout == nil ? place.id : nil)
  }

  func loadHistory(of place: RepositoryPlace, in repository: RepositoryEntry, workspaces: [WorkspaceRoot]) async {
    guard let path = repository.readablePath(preferring: place.id) else { return history.clear() }
    let (reader, tips, limit) = (reader, repository.historyTips(of: place), historyLimit)
    let subject = Self.historySubject(of: place, in: repository)
    await history.load(subject) { try reader.history(of: path, in: workspaces, tips: tips, limit: limit) }
    lookFurtherBack(than: history.value(for: subject))
  }

  /// The rows of the history. Working out the graph takes a while, and the view asks for it whenever something around it changes.
  func historyTable(of place: RepositoryPlace, in repository: RepositoryEntry) -> HistoryTable? {
    guard let history = history.value(for: Self.historySubject(of: place, in: repository)) else { return nil }
    if let last = lastTable, last.history == history, last.place == place, last.repository == repository { return last.table }
    let table = HistoryTable(history: history, of: place, in: repository)
    lastTable = (history, place, repository, table)
    return table
  }

  /// Nil while nothing is looked for.
  var query: HistoryQuery? {
    let text = searchedText.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : HistoryQuery(text, in: searchScope)
  }

  /// Waits a moment first, because the next character often follows at once.
  func loadMatches(_ subject: SearchSubject?, of place: RepositoryPlace, in repository: RepositoryEntry, workspaces: [WorkspaceRoot]) async
  {
    guard let subject, let path = repository.readablePath(preferring: place.id) else { return matches.clear() }
    if matches.subject != subject { try? await runtime.sleep(.milliseconds(250)) }
    guard !Task.isCancelled else { return }
    let (reader, tips) = (reader, repository.historyTips(of: place))
    await matches.load(subject) { try reader.search(subject.query, tips: tips, at: path, in: workspaces, limit: Self.historyPage) }
  }

  /// Shows a commit in the history, or by itself when it is further back than what is read of it.
  func show(commit: String) { (section, searchedText, pickedRow, soughtCommit) = (.history, "", commit, commit) }

  private func lookFurtherBack(than history: History?) {
    guard let commit = soughtCommit, let history else { return }
    soughtCommit = nil
    if !history.commits.contains(where: { $0.id == commit }) { (searchedText, searchScope) = (commit, .everything) }
  }

  func showMoreHistory() { historyLimit += Self.historyPage }

  func loadBranches(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard let path = repository.readablePath(preferring: repository.path) else { return branches.clear() }
    let (reader, defaultBranch) = (reader, repository.status?.defaultBranch)
    await branches.load(Self.repositorySubject(of: repository)) {
      try reader.branches(at: path, in: workspaces, defaultBranch: defaultBranch)
    }
  }
}

/// What is looked for, and in which history.
struct SearchSubject: Equatable, Sendable {
  let history: RepositoryBrowser.Subject
  let query: HistoryQuery
}

/// A file that is looked at line by line, and the checkout to read it in.
struct FileInspection: Hashable, Sendable {
  let file: FileVersion
  let checkout: String
  /// What the last commit calls it, when it was renamed since.
  var committedPath: String?
}

/// What one commit changed in one file.
struct FileChange: Equatable, Sendable {
  let commit: String
  let file: ChangedFile
  let checkout: String
}

extension RepositoryBrowser {
  func loadBlame(_ inspection: FileInspection, in workspaces: [WorkspaceRoot]) async {
    let reader = reader
    await blame.load(inspection) { try reader.blame(inspection.file, at: inspection.checkout, in: workspaces) }
  }

  /// `head` is what the checkout is at, for a file that isn’t looked at in a commit.
  func loadHistory(of inspection: FileInspection, from head: String, in workspaces: [WorkspaceRoot]) async {
    let reader = reader
    await fileHistory.load(inspection) {
      try reader.history(
        ofFile: inspection.committedPath ?? inspection.file.path, from: inspection.file.commit ?? head, at: inspection.checkout,
        in: workspaces, limit: Self.historyPage)
    }
  }

  func loadDifference(_ change: FileChange?, in workspaces: [WorkspaceRoot]) async {
    guard let change else { return fileDifference.clear() }
    let reader = reader
    await fileDifference.load(change) {
      try reader.difference(of: change.file, fromCommit: change.commit, at: change.checkout, in: workspaces)
    }
  }

  func loadMerge(_ subject: MergeSubject?, in workspaces: [WorkspaceRoot]) async {
    guard let subject else { return merge.clear() }
    let reader = reader
    await merge.load(subject) { try reader.preview(merging: subject.source, into: subject.target, at: subject.path, in: workspaces) }
  }

  /// The branches, stashes and tags, each as soon as it is there.
  func loadReferences(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    async let branches: Void = loadBranches(of: repository, in: workspaces)
    async let stashes: Void = loadStashes(of: repository, in: workspaces)
    async let tags: Void = loadTags(of: repository, in: workspaces)
    _ = await (branches, stashes, tags)
  }

  private func loadStashes(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard let path = repository.readablePath(preferring: repository.path) else { return stashes.clear() }
    let reader = reader
    await stashes.load(Self.repositorySubject(of: repository)) { try reader.stashes(at: path, in: workspaces) }
  }

  func compare(_ tag: Tag, of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard case .moved(let object) = tag.difference, let path = repository.readablePath(preferring: repository.path) else {
      return tagComparison.clear()
    }
    let reader = reader
    await tagComparison.load(TagSubject(path: path, tag: tag.reference, object: object)) {
      try reader.compare(tag, with: object, at: path, in: workspaces)
    }
  }

  func loadTags(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard let path = repository.readablePath(preferring: repository.path) else { return tags.clear() }
    let reader = reader
    await tags.load(Self.repositorySubject(of: repository)) { try reader.tags(at: path, in: workspaces) }
  }
}

/// The files something changed, and the difference in the one that is picked.
@MainActor @Observable final class ChangesBrowser {
  enum Source: Hashable, Sendable {
    /// A commit, and the checkout to read it from.
    case commit(String, at: String)
    case workingTree(String)
    /// What a commit has changed since it left the default branch.
    case comparison(String, with: String, at: String)
    case stash(Stash, at: String)

    /// A commit and a stash never change, while a folder and the default branch move on.
    var canChange: Bool {
      switch self {
      case .commit, .stash: false
      case .workingTree, .comparison: true
      }
    }
  }

  struct Contents: Equatable, Sendable {
    /// Only for a commit.
    var commit: CommitDetails?
    /// Only for a comparison with the default branch.
    var comparison: Comparison?
    let files: [ChangedFile]
    /// The merge, rebase, cherry-pick or revert that Git has begun in a folder and not finished.
    var unfinished: UnfinishedMerge?
    /// The files in which conflicts were solved.
    var solved: Set<String> = []
    /// The `revision` of the checkout in the editor when this was read.
    var edits = 0

    /// Those that couldn’t be merged, the ones that are still to be solved first.
    var conflicts: [ChangedFile] {
      files.filter { $0.kind == .conflicted } + files.filter { $0.kind != .conflicted && $0.isStaged && solved.contains($0.path) }
    }
    var staged: [ChangedFile] { files.filter { $0.isStaged && !solved.contains($0.path) } }
    var unstaged: [ChangedFile] { files.filter { !$0.isStaged && $0.kind != .conflicted } }
    var conflictCount: Int { files.count { $0.kind == .conflicted } }
    /// Git staged everything that it could merge, and the merge isn’t complete without it.
    var isMergedByGit: Bool { unfinished.map { $0.kind != .squash && !$0.isBetweenCommits } ?? false }
    /// A rebase goes on with a command, which makes its commit. Without a change, the message of the last commit can still be amended.
    func canCommit(in status: CheckoutStatus) -> Bool {
      unfinished?.kind != .rebase && (!files.isEmpty || isMergedByGit || status.canAmend)
    }
    /// A conflict is solved instead.
    func canToggle(_ file: ChangedFile) -> Bool {
      file.kind != .conflicted && !(file.isStaged && (isMergedByGit || solved.contains(file.path)))
    }
  }

  struct FileSubject: Equatable, Sendable {
    let source: Source
    let file: ChangedFile.ID
  }

  let contents = Loader<Source, Contents>()
  let difference = Loader<FileSubject, FileDifference>()
  let conflict = Loader<FileSubject, FileConflict>()
  var pickedFile: ChangedFile.ID?
  private let reader: RepositoryReader

  init(reader: RepositoryReader) { self.reader = reader }

  private var loaded: Contents? { contents.value(for: contents.subject) }
  /// Where the branch that is compared left the default branch.
  var base: String? { loaded?.comparison?.base }

  /// In the order of the list.
  var files: [ChangedFile] {
    guard let loaded else { return [] }
    return if case .workingTree = contents.subject { loaded.conflicts + loaded.staged + loaded.unstaged } else { loaded.files }
  }

  /// The paths of the files in which something was found that is looked for.
  private(set) var found: Set<String> = []

  /// The picked file, or the same file in the other list, staged or not, when it is only in that one. While nothing is picked or the picked one
  /// is gone, it is the first one in which something was found, or else the first.
  var file: ChangedFile? {
    let files = files
    return files.first { $0.id == pickedFile } ?? files.first { $0.path == pickedFile?.path } ?? files.first { found.contains($0.path) }
      ?? files.first
  }

  /// What ⌫ discards. After one was discarded, the next is shown in its place, which nobody has picked.
  var discardable: ChangedFile? { files.first { $0.id == pickedFile && $0.canBeDiscarded } }

  func load(_ source: Source?, finding found: Set<String> = [], after edits: Int = 0, in workspaces: [WorkspaceRoot]) async {
    self.found = found
    guard let source else {
      contents.clear()
      return difference.clear()
    }
    if contents.subject != source { pickedFile = nil }
    let reader = reader
    await contents.load(source) {
      switch source {
      case .commit(let commit, let path):
        let details = try reader.details(of: commit, at: path, in: workspaces)
        return Contents(commit: details, files: details.files)
      case .workingTree(let path):
        let (files, unfinished) = (try reader.changes(at: path, in: workspaces), try reader.unfinishedMerge(at: path, in: workspaces))
        // Git remembers what was solved for longer than it matters.
        let isSolving = unfinished != nil || files.contains { $0.kind == .conflicted }
        let solved = isSolving ? try reader.solvedConflicts(at: path, in: workspaces) : []
        return Contents(files: files, unfinished: unfinished, solved: solved, edits: edits)
      case .comparison(let head, let defaultBranch, let path):
        let comparison = try reader.comparison(
          of: head, with: defaultBranch, at: path, in: workspaces, limit: RepositoryBrowser.historyPage)
        return Contents(comparison: comparison, files: comparison.files)
      case .stash(let stash, let path): return Contents(files: try reader.files(of: stash, at: path, in: workspaces))
      }
    }
  }

  func loadDifference(in workspaces: [WorkspaceRoot]) async {
    guard let source = contents.subject, let file else {
      conflict.clear()
      return difference.clear()
    }
    let (reader, base, subject) = (reader, base, FileSubject(source: source, file: file.id))
    if case .workingTree(let path) = source, file.kind == .conflicted {
      return await conflict.load(subject) { try reader.conflict(in: file, at: path, in: workspaces) }
    }
    await difference.load(subject) {
      switch source {
      case .commit(let commit, let path): try reader.difference(of: file, fromCommit: commit, at: path, in: workspaces)
      case .workingTree(let path): try reader.difference(of: file, at: path, in: workspaces)
      case .comparison(let head, _, let path): try reader.difference(of: file, from: base ?? head, to: head, at: path, in: workspaces)
      case .stash(let stash, let path): try reader.difference(of: file, fromStash: stash, at: path, in: workspaces)
      }
    }
  }
}

extension RepositoryEntry {
  func ownUpstream(of branch: Branch) -> CheckoutStatus.Upstream? {
    RepositoryStatus.hasOwnUpstream(branch.name, following: branch.upstream) ? branch.upstream : nil
  }

  /// A checkout to read the repository’s shared history from: the chosen one when it can be read.
  func readablePath(preferring chosen: String) -> String? {
    let readable = checkouts.filter { $0.status.location == .inWorkspace }.map(\.id)
    return readable.contains(chosen) ? chosen : readable.first
  }

  /// Everything the history starts from: each checkout, the branches they follow, and the default branch.
  var historyTips: [String] {
    var tips: [String] = []
    for checkout in checkouts {
      if checkout.status.hasCommits { tips.append(checkout.status.head) }
      if let upstream = checkout.status.upstream, !upstream.isGone { tips.append(upstream.name) }
    }
    if let branch = status?.defaultBranch { tips += ["refs/heads/", "refs/remotes/origin/"].map { $0 + branch } }
    return tips.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
  }
}
