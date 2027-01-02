import Foundation

/// A branch that now ends at another commit.
struct BranchMove: Equatable, Sendable {
  let from: String
  let to: String
  let branch: String?
  /// It was moved to a commit that somebody else made, so that it doesn’t matter when that is on a remote.
  let wasThereBefore: Bool
  /// The newest of the commits that came from another branch. Nothing but this one may have them by now.
  let broughtIn: String
}

public enum PullOutcome: Equatable, Sendable {
  case upToDate
  /// Nil when there was no commit to go back to.
  case moved(UndoableChange?)
  /// Both have commits that the other lacks, so this branch has to be merged.
  case diverged(from: Branch.Reference)
}

public struct PushOutcome: Equatable, Sendable {
  /// The remote it went to.
  public let remote: String
  /// How many commits the remote didn’t have before.
  public let commits: Int
  /// The tags on those commits that aren’t on the remote.
  public let tagsOnlyHere: [Tag.Reference]
}

/// What is exchanged with remotes.
extension RepositoryWriter {
  /// Finds out what is new on every remote, and forgets the branches that are gone there. Tags are only ever added.
  public func fetch(at path: String, in workspaces: [WorkspaceRoot]) throws {
    try write(path, in: workspaces) { directory in
      // The user can have Git delete the tags that no remote has, among them those that are still to be pushed.
      try git(["fetch", "--quiet", "--all", "--prune", "--no-prune-tags"], at: directory)
      try fetchTags(at: directory)
    }
  }

  /// Takes over the newer commits of the branch that the checked out one follows, unless they have to be merged.
  public func pull(at path: String, in workspaces: [WorkspaceRoot]) throws -> PullOutcome {
    try write(path, in: workspaces) { directory in
      let (branch, upstream) = try followed(at: directory)
      try git(["fetch", "--quiet", "--prune", "--no-prune-tags", upstream.remote], at: directory)
      if try reader.mainRemote(at: directory)?.name == upstream.remote { try fetchTags(at: directory) }
      guard let tip = try resolve("@{upstream}", at: directory) else {
        throw LogbookError.invalid("\(upstream.name) no longer exists on \(upstream.remote).")
      }
      let head = try head(of: directory)
      if let head {
        if try isAncestor(tip, of: head, at: directory) { return .upToDate }
        guard try isAncestor(head, of: tip, at: directory) else {
          return .diverged(from: .init(name: upstream.name, isRemote: upstream.remote != "."))
        }
      }
      try refuseFilesInTheWay(ofMovingTo: tip, at: directory)
      try git(["merge", "--quiet", "--ff-only", "--no-overwrite-ignore", tip], at: directory)
      return .moved(head.map { UndoableChange(.moved(.init(from: $0, to: tip, branch: branch, wasThereBefore: true, broughtIn: tip))) })
    }
  }

  /// Sends the commits of a branch to the one of the same name that it follows, or to a new one that it then follows. It can’t be undone, so
  /// it only does so while that branch is the one that is checked out. Tags stay here, even when the user has Git send them along: each can
  /// set something off on the remote, so it is only pushed when it is asked for.
  @discardableResult public func push(_ name: String, publishing: Bool = false, at path: String, in workspaces: [WorkspaceRoot]) throws
    -> PushOutcome
  {
    try write(path, in: workspaces) { directory in
      try refuseBranch(otherThan: name, at: directory)
      let (remote, destination, arguments): (String, String, [String])
      if publishing {
        remote = try publishingRemote(at: directory)
        (destination, arguments) = (remote, ["--set-upstream", remote, "refs/heads/\(name):refs/heads/\(name)"])
      } else {
        let branch = "refs/heads/" + name
        let upstream = try upstream(of: branch, at: directory)
        // It often is the one that this branch was made from, which its commits don’t belong on yet.
        guard upstream.reference.utf8.elementsEqual(branch.utf8) else {
          throw LogbookError.invalid("This branch follows \(upstream.name), which has another name. Publish it instead.")
        }
        (remote, destination, arguments) = (upstream.remote, upstream.name, [upstream.remote, "\(branch):\(upstream.reference)"])
      }
      let unpushed = try git(["rev-list", "refs/heads/" + name, "--not", "--remotes=" + remote], at: directory)
      let commits = Set(String(decoding: unpushed, as: UTF8.self).split(separator: "\n").map(String.init))
      let result = try run(["push", "--porcelain", "--no-follow-tags"] + arguments, at: directory)
      guard result.status == 0 else {
        guard !Self.isRejected(result) else {
          throw LogbookError.invalid("\(destination) has commits that aren’t here yet. Pull them first.")
        }
        throw failure(result, at: directory)
      }
      // It is done by now, whether or not the tags can be read.
      let list = try? reader.tags(at: directory)
      let tags = list?.remote == remote ? list?.tags.filter { $0.difference == .onlyHere && commits.contains($0.commit) } : nil
      return PushOutcome(remote: remote, commits: commits.count, tagsOnlyHere: tags?.map(\.reference) ?? [])
    }
  }

