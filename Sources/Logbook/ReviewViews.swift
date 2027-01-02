import AppKit
import LogbookCore
import SwiftUI

/// The review of a branch, for the views that show what it changes.
@MainActor struct Review {
  let model: ReviewModel
  let subject: ReviewSubject

  var comments: [ReviewComment] { model.comments(on: subject) }
  var drafts: [ReviewComment] { comments.filter { $0.sentAt == nil } }
}

/// Who asked for the review, what wasn’t sent yet, and what ends it.
struct ReviewBar: View {
  let review: Review
  /// Open claims on the branch.
  let claims: [WorkItem]
  let date: Date
  /// Nil where there is nothing to run.
  let runChecks: (() -> Void)?

  private var request: ReviewRequest? { review.model.openRequest(of: claims) }
  private var recipient: WorkItem? { review.model.recipient(among: claims, at: date) }

  var body: some View {
    let (drafts, request, recipient) = (review.drafts, request, recipient)
    let unfinishedCount = review.model.unfinishedCount(on: review.subject)
    if request != nil || !drafts.isEmpty {
      HStack(spacing: 10) {
        if let recipient { HarnessMark(harness: recipient.harness, size: 20).accessibilityHidden(true) }
        VStack(alignment: .leading, spacing: 1) {
          summary(drafts.count, unfinishedCount, request, recipient).lineLimit(1).truncationMode(.tail).accessibilityIdentifier(
            "review-summary")
          if let note = note(request, recipient) {
            Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(note).accessibilityIdentifier("review-note")
          }
        }
        Spacer(minLength: 8)
        if review.model.isSending { ProgressView().controlSize(.small) }
        if let runChecks {
          Button("Run Checks", systemImage: "checkmark", action: runChecks).fixedSize().accessibilityIdentifier("review-run-checks")
        }
        end(drafts, request, recipient).disabled(review.model.isSending).fixedSize()
      }.padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 48)
      Divider()
    }
  }

  private func summary(_ count: Int, _ unfinishedCount: Int, _ request: ReviewRequest?, _ recipient: WorkItem?) -> Text {
    // One that isn’t added yet stays in its editor, and would be missed here.
    let drafts = [
      count == 0 ? nil : "\(count.counted("comment")) not sent yet.",
      unfinishedCount == 0 ? nil : "\(unfinishedCount) still being written.",
    ].compactMap(\.self).joined(separator: " ")
    guard let request, let recipient else { return Text(drafts) }
    let asked = Text(recipient.harness.displayHarnessName).fontWeight(.semibold)
    return Text("\(asked) asked for a review \(request.requestedAt.briefly(at: date)). \(drafts)")
  }

  /// What to look at, or else how the comments get to the session.
  private func note(_ request: ReviewRequest?, _ recipient: WorkItem?) -> String? {
    if let note = request?.note { return note }
    guard let recipient else { return "No session works on this branch. You can copy the comments and give them to one." }
    guard !review.model.reachable.contains(recipient.id) else { return nil }
    return "Its inbox isn’t open, so \(recipient.harness.displayHarnessName) finds your comments when it reads the review."
  }

  @ViewBuilder private func end(_ drafts: [ReviewComment], _ request: ReviewRequest?, _ recipient: WorkItem?) -> some View {
    if let recipient {
      Button(drafts.isEmpty ? "Finish Without Comments" : "Send \(drafts.count.counted("Comment"))") {
        review.model.send(review.subject, to: recipient)
      }.buttonStyle(.borderedProminent).help("Tell \(recipient.harness.displayHarnessName) that you are done").accessibilityIdentifier(
        "send-review")
    } else {
      Button("Copy \(drafts.count.counted("Comment"))") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(drafts.inReadingOrder.map { ReviewMessage.quoted($0) }.joined(separator: "\n\n"), forType: .string)
      }.accessibilityIdentifier("copy-review")
    }
  }
}

/// The comments on a branch, those that are still to be solved first.
struct CommentList: View {
  let review: Review
  /// The files the branch changes now.
  let paths: Set<String>
  let select: (_ comment: ReviewComment) -> Void

  var body: some View {
    let comments = review.comments.inReadingOrder
    ForEach(comments.filter { !$0.isSolved } + comments.filter(\.isSolved)) { comment in
      let state = comment.state(isChanged: paths.contains(comment.position.path))
      Button {
        select(comment)
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          Text(comment.text).lineLimit(1)
          Text(state).font(.callout).foregroundStyle(comment.stateColor).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6).padding(.vertical, 5).background(
          review.model.pickedComment == comment.id ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6)
        ).contentShape(Rectangle())
      }.buttonStyle(.plain).help([comment.position.path, comment.text, comment.answer?.text].compactMap(\.self).joined(separator: "\n\n"))
        .accessibilityLabel(comment.text).accessibilityValue(state).accessibilityIdentifier("comment-\(comment.id)").contextMenu {
          Button("Delete…") { review.model.deletion = comment }
        }
    }
  }
}

