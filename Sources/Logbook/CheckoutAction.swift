import Foundation
import LogbookCore

/// Something the user does to a checkout, or through it to its repository.
enum CheckoutAction: Equatable, Sendable {
  case stage([ChangedFile])
  case unstage([ChangedFile])
  case discard([ChangedFile])
  /// Stages some lines of a hunk, or unstages them when the file is a staged one.
  case moveLines(Set<Int>, of: FileDifference.Hunk, in: ChangedFile)
  case discardLines(Set<Int>, of: FileDifference.Hunk, in: ChangedFile)
  /// With the commit that it replaces, when it amends one, and the branch that the user saw.
  case commit(String, amending: String?, on: String?)

  case fetch
  case pull
  /// A branch to the one that it follows, or to a new one of the same name when there is none.
  case push(String, to: String?)
  /// Finds out what is new on the remotes before the default branch is merged.
  case update
  case merge(Branch.Reference, into: String?, by: MergeMethod)
  case cancel(UnfinishedMerge)
  case solve(FileConflict.Part, with: ConflictChoice, in: ChangedFile)
  case choose(FileConflict.Side, for: ChangedFile)

  case stash(String)
  case apply(Stash, deleting: Bool)
  case delete(Stash)
  case createBranch(String, from: Branch.Reference, BranchDestination)
  case checkOut(String, BranchDestination)

  /// On a commit. It is also sent to a remote when one is named.
  case createTag(String, message: String, on: String, pushingTo: String?)
  case pushTag(Tag.Reference, to: String)
  /// Deletes it here only.
  case deleteTag(Tag.Reference)
  /// Takes over what it stands for on the main remote.
  case replaceTag(Tag.Reference, with: String)

  case setRemote(String)
  /// Gets the repository that belongs at this path.
  case clone(String)
}

extension CheckoutAction {
  /// What an action has led to.
  struct Outcome: Sendable {
    var change: UndoableChange?
    /// Said when the lists don’t show it.
    var text: String?
    /// Could still be pushed after what was done.
    var tagOnlyHere: CheckoutEditor.TagOnlyHere?
    /// Done right after this.
    var next: CheckoutAction?
    /// What was done to commits before can’t be undone any more.
    var endsSteps = false
    /// For the next commit, unless one is begun.
    var message: String?
    /// The user has to say how something is to be merged.
    var merge: CheckoutEditor.MergeRequest?
    /// What comes next is in File Status.
    var continuesInFiles = false
  }

  /// As the Edit menu calls it.
  var name: String {
    switch self {
    case .stage: "Stage"
    case .unstage: "Unstage"
    case .moveLines(_, _, let file): file.isStaged ? "Unstage" : "Stage"
    case .discard, .discardLines: "Discard"
    case .commit: "Commit"
    case .fetch: "Fetch"
    case .pull: "Pull"
    case .push(_, let upstream): upstream == nil ? "Publish" : "Push"
    case .update: "Update"
    case .merge: "Merge"
    case .cancel: "Cancel Merge"
    case .solve, .choose: "Solve Conflict"
    case .stash: "Stash"
    case .apply: "Apply Stash"
    case .delete: "Delete Stash"
    case .createBranch: "Create Branch"
    case .checkOut: "Check Out"
    case .createTag: "Create Tag"
    case .pushTag: "Push Tag"
    case .deleteTag: "Delete Tag"
    case .replaceTag: "Change Tag"
    case .setRemote: "Change Remote"
    case .clone: "Clone"
    }
  }

  /// Staging moves a file from one list to the other, which is no news to the rest of the window.
  var changesCounts: Bool {
    switch self {
    case .stage, .unstage, .moveLines: false
    default: true
    }
  }

  /// Whether another commit can be the last one afterwards.
  var movesBranch: Bool {
    switch self {
    case .commit, .pull, .merge, .createBranch(_, _, .here), .checkOut(_, .here): true
    default: false
    }
  }

