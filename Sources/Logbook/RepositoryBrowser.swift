import LogbookCore
import Observation

/// What one pane shows of a repository: the chosen checkout, the chosen view of it, and what was picked in each view.
@MainActor @Observable final class RepositoryBrowser {
  enum Section: String, CaseIterable, Identifiable {
    case changes = "File Status"
    case history = "History"
    case branches = "Branches"
    var id: String { rawValue }
  }

  struct Subject: Equatable, Sendable {
    let repository: String
    let checkout: String
  }

  var section = Section.history
  private(set) var subject: Subject?
  /// The picked row of the history. Nil until someone picks one.
  var pickedRow: HistoryTable.Row.ID?

  let history = Loader<Subject, History>()
  let branches = Loader<Subject, [Branch]>()
  /// The files of the row picked in the history, and of File Status.
  let picked: ChangesBrowser
  let uncommitted: ChangesBrowser

  private(set) var historyLimit = RepositoryBrowser.historyPage
  private let reader: RepositoryReader
  static let historyPage = 200

  init(reader: RepositoryReader) {
    self.reader = reader
    picked = ChangesBrowser(reader: reader)
    uncommitted = ChangesBrowser(reader: reader)
  }

  /// Another repository starts from its own newest state; another checkout of the same one keeps the view.
  func show(_ checkout: String, of repository: RepositoryEntry) {
    let subject = Subject(repository: repository.id, checkout: checkout)
    guard self.subject != subject else { return }
    if self.subject?.repository != subject.repository { historyLimit = Self.historyPage }
    self.subject = subject
    pickedRow = nil
  }

  func loadHistory(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard let subject, let path = repository.readablePath(preferring: subject.checkout) else { return history.clear() }
    let (reader, tips, limit) = (reader, repository.historyTips, historyLimit)
    // Every checkout of a repository has the same history.
    await history.load(Subject(repository: subject.repository, checkout: "")) {
      try reader.history(of: path, in: workspaces, tips: tips, limit: limit)
    }
  }

  func showMoreHistory() { historyLimit += Self.historyPage }

  func loadBranches(of repository: RepositoryEntry, in workspaces: [WorkspaceRoot]) async {
    guard let subject, let path = repository.readablePath(preferring: subject.checkout) else { return branches.clear() }
    let reader = reader
    await branches.load(Subject(repository: subject.repository, checkout: "")) { try reader.branches(at: path, in: workspaces) }
  }
}

/// The files of one commit or one working tree, and the difference in the one that is picked.
@MainActor @Observable final class ChangesBrowser {
  enum Source: Hashable, Sendable {
    /// A commit, and the checkout to read it from.
    case commit(String, at: String)
    case workingTree(String)
  }

  struct Contents: Equatable, Sendable {
    /// Nil for a working tree.
    let commit: CommitDetails?
    let files: [ChangedFile]
  }

  struct FileSubject: Equatable, Sendable {
    let source: Source
    let file: ChangedFile.ID
  }

  let contents = Loader<Source, Contents>()
  let difference = Loader<FileSubject, FileDifference>()
  var pickedFile: ChangedFile.ID?
  private let reader: RepositoryReader

  init(reader: RepositoryReader) { self.reader = reader }

  /// The picked file, or the first one while nothing is picked or the picked one is gone.
  var file: ChangedFile? {
    let files = contents.value?.files ?? []
    return files.first { $0.id == pickedFile } ?? files.first
  }

  func load(_ source: Source?, in workspaces: [WorkspaceRoot]) async {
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
      case .workingTree(let path): return Contents(commit: nil, files: try reader.changes(at: path, in: workspaces))
      }
    }
  }

  func loadDifference(in workspaces: [WorkspaceRoot]) async {
    guard let source = contents.subject, let file else { return difference.clear() }
    let reader = reader
    await difference.load(FileSubject(source: source, file: file.id)) {
      switch source {
      case .commit(let commit, let path): try reader.difference(of: file, in: commit, at: path, workspaces: workspaces)
      case .workingTree(let path): try reader.difference(of: file, at: path, in: workspaces)
      }
    }
  }
}

extension RepositoryEntry {
  func ownUpstream(of branch: Branch) -> CheckoutStatus.Upstream? {
    RepositoryStatus.hasOwnUpstream(branch.name, following: branch.upstream?.name, defaultBranch: status?.defaultBranch)
      ? branch.upstream : nil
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