  /// `git push --porcelain` has one line for each reference: its flag, its two names and what became of it.
  static func isRejected(_ result: SubprocessOutput) -> Bool {
    result.standardOutput.split(separator: UInt8(ascii: "\n")).contains {
      $0.first == UInt8(ascii: "!") && String(decoding: $0, as: UTF8.self).contains("\t[rejected]")
    }
  }

  static var noBranch: LogbookError { .invalid("No branch is checked out here.") }

  private struct Followed {
    let remote: String
    /// What the remote calls it.
    let reference: String
    let name: String
  }

  private func followed(at directory: OwnedDirectory) throws -> (branch: String, upstream: Followed) {
    guard let branch = try branch(of: directory) else { throw Self.noBranch }
    return (branch, try upstream(of: branch, at: directory))
  }

  private func upstream(of branch: String, at directory: OwnedDirectory) throws -> Followed {
    let format = "--format=%(upstream:remotename)%00%(upstream:remoteref)%00%(upstream:short)"
    let fields = try git(["for-each-ref", format, branch], at: directory).split(separator: UInt8(ascii: "\n")).first?.split(
      separator: 0, omittingEmptySubsequences: false
    ).map { String(decoding: $0, as: UTF8.self) }
    guard let fields, fields.count == 3, !fields[0].isEmpty, !fields[1].isEmpty else {
      throw LogbookError.invalid("This branch doesn’t follow one on a remote yet. Publish it first.")
    }
    return Followed(remote: fields[0], reference: fields[1], name: fields[2])
  }

  private func publishingRemote(at directory: OwnedDirectory) throws -> String {
    let chosen = try git(["config", "--get", "remote.pushDefault"], at: directory, acceptedStatus: 1)
    if let name = GitOutput.line(from: chosen), !name.isEmpty { return name }
    guard let remote = try mainRemote(at: directory) else { throw LogbookError.invalid("This repository has no remote to publish to.") }
    return remote
  }

  func isAncestor(_ commit: String, of other: String, at directory: OwnedDirectory) throws -> Bool {
    let result = try run(["merge-base", "--is-ancestor", commit, other], at: directory)
    guard result.status <= 1 else { throw failure(result, at: directory) }
    return result.status == 0
  }
}

// MARK: Merging

public enum MergeMethod: CaseIterable, Sendable {
  case merge
  /// Makes the commits of the checked out branch again, on top of the other.
  case rebase
  /// Stages everything the other has as one change.
  case squash
}

public enum MergeOutcome: Equatable, Sendable {
  /// Nil when somebody else made a commit here in the same moment, which undoing it would take away.
  case merged(UndoableChange?)
  /// Everything is staged, with a message to start from.
  case staged(UndoableChange, message: String)
  case conflicts
}

extension RepositoryWriter {
  /// Brings the commits of another branch into the checked out one, as long as that is still `target`.
  public func merge(
    _ branch: Branch.Reference, into target: String?, by method: MergeMethod, at path: String, in workspaces: [WorkspaceRoot]
  ) throws -> MergeOutcome {
    try write(path, in: workspaces) { directory in
      try refuseBranch(otherThan: target, at: directory)
      guard let head = try head(of: directory) else { throw LogbookError.invalid("This branch has no commits to merge into yet.") }
      guard let tip = try resolve(branch.fullName, at: directory) else { throw LogbookError.invalid("\(branch.name) no longer exists.") }
      guard try !reader.hasUnmergedFiles(at: directory) else { throw LogbookError.invalid("Solve the conflicts that are here first.") }
      // Git would refuse as well, but not say that it had nothing to do with what is unfinished.
      guard try !reader.isRebasing(at: directory) else {
        throw LogbookError.invalid("A rebase is unfinished here. Finish it in the terminal, or cancel it.")
      }
      // Undoing it, or cancelling it in a conflict, couldn’t tell the two apart.
      if method == .squash, try !reader.changedPaths(["--cached"], at: directory).isEmpty {
        throw LogbookError.invalid("Something is staged already. Commit it or unstage it first.")
      }
      let current = try self.branch(of: directory)
      if method != .rebase { try refuseFilesInTheWay(of: pathsWritten(merging: tip, into: head, at: directory), at: directory) }
      switch method {
      case .merge:
        // The message is made from the short name, which can also be that of something else, such as a tag.
        let source = "\(tip)\t\t\(branch.isRemote ? "remote-tracking branch" : "branch") '\(branch.name)' of .\n"
        let message = String(decoding: try git(["fmt-merge-msg"], input: Data(source.utf8), at: directory), as: UTF8.self)
        try merging(["--no-edit", "--message", message, branch.fullName], at: directory)
      case .rebase: try rebase(head, onto: tip, named: branch.name, at: directory)
      // The user can have Git always make a commit for a merge, which doesn’t go with this.
      case .squash: try merging(["--ff", "--squash", branch.fullName], at: directory)
      }
      guard try !reader.hasUnmergedFiles(at: directory) else { return .conflicts }
      if method == .squash {
        guard try !reader.changedPaths(["--cached"], at: directory).isEmpty else {
          // Git would otherwise still take what is staged later for what it merged.
          try git(["reset", "--quiet", "--soft"], at: directory)
          throw LogbookError.invalid("This branch has all changes of \(branch.name) already.")
        }
        let tree = GitOutput.line(from: try git(["write-tree"], at: directory)) ?? ""
        return .staged(
          UndoableChange(.squashed(tree, onto: head)), message: try squashMessage(of: tip, named: branch.name, since: head, at: directory))
      }
      guard let result = try self.head(of: directory), result != head else {
        throw LogbookError.invalid("This branch has all commits of \(branch.name) already.")
      }
      let isOwn =
        try method == .rebase
        ? isRebased(from: head, to: result, at: directory) : result == tip || parents(of: result, at: directory) == [head, tip]
      guard isOwn else { return .merged(nil) }
      return .merged(UndoableChange(.moved(.init(from: head, to: result, branch: current, wasThereBefore: result == tip, broughtIn: tip))))
    }
  }

