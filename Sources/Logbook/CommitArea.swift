import LogbookCore
import SwiftUI

/// Where a commit is written: its message, how much of the changes it has, and the button that makes it.
struct CommitArea: View {
  let editor: CheckoutEditor
  let checkout: CheckoutEntry
  let files: [ChangedFile]
  let workspaces: [WorkspaceRoot]

  private var state: CheckoutEditor.Checkout { editor[checkout.id] }
  private var stagedCount: Int { files.count(where: \.isStaged) }
  /// A commit that is on a remote stays as it is, because others can have it.
  private var canAmend: Bool { checkout.status.hasCommits && checkout.status.upstream?.ahead != 0 }

  var body: some View {
    VStack(spacing: 10) {
      message
      HStack(spacing: 14) {
        Text("\(stagedCount) of \(Set(files.map(\.path)).count.counted("file")) staged").foregroundStyle(.secondary)
          .accessibilityIdentifier("staged-count")
        Spacer()
        if state.isWorking { ProgressView().controlSize(.small) }
        Toggle(
          "Amend Last Commit",
          isOn: Binding(get: { state.isAmending }, set: { editor.amend($0, last: checkout.status.head, in: checkout.id, of: workspaces) })
        ).toggleStyle(.checkbox).disabled(!canAmend && !state.isAmending).help(
          canAmend ? "Put what is staged into the last commit" : "The last commit is on the remote already, so others can have it"
        ).accessibilityIdentifier("amend")
        Button("Commit") { editor.perform(.commit, in: checkout.id, of: workspaces) }.buttonStyle(.borderedProminent).keyboardShortcut(
          .return, modifiers: .command
        ).disabled(!state.hasMessage || state.isWorking || (stagedCount == 0 && !state.isAmending)).accessibilityIdentifier("commit")
      }
    }.padding(.horizontal, 14).padding(.vertical, 12)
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
