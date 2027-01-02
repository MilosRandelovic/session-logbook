import LogbookCore
import SwiftUI

/// A tag that was moved on the remote.
struct TagSubject: Equatable, Sendable {
  /// The checkout to read it from.
  let path: String
  let tag: Tag.Reference
  /// What the remote has under its name.
  let object: String
}

extension Tag {
  /// The word beside its name in a list.
  func mark(remote: String) -> (text: String, isWarning: Bool)? {
    switch difference {
    case .onlyHere: ("Only here", false)
    case .moved: ("Moved on \(remote)", true)
    case .deleted: ("Deleted on \(remote)", true)
    case nil: nil
    }
  }
}

extension TagList {
  /// What the remote has in place of this tag, unless it has the same.
  func note(on tag: Tag, at date: Date) -> String? {
    guard let remote, let checkedAt else { return nil }
    switch tag.difference {
    case .onlyHere:
      let age = checkedAt.briefly(at: date)
      let moment = age.hasSuffix("ago") || age.hasSuffix("now") ? age : "on " + age
      return "Only on this Mac. \(remote) didn’t have this tag when you fetched \(moment)."
    case .deleted: return "\(remote) had this tag at an earlier fetch, and no longer does."
    case .moved, nil: return nil
    }
  }
}

/// What can be done about a tag that isn’t as it is on the remote.
struct TagActions: View {
  let tag: Tag
  let remote: String?
  let perform: (_ action: CheckoutAction) -> Void

  var body: some View {
    if let remote {
      switch tag.difference {
      case .onlyHere: push("Push Tag…", to: remote).buttonStyle(.borderedProminent)
      case .moved(let object):
        Button("Use \(remote)’s") { perform(.replaceTag(tag.reference, with: object)) }.buttonStyle(.borderedProminent)
          .accessibilityIdentifier("replace-tag")
      case .deleted:
        push("Push Again…", to: remote)
        DeleteTagButton(tag: tag, perform: perform).buttonStyle(.borderedProminent)
      case nil: EmptyView()
      }
    }
  }

  private func push(_ title: String, to remote: String) -> some View {
    Button(title) { perform(.pushTag(tag.reference, to: remote)) }.accessibilityIdentifier("push-tag")
  }
}

struct DeleteTagButton: View {
  let tag: Tag
  let perform: (_ action: CheckoutAction) -> Void

  var body: some View { Button("Delete Here") { perform(.deleteTag(tag.reference)) }.accessibilityIdentifier("delete-tag") }
}

/// A line about a tag, above the files it changed.
struct TagNote: View {
  let text: String
  let isWarning: Bool

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "cloud").foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).accessibilityHidden(true)
      Text(text).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
    }.font(.callout).padding(.horizontal, 16).frame(height: 36).accessibilityElement(children: .combine).accessibilityIdentifier("tag-note")
    Divider()
  }
}

/// The two commits that a tag is on, when it was moved on the remote.
struct MovedTagView: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let repository: RepositoryEntry
  let tag: Tag
  let remote: String

  private struct Key: Equatable {
    let tag: Tag
    let revision: Int
  }

  var body: some View {
    let comparison = browser.comparison(of: tag, in: repository)
    VStack(alignment: .leading, spacing: 0) {
      row("Here", comparison?.here, isRead: comparison != nil)
      Divider()
      row("On \(remote)", comparison?.there, isRead: comparison != nil)
      Divider()
      Label("Fetch and Pull leave your tag as it is and don’t fail because of it.", systemImage: "tag").font(.callout).padding(
        .vertical, 12)
      Spacer(minLength: 0)
    }.padding(.horizontal, 16).task(id: Key(tag: tag, revision: model.scanRevision)) {
      await browser.compare(tag, of: repository, in: model.workspaces)
    }
  }

  private func row(_ place: String, _ commit: Commit?, isRead: Bool) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(place).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(width: 110, alignment: .leading)
      VStack(alignment: .leading, spacing: 2) {
        Text(commit?.subject ?? (isRead ? "Fetch to see this commit." : " ")).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
        Text(commit?.id.prefix(7) ?? " ").font(.callout.monospaced())
      }
      Spacer(minLength: 8)
      Text(commit?.authoredAt.briefly(at: model.activityEvaluationDate) ?? "").foregroundStyle(.secondary)
    }.padding(.vertical, 10).accessibilityElement(children: .combine)
  }
}