  private func merging(_ arguments: [String], at directory: OwnedDirectory) throws {
    let result = try run(["merge", "--no-overwrite-ignore"] + arguments, at: directory)
    guard result.status != 0, try !reader.hasUnmergedFiles(at: directory) else { return }
    throw failure(result, at: directory)
  }

  /// It stops at each commit that conflicts, where a merge has everything to solve at once. So Logbook only rebases when nothing conflicts.
  private func rebase(_ head: String, onto tip: String, named name: String, at directory: OwnedDirectory) throws {
    let own = ["rev-list", "--count", head, "^" + tip]
    let onlyHere = try git(own + ["--stdin", "--not", "--remotes"], input: pushedTags(at: directory), at: directory)
    guard try git(own, at: directory) == onlyHere else {
      throw LogbookError.invalid("Some commits of this branch are on a remote already, so others can have them. Merge instead.")
    }
    try refuseFilesInTheWay(ofMovingTo: tip, at: directory)
    // A commit can add a file that a later one removes again, and that Git ignores since.
    let paths = ["log", "-z", "--format=", "--name-only", "--no-renames", "--no-ext-diff", "--no-show-signature"]
    let passing = try IncomingFiles { RepositoryContentsParser.exactPaths(try git(paths + [$0, head, "^" + tip, "--"], at: directory)) }
    try refuseFilesInTheWay(of: passing, at: directory)
    try refuseFilesInTheWay(of: pathsWritten(merging: head, into: tip, at: directory), at: directory)
    // Git would leave the merge out, and with it what was changed to solve its conflicts.
    guard try git(["rev-list", "--max-count=1", "--merges", head, "^" + tip], at: directory).isEmpty else {
      throw LogbookError.invalid("This branch has a merge of its own, which a rebase would leave out. Merge instead.")
    }
    // The user can have Git move the other branches in between along, which undoing this wouldn’t move back.
    let result = try run(["-c", "rebase.updateRefs=false", "rebase", "--quiet", "--no-autosquash", tip], at: directory)
    guard result.status != 0 else { return }
    guard try reader.isRebasing(at: directory) else { throw failure(result, at: directory) }
    let conflicts = try reader.hasUnmergedFiles(at: directory)
    try git(["rebase", "--abort"], at: directory)
    guard conflicts else { throw failure(result, at: directory) }
    throw LogbookError.invalid("The commits can’t be moved onto \(name) without conflicts. Merge instead, and solve them all at once.")
  }

  /// Git notes where a rebase began, and its last step is the last thing that happened to HEAD unless somebody made a commit since.
  private func isRebased(from head: String, to result: String, at directory: OwnedDirectory) throws -> Bool {
    let last = GitOutput.line(
      from: try git(["log", "--walk-reflogs", "--max-count=1", "--no-show-signature", "--format=%H %gs"], at: directory))
    return try resolve("ORIG_HEAD", at: directory) == head && last?.hasPrefix(result + " rebase") == true
  }

  private func squashMessage(of tip: String, named name: String, since head: String, at directory: OwnedDirectory) throws -> String {
    let output = try git(["log", "--reverse", "--no-show-signature", "--format=%s", "--max-count=100", tip, "^" + head], at: directory)
    let subjects = String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
    return subjects.count == 1 ? subjects[0] : "Merge \(name)\n\n" + subjects.map { "- \($0)" }.joined(separator: "\n")
  }