  func carryOut(with writer: RepositoryWriter, at path: String, in workspaces: [WorkspaceRoot]) throws -> Outcome {
    switch self {
    case .stage(let files): return Outcome(change: try writer.stage(files, at: path, in: workspaces))
    case .unstage(let files): return Outcome(change: try writer.unstage(files, at: path, in: workspaces))
    case .moveLines(let lines, let hunk, let file):
      return Outcome(change: try writer.moveLines(lines, of: hunk, in: file, at: path, in: workspaces))
    case .discard(let files):
      let change = try writer.discard(files, at: path, in: workspaces)
      return Outcome(change: change, text: "Discarded " + (files.count == 1 ? files[0].name : files.count.counted("file")))
    case .discardLines(let lines, let hunk, let file):
      let count = lines.filter { hunk.lines.indices.contains($0) && hunk.lines[$0].kind != .context }.count
      let change = try writer.discardLines(lines, of: hunk, in: file, at: path, in: workspaces)
      return Outcome(change: change, text: "Discarded \(count.counted("line")) in \(file.name)")
    case .commit(let message, let last, let branch):
      let change = try writer.commit(message, amending: last, on: branch, at: path, in: workspaces)
      let subject = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
      // Nothing before a merge can be undone after it.
      return Outcome(change: change, text: last != nil ? "Changed the last commit" : "Committed “\(subject)”", endsSteps: change == nil)

    case .fetch:
      try writer.fetch(at: path, in: workspaces)
      return Outcome(text: "Fetched what is new")
    case .pull:
      switch try writer.pull(at: path, in: workspaces) {
      case .upToDate: return Outcome(text: "Nothing new to pull")
      case .moved(let change): return Outcome(change: change, text: "Pulled the newest commits", endsSteps: change == nil)
      case .diverged(let upstream): return Outcome(merge: .branch(upstream))
      }
    case .push(let branch, let upstream):
      let pushed = try writer.push(branch, publishing: upstream == nil, at: path, in: workspaces)
      guard let tag = pushed.tagsOnlyHere.first else {
        return Outcome(text: upstream.map { "Pushed to \($0)" } ?? "Published \(branch)", endsSteps: true)
      }
      return Outcome(
        text: "Pushed \(pushed.commits.counted("commit")).",
        tagOnlyHere: .init(tag: tag, remote: pushed.remote, others: pushed.tagsOnlyHere.count - 1), endsSteps: true)
    case .update:
      try writer.fetch(at: path, in: workspaces)
      return Outcome(merge: .defaultBranch)
    case .merge(let branch, let target, let method):
      switch try writer.merge(branch, into: target, by: method, at: path, in: workspaces) {
      case .merged(let change):
        return Outcome(change: change, text: "\(method == .rebase ? "Rebased onto" : "Merged") \(branch.name)", endsSteps: change == nil)
      case .staged(let change, let message):
        return Outcome(change: change, text: "Staged the changes of \(branch.name)", message: message, continuesInFiles: true)
      case .conflicts: return Outcome(endsSteps: true, continuesInFiles: true)
      }
    case .cancel(let unfinished):
      try writer.cancel(unfinished, at: path, in: workspaces)
      return Outcome(
        text: unfinished.isBetweenCommits
          ? "Left out the other \(unfinished.remaining.counted("commit"))" : "Back to before the \(unfinished.kind.noun)", endsSteps: true)
    case .solve(let part, let choice, let file):
      return Outcome(change: try writer.solve(part, with: choice, in: file, at: path, in: workspaces))
    case .choose(let side, let file): return Outcome(change: try writer.choose(side, for: file, at: path, in: workspaces))

    case .stash(let message): return Outcome(change: try writer.stash(message, at: path, in: workspaces), text: "Put the changes aside")
    case .apply(let stash, let deleting):
      let isApplied = try writer.apply(stash, deleting: deleting, at: path, in: workspaces) == .applied
      return Outcome(
        text: isApplied ? "Applied “\(stash.message)”" : "“\(stash.message)” has conflicts, and is kept", endsSteps: true,
        continuesInFiles: true)
    case .delete(let stash): return Outcome(change: try writer.delete(stash, at: path, in: workspaces), text: "Deleted “\(stash.message)”")
    case .createBranch(let name, let start, let destination):
      try writer.createBranch(name, from: start, checkedOut: destination, at: path, in: workspaces)
      return Outcome(text: "Created \(name)", endsSteps: destination == .here)
    case .checkOut(let name, let destination):
      try writer.checkOut(name, destination, at: path, in: workspaces)
      return Outcome(text: "Checked out \(name)", endsSteps: destination == .here)
    case .createTag(let name, let message, let commit, let remote):
      let change = try writer.createTag(name, message: message, on: commit, at: path, in: workspaces)
      let next = change.createdTag.flatMap { tag in remote.map { CheckoutAction.pushTag(tag, to: $0) } }
      return Outcome(change: change, text: "Created \(name)", next: next)
    case .pushTag(let tag, let remote):
      try writer.push(tag, to: remote, at: path, in: workspaces)
      return Outcome(text: "Pushed \(tag.name) to \(remote)")
    case .deleteTag(let tag): return Outcome(change: try writer.delete(tag, at: path, in: workspaces), text: "Deleted \(tag.name)")
    case .replaceTag(let tag, let object):
      return Outcome(change: try writer.replace(tag, with: object, at: path, in: workspaces), text: "Changed \(tag.name)")
    case .setRemote(let address):
      return Outcome(change: try writer.setRemote(address, at: path, in: workspaces), text: "Changed the remote")
    case .clone(let address):
      try writer.clone(address, to: path, in: workspaces)
      return Outcome(text: "Cloned \(URL(fileURLWithPath: path).lastPathComponent)")
    }
  }
}

