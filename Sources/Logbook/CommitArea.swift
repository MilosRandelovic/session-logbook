import LogbookCore
import SwiftUI

/// Where a commit is written: its message, how much of the changes it has, and the button that makes it.
struct CommitArea: View {
  let editor: CheckoutEditor
  let checkout: CheckoutEntry
  let contents: ChangesBrowser.Contents
  let protection: BranchProtection?
  let workspaces: [WorkspaceRoot]

  private var state: CheckoutEditor.Checkout { editor[checkout.id] }
  private var stagedCount: Int { contents.files.count(where: \.isStaged) }
  private var isMerging: Bool { contents.isMergedByGit }
  /// A merge has something to commit even when no file is different.
  private var hasSomething: Bool { stagedCount > 0 || state.isAmending || isMerging }

  var body: some View {
    VStack(spacing: 10) {
      message
      HStack(spacing: 14) {
        Text(progress).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).accessibilityIdentifier("staged-count")
        Spacer()
        if state.isWorking { ProgressView().controlSize(.small) }
        // Git only amends when nothing else is going on.
        if !isMerging {
          Toggle(
            "Amend Last Commit",
            isOn: Binding(
              get: { state.isAmending },
              set: {
                if $0 { editor.amend(checkout.status.head, in: checkout.id, of: workspaces) } else { editor.stopAmending(in: checkout.id) }
              })
          ).toggleStyle(.checkbox).disabled(state.isWorking || !checkout.status.canAmend && !state.isAmending).help(
            checkout.status.amendExplanation
          ).accessibilityIdentifier("amend")
        }
        Button(contents.unfinished?.commitTitle ?? "Commit") {
          editor.commit(on: checkout.status.branch, protection: protection, in: checkout.id, of: workspaces)
        }.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).disabled(
          !state.hasMessage || state.isWorking || contents.conflictCount > 0 || !hasSomething
        ).accessibilityIdentifier("commit")
      }
    }.padding(.horizontal, 14).padding(.vertical, 12).onChange(of: contents, initial: true) {
      // A list that was read before the last action doesn’t have the merge which that action began.
      if contents.edits == state.revision { editor.suggest(contents.unfinished, in: checkout.id) }
    }.onChange(of: isMerging, initial: true) { if isMerging { editor.stopAmending(in: checkout.id) } }
  }

  private var progress: String {
    let conflicts = contents.files.filter { $0.kind == .conflicted }
    guard conflicts.isEmpty else {
      return "Solve \(conflicts.count == 1 ? conflicts[0].name : conflicts.count.counted("file")) to \(isMerging ? "finish" : "commit")"
    }
    // One that was staged in part, or changed since, is in both lists.
    let partly = Set(contents.staged.map(\.path)).intersection(contents.unstaged.map(\.path)).count
    return "\(stagedCount) of \(contents.files.pathCount.counted("file")) staged\(partly == 0 ? "" : ", \(partly) only in part")"
  }

  private var message: some View {
    TextEditor(text: Binding(get: { state.message }, set: { editor[checkout.id].message = $0 })).font(.body).scrollContentBackground(
      .hidden
    ).frame(height: 52).padding(.horizontal, 5).padding(.vertical, 7).overlay(alignment: .topLeading) {
      if state.message.isEmpty {
        Text("Describe the commit").foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.vertical, 7).allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7)).overlay {
      RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor))
    }.accessibilityLabel("Commit message").accessibilityIdentifier("commit-message")
  }
}

extension CheckoutStatus {
  /// A commit that is known to be on a remote, or to be the one that the branch began from, stays as it is.
  var canAmend: Bool { hasCommits && (upstream.map { $0.isGone || $0.ahead > 0 } ?? true) && aheadOfDefault != 0 }

  var amendExplanation: String {
    guard hasCommits else { return "There is no commit yet" }
    return canAmend
      ? "Put what is staged into the last commit" : "A remote or the default branch has the last commit already, so others can have it"
  }
}

private extension UnfinishedMerge {
  var commitTitle: String {
    switch kind {
    case .merge: "Commit Merge"
    case .cherryPick, .revert, .rebase, .squash: "Commit"
    }
  }
}