  /// Goes back to before a merge, or something like it, that isn’t committed yet. Between two of several commits, it only forgets the rest.
  public func cancel(_ unfinished: UnfinishedMerge, at path: String, in workspaces: [WorkspaceRoot]) throws {
    _ = try write(path, in: workspaces) { directory in
      guard try reader.unfinishedMerge(at: directory) == unfinished else {
        throw LogbookError.invalid("What is unfinished here has changed in the meantime. Look at it again first.")
      }
      // The commits that were made stay, so no file changes.
      if unfinished.isBetweenCommits {
        try git([unfinished.kind == .revert ? "revert" : "cherry-pick", "--quit"], at: directory)
        return
      }
      if let other = try otherWork(besides: unfinished.kind, at: directory) {
        let advice = unfinished.kind == .rebase ? "Discard them, or finish the rebase in the terminal" : "Unstage them first"
        throw LogbookError.invalid("\(other) has other changes, which would be lost as well. \(advice).")
      }
      if let start = try start(of: unfinished, at: directory) {
        try refuseFilesInTheWay(of: files(of: start, at: directory), at: directory)
      }
      switch unfinished.kind {
      case .merge: try git(["merge", "--abort"], at: directory)
      case .cherryPick: try git(["cherry-pick", "--abort"], at: directory)
      case .revert: try git(["revert", "--abort"], at: directory)
      case .rebase: try git(["rebase", "--abort"], at: directory)
      case .squash: try git(["reset", "--quiet", "--merge"], at: directory)
      }
    }
  }

  /// The commit that Git goes back to when this is cancelled.
  private func start(of unfinished: UnfinishedMerge, at directory: OwnedDirectory) throws -> String? {
    let start: String? =
      switch unfinished.kind {
      case .merge, .squash: nil
      case .cherryPick, .revert: try reader.commit(in: "sequencer/head", of: reader.gitDirectory(of: directory))
      case .rebase: unfinished.commit
      }
    return try start ?? head(of: directory)
  }

  func moveBack(_ change: BranchMove, in directory: OwnedDirectory) throws {
    guard try head(of: directory) == change.to, try branch(of: directory) == change.branch else {
      throw LogbookError.invalid("Another commit is checked out by now, so this can’t be undone.")
    }
    guard try change.wasThereBefore || !isOnRemote(change.to, at: directory) else {
      throw LogbookError.invalid("The result is on a remote already, so others can have it.")
    }
    guard try isOnBranch(change.broughtIn, besides: change.branch, at: directory) else {
      throw LogbookError.invalid("The branch that this brought in is gone, so undoing it would lose its commits.")
    }
    try restore(change.from, from: change.to, at: directory)
    do { try git(["update-ref", "-m", "reset: undo", "HEAD", change.from, change.to], at: directory) } catch {
      try? restore(change.to, from: change.from, at: directory)
      throw error
    }
  }

  /// Whether another branch has this commit, here or on a remote, or a tag does.
  private func isOnBranch(_ commit: String, besides branch: String?, at directory: OwnedDirectory) throws -> Bool {
    let names = try git(
      ["for-each-ref", "--contains=" + commit, "--format=%(refname)", "refs/heads", "refs/remotes", "refs/tags"], at: directory)
    return names.split(separator: UInt8(ascii: "\n")).contains { Data($0) != branch.map { Data($0.utf8) } }
  }

  func unsquash(_ tree: String, onto head: String, in directory: OwnedDirectory) throws {
    guard try self.head(of: directory) == head, GitOutput.line(from: try git(["write-tree"], at: directory)) == tree else {
      throw LogbookError.invalid("What is staged has changed since, so this can’t be undone.")
    }
    try restore(head, from: tree, at: directory)
    // Git would otherwise still take what is staged later for what it merged.
    try git(["reset", "--quiet", "--soft"], at: directory)
  }

  /// Has the folder and the index go from one commit or tree to another. Other changes, staged or not, stay as they are. When they are in a
  /// file that would change, nothing happens.
  private func restore(_ tree: String, from current: String, at directory: OwnedDirectory) throws {
    try refuseFilesInTheWay(ofChangesIn: [current, tree], at: directory)
    try refresh(directory)
    let result = try run(["read-tree", "-m", "-u", current, tree], at: directory)
    guard result.status != 0 else { return }
    if let path = String(decoding: result.standardError, as: UTF8.self).firstMatch(of: /Entry '(.+)' (?:not uptodate|would be)/)?.1 {
      throw LogbookError.invalid("\(path) has changed since, so this can’t be undone.")
    }
    throw failure(result, at: directory)
  }
}
