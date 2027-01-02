import AppKit
import LogbookCore
import SwiftUI

/// What the two sides of a conflict are called.
struct ConflictSides: Equatable {
  let ours: String
  let theirs: String

  init(_ unfinished: UnfinishedMerge?, in checkout: CheckoutEntry, isMain: Bool) {
    let here = "\(checkout.branchName), \(isMain ? "here" : "this worktree")"
    switch unfinished?.kind {
    case .rebase: (ours, theirs) = ("What the commits go onto", "The commit that is moved")
    case .merge, .squash: (ours, theirs) = (here, "\(unfinished?.source ?? "the other branch"), being merged")
    case .cherryPick: (ours, theirs) = (here, "\(unfinished?.source ?? "the commit"), being applied")
    case .revert: (ours, theirs) = (here, "Before \(unfinished?.source ?? "the commit")")
    // A stash is the only thing that Logbook applies without a trace of it.
    case nil: (ours, theirs) = (here, "What is being applied")
    }
  }
}

/// Both sides of what Git couldn’t merge in a file, to choose from.
struct ConflictView: View {
  let file: ChangedFile
  let subject: ChangesBrowser.FileSubject
  let conflict: Loader<ChangesBrowser.FileSubject, FileConflict>
  let sides: ConflictSides
  let checkout: String
  let isBusy: Bool
  /// Nil where the changes are only to be looked at.
  let edit: ((_ action: CheckoutAction) -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(file.name).fontWeight(.semibold).lineLimit(1)
        Text(summary).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("conflict-summary")
        Spacer()
        Button("Open in Editor", systemImage: "square.and.pencil") {
          NSWorkspace.shared.open(URL(fileURLWithPath: checkout).appendingPathComponent(file.path))
        }.accessibilityIdentifier("open-in-editor")
      }.padding(.horizontal, 16).frame(height: 46).help(file.path)
      if let failure = conflict.failure(for: subject) {
        ContentUnavailableView("Couldn’t Be Read", systemImage: "exclamationmark.triangle", description: Text(failure)).frame(
          maxHeight: .infinity)
      } else if let conflict = conflict.value(for: subject) {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) { content(conflict) }.padding(.horizontal, 16).padding(.bottom, 60).frame(
            maxWidth: .infinity, alignment: .leading)
        }.disabled(isBusy)
      } else {
        LoadingMark()
      }
    }
  }

  private var summary: String {
    switch conflict.value(for: subject) {
    case .parts(let parts)?: parts.count.counted("place") + " to solve"
    case .unclear?: "Has to be solved in an editor"
    case .edited?: "Edited"
    case .whole?: "One of the two has to be chosen"
    case nil: ""
    }
  }

  @ViewBuilder private func content(_ conflict: FileConflict) -> some View {
    switch conflict {
    case .parts(let parts):
      ForEach(Array(parts.enumerated()), id: \.element.line) { index, part in
        card {
          HStack {
            Text("\(index + 1) of \(parts.count), line \(part.line)").font(.callout.monospaced()).foregroundStyle(.secondary)
            Spacer()
            button("Use Both", .solve(part, with: .both, in: file), identifier: "both-\(index)")
          }.padding(.horizontal, 12).frame(height: 36)
          side(sides.ours, part.ours, .green) { button("Use This", .solve(part, with: .ours, in: file), identifier: "ours-\(index)") }
          side(sides.theirs, part.theirs, .blue) {
            button("Use This", .solve(part, with: .theirs, in: file), identifier: "theirs-\(index)")
          }
        }
      }
    case .unclear:
      Text(
        "A line of this file looks like one of the marks that Git leaves, so Logbook can’t tell where one side ends. Solve it in your editor first."
      ).foregroundStyle(.secondary)
      button("Mark as Solved", .stage([file]), identifier: "mark-solved")
    case .edited:
      Text("The marks that Git left in this file are gone. If it is the way you want it, it can be committed.").foregroundStyle(.secondary)
      button("Mark as Solved", .stage([file]), identifier: "mark-solved")
    case .whole(let hasOurs, let hasTheirs):
      card {
        whole(sides.ours, exists: hasOurs, .green, .ours)
        Divider()
        whole(sides.theirs, exists: hasTheirs, .blue, .theirs)
      }
    }
  }

  private func card(@ViewBuilder _ content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 0, content: content).clipShape(RoundedRectangle(cornerRadius: 8)).overlay {
      RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor))
    }
  }

  @ViewBuilder private func button(_ title: String, _ action: CheckoutAction, identifier: String) -> some View {
    if let edit { Button(title) { edit(action) }.controlSize(.small).accessibilityIdentifier(identifier) }
  }

  private func side(_ title: String, _ lines: [String], _ color: Color, @ViewBuilder use: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider()
      HStack {
        name(title, color)
        Spacer()
        use()
      }.padding(.horizontal, 12).frame(height: 32).background(Color(nsColor: .controlBackgroundColor))
      Group {
        if lines.isEmpty {
          Text("Nothing").foregroundStyle(.secondary)
        } else {
          Text(lines.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
        }
      }.padding(.horizontal, 12).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading).background(color.opacity(0.12))
    }
  }

  private func whole(_ title: String, exists: Bool, _ color: Color, _ side: FileConflict.Side) -> some View {
    HStack {
      name(title, color)
      Text(exists ? "has this file" : "deleted it").foregroundStyle(.secondary)
      Spacer()
      button(exists ? "Use This File" : "Delete It", .choose(side, for: file), identifier: side == .ours ? "whole-ours" : "whole-theirs")
    }.padding(.horizontal, 12).frame(height: 40)
  }

  private func name(_ title: String, _ color: Color) -> some View {
    HStack(spacing: 7) {
      Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
      Text(title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
    }
  }
}

extension UnfinishedMerge {
  func summary(conflictCount: Int) -> String {
    let command = "git \(kind.noun) --continue"
    if isBetweenCommits {
      let verb = kind == .revert ? "reverted" : "applied"
      return
        "\(remaining.counted("more commit")) \(remaining == 1 ? "is" : "are") still to be \(verb). Go on with the command \(command), or cancel it."
    }
    let source = source ?? "a commit"
    let what =
      switch kind {
      case .merge: "Merging \(source) into this branch."
      case .cherryPick: "Applying \(source) to this branch."
      case .revert: "Reverting \(source)."
      case .squash: "Another branch is staged as one change."
      case .rebase: "A rebase is unfinished here."
      }
    guard conflictCount == 0 else {
      return "\(what) \(conflictCount.counted("file")) still \(conflictCount == 1 ? "has" : "have") conflicts."
    }
    guard kind != .rebase else { return "\(what) Finish it with the command \(command), or cancel it." }
    return what
      + (remaining == 0
        ? " Commit it to finish." : " Commit it, then go on with \(remaining.counted("more commit")) with the command \(command).")
  }
}

/// Says what is unfinished in a checkout, and offers to go back to before it.
struct UnfinishedBar: View {
  let unfinished: UnfinishedMerge
  let conflictCount: Int
  let isBusy: Bool
  let cancel: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.triangle.merge")
      Text(unfinished.summary(conflictCount: conflictCount)).fontWeight(.medium).accessibilityIdentifier("unfinished")
      Spacer()
      Button("Cancel \(unfinished.kind.noun.capitalized)…", action: cancel).disabled(isBusy).accessibilityIdentifier("cancel-unfinished")
    }.foregroundStyle(.orange).padding(.horizontal, 16).frame(height: 44).background(Color.orange.opacity(0.14))
    Divider()
  }
}