extension View {
  /// Asks before a comment goes, because nothing brings it back.
  func confirmsDeletion(in model: ReviewModel) -> some View {
    confirmationDialog(
      "Delete this comment?", isPresented: Binding(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }),
      presenting: model.deletion
    ) { comment in
      Button("Delete", role: .destructive) { model.delete(comment) }.accessibilityIdentifier("confirm-delete-comment")
      Button("Cancel", role: .cancel) {}
    } message: {
      Text($0.sentAt == nil ? $0.text : "\($0.text)\n\nIts session can no longer read or answer it. A message that it got already stays.")
    }
  }
}

extension ReviewComment {
  /// How far it is, in a few words.
  func state(isChanged: Bool = true) -> String {
    let whereabouts = isChanged ? "line \(position.line)" : "its file is no longer changed"
    guard let answer else { return "\(sentAt == nil ? "Not sent" : "Sent"), \(whereabouts)" }
    let name = answer.harness.displayHarnessName
    guard answer.isSolved else { return "Answered by \(name), \(whereabouts)" }
    return "Solved by \(name)" + (answer.commit.map { " in \($0.prefix(7))" } ?? "")
  }

  var stateColor: Color { isSolved ? .green : sentAt == nil ? .orange : .secondary }
}

/// A comment under the line it is about.
struct CommentCard: View {
  let comment: ReviewComment
  let review: Review
  /// Its line isn’t there any more, so the card says what it was.
  let isApart: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 12) {
        Text("You").fontWeight(.semibold)
        Spacer()
        if comment.answer == nil { Text(comment.sentAt == nil ? "Not sent" : "Sent").foregroundStyle(comment.stateColor) }
        if comment.sentAt == nil {
          Button("Edit") { review.model.edit(.existing(comment.id), text: comment.text) }.accessibilityIdentifier("edit-\(comment.id)")
        }
        Button("Delete…") { review.model.deletion = comment }.accessibilityIdentifier("delete-\(comment.id)")
      }.buttonStyle(.link).font(.callout)
      if isApart {
        Text("Line \(comment.position.line) has changed since. It was:").font(.callout).foregroundStyle(.secondary)
        Text(comment.position.code).font(.callout.monospaced()).lineLimit(3)
      }
      Text(comment.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      if let answer = comment.answer {
        Divider()
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          HarnessMark(harness: answer.harness, size: 16)
          if answer.isSolved {
            Text("Solved\(answer.commit.map { " in \($0.prefix(7))" } ?? "")").foregroundStyle(.green).textSelection(.enabled)
          }
          if let text = answer.text { Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).reviewBox(
      Color(nsColor: .separatorColor), background: Color(nsColor: .textBackgroundColor)
    ).accessibilityElement(children: .contain).accessibilityIdentifier("card-\(comment.id)")
  }
}

/// Where a comment is written.
struct CommentEditor: View {
  let editor: ReviewModel.Editor
  let model: ReviewModel
  /// The editor that is typed in, which the lines around it have to leave the keys to.
  let focus: FocusState<ReviewModel.Editor?>.Binding

  private var isFocused: Bool { focus.wrappedValue == editor }
  private var text: String { model.texts[editor] ?? "" }
  private var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  private var isSaving: Bool { model.saving.contains(editor) }
  private var isNew: Bool { if case .new = editor { true } else { false } }

  var body: some View {
    VStack(alignment: .trailing, spacing: 8) {
      TextEditor(text: Binding(get: { text }, set: { model.edit(editor, text: $0) })).font(.body).scrollContentBackground(.hidden).focused(
        focus, equals: editor
      ).frame(height: 48).disabled(isSaving).accessibilityLabel("Comment").accessibilityIdentifier("comment-text")
      HStack(spacing: 10) {
        Button("Cancel") { model.cancel(editor) }.disabled(isSaving).accessibilityIdentifier("cancel-comment")
        Button(isNew ? "Add Comment" : "Save") { model.save(editor) }.buttonStyle(.borderedProminent).disabled(isBlank || isSaving)
          .keyboardShortcut(isFocused ? KeyboardShortcut(.return, modifiers: .command) : nil).accessibilityIdentifier("save-comment")
      }
    }.padding(10).reviewBox(Color.accentColor, background: Color(nsColor: .textBackgroundColor)).onAppear {
      if model.takesKeyboard(editor) { focus.wrappedValue = editor }
    }.onExitCommand { if isBlank { model.cancel(editor) } }
  }
}

private extension View {
  func reviewBox(_ border: Color, background: Color) -> some View {
    self.background(background, in: RoundedRectangle(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).stroke(border) }
      // Under the text of the lines, beside their numbers.
      .padding(.leading, 62).padding(.trailing, 12).padding(.vertical, 8)
  }
}

/// A line that a comment can be written on.
struct CommentableLine<Content: View>: View {
  let identifier: String
  let comment: () -> Void
  @ViewBuilder let content: Content
  @State private var isHovered = false

  var body: some View {
    content.overlay(alignment: .leading) {
      if isHovered {
        Image(systemName: "plus.bubble.fill").foregroundStyle(Color.accentColor).padding(.leading, 6).accessibilityHidden(true)
      }
    }.contentShape(Rectangle()).onHover { isHovered = $0 }.onTapGesture(perform: comment).contextMenu { Button("Comment", action: comment) }
      .accessibilityAddTraits(.isButton).accessibilityHint("Comment on this line").accessibilityAction { comment() }
      .accessibilityIdentifier(identifier)
  }
}
