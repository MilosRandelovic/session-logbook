import LogbookCore
import SwiftUI

/// Two commits that could be merged, and the checkout to read them in.
struct MergeSubject: Equatable, Sendable {
  let source: String
  let target: String
  let path: String
}

/// Asks what to merge into a branch and how, and says beforehand what would conflict.
struct MergeSheet: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let checkout: CheckoutEntry
  let request: CheckoutEditor.MergeRequest
  let close: () -> Void
  @State private var selection: Branch.Reference?
  @State private var method = MergeMethod.merge

  private var branches: [Branch] { browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) ?? [] }
  private var subject: MergeSubject? {
    branches.first { $0.reference == selection }.map { MergeSubject(source: $0.head, target: checkout.status.head, path: checkout.id) }
  }

  var body: some View {
    let preview = browser.merge.value(for: subject)
    VStack(alignment: .leading, spacing: 16) {
      Text("Merge into \(checkout.branchName)").font(.headline)
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
        GridRow {
          FormLabel("From")
          BranchPicker(title: "From", branches: branches.filter { $0.isRemote || $0.name != checkout.status.branch }, selection: $selection)
        }
        GridRow {
          FormLabel("How")
          Picker("How", selection: $method) { ForEach(MergeMethod.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
            .labelsHidden().accessibilityIdentifier("merge-method")
        }
        GridRow {
          Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
          Text(method.explanation(of: selection?.name ?? "the other branch")).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true
          ).frame(width: 390, alignment: .topLeading).frame(minHeight: 34, alignment: .top)
        }
      }
      MergePreviewBox(preview: preview, failure: browser.merge.failure(for: subject), isChosen: selection != nil)
      if let protection = model.protection(of: checkout.status.branch, in: repository) {
        Label(protection.reason, systemImage: "lock").font(.callout).accessibilityIdentifier("merge-protection")
      }
      Text(footnote(preview)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(
        maxWidth: .infinity, alignment: .topLeading
      ).accessibilityIdentifier("merge-footnote")
      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction).accessibilityIdentifier("cancel-merge-sheet")
        Button(method.title, action: merge).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(
          preview.map { !method.canStart($0) } ?? true || editor[checkout.id].isWorking
        ).accessibilityIdentifier("merge")
      }
    }.padding(20).frame(width: 500).task {
      await browser.loadBranches(of: repository, in: model.workspaces)
      if selection == nil { selection = request.branch(among: branches, for: checkout, in: repository) }
    }.task(id: subject) { await browser.loadMerge(subject, in: model.workspaces) }
  }

  private func footnote(_ preview: MergePreview?) -> String {
    guard let preview, preview.commitCount > 0 else { return "Logbook tries this without touching your files." }
    guard let conflicts = preview.conflicts else {
      return "This repository merges some files with a program of its own. Logbook doesn’t start it just to try, so files can conflict."
    }
    if conflicts.isEmpty { return "Logbook tried this without touching your files. You can undo it afterwards." }
    return method == .rebase
      ? "A rebase would stop at every commit that conflicts. Merge or squash instead, and solve everything at once."
      : "Logbook tried this without touching your files. You solve the conflicts in the next step, and can still cancel there."
  }

  private func merge() {
    guard let selection else { return }
    close()
    editor.perform(.merge(selection, into: checkout.status.branch, by: method), in: checkout.id, of: model.workspaces) { outcome in
      if outcome.continuesInFiles { browser.section = .changes }
    }
  }
}

private struct MergePreviewBox: View {
  let preview: MergePreview?
  let failure: String?
  let isChosen: Bool

  var body: some View {
    VStack(spacing: 0) {
      if let preview, preview.commitCount > 0 {
        let conflicts = preview.conflicts ?? []
        if !conflicts.isEmpty {
          let count = conflicts.count
          Label("\(count) of \(preview.fileCount.counted("file")) would conflict", systemImage: "exclamationmark.triangle").fontWeight(
            .medium
          ).foregroundStyle(.orange).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).background(
            Color.orange.opacity(0.14))
          Divider()
          if count > 5 { ScrollView { rows(of: conflicts) }.frame(height: 160) } else { rows(of: conflicts) }
        }
        row {
          Text((preview.fileCount - conflicts.count).counted(conflicts.isEmpty ? "file" : "other file"))
          Text(preview.commitCount.counted("commit")).foregroundStyle(.secondary)
        } note: {
          Text(preview.conflicts == nil ? "Not tried" : "Merge cleanly").foregroundStyle(.secondary)
        }
      } else {
        HStack {
          if preview == nil, failure == nil, isChosen { ProgressView().controlSize(.small) }
          Text(failure ?? (preview != nil ? "Everything on it is here already." : isChosen ? "Trying the merge…" : "Choose what to merge."))
            .foregroundStyle(.secondary)
          Spacer()
        }.padding(12)
      }
    }.clipShape(RoundedRectangle(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)) }
      .accessibilityElement(children: .contain).accessibilityIdentifier("merge-preview")
  }

  private func rows(of conflicts: [MergePreview.Conflict]) -> some View {
    VStack(spacing: 0) {
      ForEach(conflicts, id: \.path) { conflict in
        row {
          Text(conflict.path.pathComponents.last ?? conflict.path).help(conflict.path)
          Text(conflict.partCount.map { "in \($0.counted("place"))" } ?? "as a whole").foregroundStyle(.secondary)
        } note: {
          BadgeCapsule(text: "Conflict", color: .orange)
        }
        Divider()
      }
    }
  }

  private func row(@ViewBuilder _ content: () -> some View, @ViewBuilder note: () -> some View) -> some View {
    HStack(spacing: 8) {
      content().lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 8)
      note()
    }.padding(.horizontal, 12).frame(height: 32).accessibilityElement(children: .combine)
  }
}

extension MergeMethod {
  var title: String {
    switch self {
    case .merge: "Merge"
    case .rebase: "Rebase"
    case .squash: "Squash"
    }
  }

  func explanation(of branch: String) -> String {
    switch self {
    case .merge: "Adds a merge commit. Commits that are already pushed stay as they are."
    case .rebase: "Makes the commits of this branch again, on top of \(branch). Only for commits that aren’t pushed yet."
    case .squash: "Stages everything that is new on \(branch) as one change, for you to commit."
    }
  }

  func canStart(_ preview: MergePreview) -> Bool { preview.commitCount > 0 && (self != .rebase || preview.conflicts?.isEmpty != false) }
}

extension CheckoutEditor.MergeRequest {
  /// What the sheet begins with.
  func branch(among branches: [Branch], for checkout: CheckoutEntry, in repository: RepositoryEntry) -> Branch.Reference? {
    let others = branches.filter { $0.isRemote || $0.name != checkout.status.branch }
    switch self {
    case .branch(let branch): return others.first { $0.reference == branch }?.reference
    case .defaultBranch:
      guard let name = repository.status?.defaultBranch else {
        return Self.anyBranch.branch(among: branches, for: checkout, in: repository)
      }
      let (local, remote) = (Branch.Reference(name: name), Branch.Reference(name: "origin/" + name, isRemote: true))
      // The remote’s copy has what others did, and this Mac may lack.
      let isCurrent = others.contains { $0.reference == local && $0.upstream?.name == remote.name && $0.upstream?.behind == 0 }
      return (isCurrent ? [local] : [remote, local]).first { reference in others.contains { $0.reference == reference } }
    case .anyBranch:
      let own = others.filter { !$0.isRemote && !$0.isMerged }
      return own.max { ($0.lastCommitAt ?? .distantPast) < ($1.lastCommitAt ?? .distantPast) }?.reference
    }
  }
}
