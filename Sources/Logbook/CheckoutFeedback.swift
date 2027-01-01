import LogbookCore
import SwiftUI

extension View {
  /// Shows with a view what was done in a checkout and what failed there, and asks what has to be asked. The Edit menu then undoes what was
  /// done in that checkout.
  func feedback(
    of checkout: CheckoutEntry?, in repository: RepositoryEntry, model: LogbookModel, browser: RepositoryBrowser, editor: CheckoutEditor
  ) -> some View { modifier(CheckoutFeedback(checkout: checkout, repository: repository, model: model, browser: browser, editor: editor)) }
}

private struct CheckoutFeedback: ViewModifier {
  let checkout: CheckoutEntry?
  let repository: RepositoryEntry
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  @Environment(\.undoManager) private var undoManager

  private var path: String { checkout?.id ?? repository.path }

  func body(content: Content) -> some View {
    let confirmation = editor[path].confirmation
    VStack(spacing: 0) {
      if let failure = editor[path].failure {
        FailureNote(text: failure) { editor.dismissFailure(in: path) }.padding(12)
        Divider()
      }
      content.overlay(alignment: .bottom) { AnnouncementBar(editor: editor, path: path, workspaces: model.workspaces).padding(14) }
    }.confirmationDialog(
      confirmation?.question.title ?? "",
      isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { editor[path].confirmation = nil } }), presenting: confirmation
    ) { confirmation in
      Button(confirmation.question.confirm, role: confirmation.question.isDestructive ? .destructive : nil) {
        editor.perform(confirmation.action, in: path, of: model.workspaces)
      }.accessibilityIdentifier("confirm")
      Button(confirmation.question.cancel, role: .cancel) {}
    } message: {
      Text($0.question.explanation)
    }.sheet(isPresented: Binding(get: { editor[path].merge != nil }, set: { if !$0 { editor[path].merge = nil } })) {
      if let checkout, let request = editor[path].merge {
        MergeSheet(
          model: model, browser: browser, editor: editor, repository: repository, checkout: checkout, request: request,
          close: { editor[path].merge = nil })
      }
    }.onChange(of: path, initial: true) { editor.show(path, of: model.workspaces, undoManager: undoManager) }.onDisappear {
      editor.show(nil, of: model.workspaces, undoManager: undoManager)
    }
  }
}
