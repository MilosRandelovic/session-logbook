import LogbookCore
import SwiftUI

/// Where a commit is written: its message, how much of the changes it has, and the button that makes it.
struct CommitArea: View {
  let editor: CheckoutEditor
  let checkout: CheckoutEntry
  let contents: ChangesBrowser.Contents
  /// The checked out branch, when the configuration protects it.
  let protectedBranch: String?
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
            checkout.status.canAmend
              ? "Put what is staged into the last commit" : "The last commit isn’t only on this branch, so others can have it"
          ).accessibilityIdentifier("amend")
        }
        Button(contents.unfinished?.commitTitle ?? "Commit") {
          editor.commit(on: checkout.status.branch, onProtected: protectedBranch, in: checkout.id, of: workspaces)
        }.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).disabled(
          !state.hasMessage || state.isWorking || contents.conflictCount > 0 || !hasSomething
        ).accessibilityIdentifier("commit")
      }
    }.padding(.horizontal, 14).padding(.vertical, 12).onChange(of: contents.unfinished?.message, initial: true) { last, message in
      if last != nil || message != nil { editor.suggest(message, in: checkout.id) }
    }.onChange(of: isMerging, initial: true) { if isMerging { editor.stopAmending(in: checkout.id) } }
  }

  private var progress: String {
    let conflicts = contents.files.filter { $0.kind == .conflicted }
    guard conflicts.isEmpty else {
      return "Solve \(conflicts.count == 1 ? conflicts[0].name : conflicts.count.counted("file")) to \(isMerging ? "finish" : "commit")"
    }
    return "\(stagedCount) of \(Set(contents.files.map(\.path)).count.counted("file")) staged"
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
  /// A commit that is on a remote or another branch as well stays as it is, because others can have it.
  var canAmend: Bool { hasCommits && (upstream.map { $0.isGone || $0.ahead > 0 } ?? true) && aheadOfDefault != 0 }
}

private extension UnfinishedMerge {
  var commitTitle: String {
    switch kind {
    case .merge: "Commit Merge"
    case .cherryPick, .revert, .rebase, .squash: "Commit"
    }
  }
}

/// What Git or a hook said when something didn’t work.
struct FailureNote: View {
  let text: String
  let dismiss: () -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
      // A hook can have a lot to say.
      if text.count > 600 || text.count(where: \.isNewline) > 7 { ScrollView { message }.frame(height: 140) } else { message }
      Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        .accessibilityIdentifier("dismiss-failure")
    }.padding(10).background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
  }

  private var message: some View {
    Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).fixedSize(
      horizontal: false, vertical: true
    ).accessibilityIdentifier("edit-failure")
  }
}

/// Says what was just done, and offers to undo it.
struct AnnouncementBar: View {
  let editor: CheckoutEditor
  let path: String
  let workspaces: [WorkspaceRoot]

  var body: some View {
    if let announcement = editor[path].announcement {
      HStack(spacing: 12) {
        Image(systemName: announcement.step == nil ? "checkmark" : "arrow.uturn.backward").foregroundStyle(.secondary).accessibilityHidden(
          true)
        Text(announcement.text).lineLimit(1).truncationMode(.middle)
        if announcement.step != nil {
          Button {
            editor.undo(in: path, of: workspaces)
          } label: {
            Text("Undo \(Text("⌘Z").foregroundStyle(.secondary))")
          }.disabled(editor[path].isWorking).accessibilityLabel("Undo").accessibilityIdentifier("undo")
        }
      }.padding(.leading, 14).padding(.trailing, 8).frame(height: 40).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)) }.shadow(
          color: .black.opacity(0.14), radius: 10, y: 3
        ).accessibilityElement(children: .contain).accessibilityIdentifier("announcement").task(id: announcement) {
          // ⌘Z still undoes it after this.
          try? await Task.sleep(for: .seconds(12))
          if !Task.isCancelled { editor.dismiss(announcement, in: path) }
        }
    }
  }
}
