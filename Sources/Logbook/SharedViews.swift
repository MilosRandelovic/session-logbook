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
        Image(systemName: announcement.symbol).foregroundStyle(.secondary).accessibilityHidden(true)
        announcement.message.lineLimit(1).truncationMode(.middle)
        if announcement.step != nil {
          Button {
            editor.undo(in: path, of: workspaces)
          } label: {
            Text("Undo \(Text("⌘Z").foregroundStyle(.secondary))")
          }.disabled(editor[path].isWorking).accessibilityLabel("Undo").accessibilityIdentifier("undo")
        }
        if let left = announcement.tagOnlyHere, left.others == 0 {
          Button("Push Tag…") { editor.request(.pushTag(left.tag, to: left.remote), protection: nil, in: path, of: workspaces) }.disabled(
            editor[path].isWorking
          ).accessibilityIdentifier("push-tag-left")
        }
      }.padding(.leading, 14).padding(.trailing, 8).frame(height: 40).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)) }.shadow(
          color: .black.opacity(0.14), radius: 10, y: 3
        ).accessibilityElement(children: .contain).accessibilityIdentifier("announcement").task(id: announcement) {
          await editor.dismissLater(announcement, in: path)
        }
    }
  }
}

private extension CheckoutEditor.Announcement {
  var symbol: String { tagOnlyHere != nil ? "tag" : step == nil ? "checkmark" : "arrow.uturn.backward" }

  var message: Text {
    guard let tagOnlyHere else { return Text(text) }
    let name = Text(tagOnlyHere.tag.name).bold()
    return tagOnlyHere.others == 0
      ? Text("\(text) \(name) is still only here.")
      : Text("\(text) \(name) and \(tagOnlyHere.others.counted("other tag")) are still only here.")
  }
}

extension String {
  /// As much of a line as is worth showing. One in a file that a program made can have millions of characters, which take seconds to lay out.
  var shownLine: String {
    let limit = 2_000
    guard utf8.count > limit, let end = index(startIndex, offsetBy: limit, limitedBy: endIndex), end < endIndex else { return self }
    return self[..<end] + "…"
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

/// In the place of something that is being read. It only shows up when that takes a while, because most is there at once.
struct LoadingMark: View {
  @State private var isShown = false

  var body: some View {
    ProgressView().controlSize(.small).opacity(isShown ? 1 : 0).frame(maxWidth: .infinity, maxHeight: .infinity).onAppear {
      withAnimation(.easeIn(duration: 0.2).delay(0.5)) { isShown = true }
    }.accessibilityLabel("Loading")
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

extension View {
  func pointingHandCursor() -> some View { cursor(.pointingHand) }

  /// Shows this pointer over a view, and the one from before again when the view goes away under it.
  func cursor(_ cursor: NSCursor) -> some View { modifier(CursorModifier(cursor: cursor)) }
}

private struct CursorModifier: ViewModifier {
  let cursor: NSCursor
  @State private var isActive = false

  func body(content: Content) -> some View {
    content.onContinuousHover { phase in
      switch phase {
      case .active:
        guard !isActive else { return }
        cursor.push()
        isActive = true
      case .ended: resetCursor()
      }
    }.onDisappear(perform: resetCursor)
  }

  private func resetCursor() {
    guard isActive else { return }
    NSCursor.pop()
    isActive = false
  }
}