extension CheckoutAction {
  struct Question: Equatable, Sendable {
    let title: String
    let explanation: String
    let confirm: String
    let cancel: String
    var isDestructive = false
  }

  /// Nil for something that doesn’t need to be asked about. What can be undone is only asked about when it concerns a protected branch.
  func question(about protection: BranchProtection?) -> Question? {
    switch self {
    case .commit:
      return protection.map {
        Question(title: $0.reason, explanation: "Commit to it all the same?", confirm: "Commit Anyway", cancel: "Cancel")
      }
    case .push(let branch, let upstream):
      return protection.map {
        Question(title: $0.reason, explanation: "Push to \(upstream ?? branch) all the same?", confirm: "Push Anyway", cancel: "Cancel")
      }
    case .pushTag(let tag, let remote):
      return Question(
        title: "Push \(tag.name) to \(remote)?",
        explanation: "In some repositories a new tag starts a release. Logbook can’t take a pushed tag back.", confirm: "Push Tag",
        cancel: "Cancel")
    case .cancel(let unfinished):
      let noun = unfinished.kind.noun
      return Question(
        title: "Cancel the \(noun)?",
        explanation: unfinished.isBetweenCommits
          ? "The commits that are made stay. Git forgets the \(unfinished.remaining.counted("commit")) that it still has to do."
          : "The files go back to how they were before it. What you solved since then is lost, and can’t be brought back.",
        confirm: "Cancel \(noun.capitalized)", cancel: "Keep It", isDestructive: true)
    default: return nil
    }
  }
}

/// Why something should not happen to a branch without a question.
enum BranchProtection: Equatable {
  case protected(_ branch: String)
  /// The configuration file couldn’t be read since Logbook was opened.
  case unknown(_ branch: String)

  var reason: String {
    switch self {
    case .protected(let branch): "\(branch) is protected in config.yml."
    case .unknown(let branch): "\(branch) may be protected, but config.yml couldn’t be read."
    }
  }
}

extension UnfinishedMerge.Kind {
  var noun: String {
    switch self {
    case .merge, .squash: "merge"
    case .cherryPick: "cherry-pick"
    case .revert: "revert"
    case .rebase: "rebase"
    }
  }
}