extension RepositoryBrowser {
  func comparison(of tag: Tag, in repository: RepositoryEntry) -> TagComparison? {
    guard case .moved(let object) = tag.difference, let path = repository.readablePath(preferring: repository.path) else { return nil }
    return tagComparison.value(for: TagSubject(path: path, tag: tag.reference, object: object))
  }

  /// Under the name of a tag.
  func summary(of tag: Tag, in repository: RepositoryEntry, remote: String?, at date: Date) -> String {
    guard case .moved = tag.difference, let remote else {
      return [tag.subject, tag.createdAt?.briefly(at: date)].compactMap { $0 }.joined(separator: ", ")
    }
    // Only its message can have changed, or who signed it.
    if let comparison = comparison(of: tag, in: repository), let here = comparison.here, here == comparison.there {
      return "On the same commit as on \(remote), but not the same tag"
    }
    return "Points to another commit than on \(remote)"
  }
}

// MARK: New tags

/// What is written down for a new tag.
struct NewTag: Equatable {
  var name = ""
  var message = ""
  var isPushed = false

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  func isTaken(among tags: [Tag]) -> Bool { tags.contains { $0.name == trimmedName } }

  /// Nil while something is missing.
  func action(on commit: Commit, besides list: TagList?) -> CheckoutAction? {
    guard !trimmedName.isEmpty, !isTaken(among: list?.tags ?? []) else { return nil }
    return .createTag(
      trimmedName, message: message.trimmingCharacters(in: .whitespacesAndNewlines), on: commit.id, pushingTo: isPushed ? list?.remote : nil
    )
  }
}

struct NewTagForm: View {
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let checkout: CheckoutEntry
  let commit: Commit
  let model: LogbookModel
  let close: () -> Void
  @State private var tag = NewTag()

  var body: some View {
    let list = browser.tags.value(for: RepositoryBrowser.repositorySubject(of: repository))
    let action = tag.action(on: commit, besides: list)
    VStack(alignment: .leading, spacing: 16) {
      Text("New Tag on “\(commit.subject)”").font(.headline).lineLimit(2)
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
        GridRow {
          FormLabel("Name")
          TextField("v1.0.0", text: $tag.name).onSubmit { create(action) }.accessibilityLabel("Name").accessibilityIdentifier(
            "new-tag-name")
        }
        GridRow {
          FormLabel("Message")
          TextField("Optional", text: $tag.message, axis: .vertical).lineLimit(1...6).onSubmit { create(action) }.accessibilityLabel(
            "Message"
          ).accessibilityIdentifier("new-tag-message")
        }
        if let remote = list?.remote {
          GridRow {
            Color.clear.frame(width: 0, height: 0)
            Toggle("Also push it to \(remote)", isOn: $tag.isPushed).help(
              "In some repositories a new tag starts a release. Logbook can’t take a pushed tag back."
            ).accessibilityIdentifier("new-tag-push")
          }
        }
      }.textFieldStyle(.roundedBorder)
      HStack {
        if tag.isTaken(among: list?.tags ?? []) {
          Text("There is a tag with this name already.").font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("new-tag-taken")
        }
        Spacer()
        Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
        Button("Create Tag") { create(action) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(
          action == nil || editor[checkout.id].isWorking
        ).accessibilityIdentifier("create-tag")
      }
    }.padding(18).frame(width: 440).task { await browser.loadTags(of: repository, in: model.workspaces) }
  }

  private func create(_ action: CheckoutAction?) {
    guard let action else { return }
    close()
    editor.perform(action, in: checkout.id, of: model.workspaces)
  }
}
