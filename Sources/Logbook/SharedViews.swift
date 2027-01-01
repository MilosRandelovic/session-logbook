import LogbookCore
import SwiftUI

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

/// A line of text in which what is looked for is marked.
struct MarkedText: View {
  let text: String
  var language: CodeLanguage?
  @Environment(\.searchedText) private var searchedText

  var body: some View {
    // A text without anything in it has no height.
    Text(text.isEmpty ? AttributedString(" ") : AttributedString(code: text, in: language).marking(searchedText))
  }
}

/// A short word about a row, in color.
struct BadgeCapsule: View {
  var symbol: String?
  let text: String
  let color: Color

  var body: some View {
    HStack(spacing: 2) {
      if let symbol { Image(systemName: symbol).imageScale(.small) }
      Text(text)
    }.font(.caption).fontWeight(.semibold).foregroundStyle(color).padding(.horizontal, 6).padding(.vertical, 2).background(
      color.opacity(0.14), in: Capsule())
  }
}

/// What a row of a form is about, in front of it.
struct FormLabel: View {
  let text: String

  init(_ text: String) { self.text = text }

  var body: some View { Text(text).foregroundStyle(.secondary).gridColumnAlignment(.trailing) }
}

/// Why there is nothing to show, in the middle of where it would be.
struct CenteredNote: View {
  let text: String

  init(_ text: String) { self.text = text }

  var body: some View { Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}
