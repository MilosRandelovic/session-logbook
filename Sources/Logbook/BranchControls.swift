import LogbookCore
import SwiftUI

/// A menu of branches, those on this Mac first.
struct BranchPicker: View {
  let title: String
  let branches: [Branch]
  @Binding var selection: Branch.Reference?

  var body: some View {
    Picker(title, selection: $selection) {
      if selection == nil { Text("Choose a branch").tag(Branch.Reference?.none) }
      ForEach(branches.filter { !$0.isRemote }) { Text($0.name).tag(Optional($0.reference)) }
      let remote = branches.filter(\.isRemote)
      if !remote.isEmpty {
        Divider()
        ForEach(remote) { Text($0.name).tag(Optional($0.reference)) }
      }
    }.labelsHidden().accessibilityLabel(title).accessibilityIdentifier("branch-picker")
  }
}

/// What can be done with a branch from a list.
struct BranchActions: View {
  let model: LogbookModel
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let branch: Branch
  let branches: [Branch]
  /// Where another branch is merged into.
  let checkout: CheckoutEntry
  /// Shows a checkout, so that what comes of an action in it can be seen.
  let show: (_ checkout: String) -> Void
  let startBranch: (_ start: Branch.Reference) -> Void

  var body: some View {
    if let name = branch.nameForCheckout(among: branches, in: repository) {
      Button(repository.worktrees.isEmpty ? "Check Out" : "Check Out in Main Checkout") {
        show(repository.path)
        checkOut(name, .here, in: repository.path)
      }.disabled(repository.main == nil)
      Button("Check Out in New Worktree") { checkOut(name, .worktree, in: checkout.id) }
      Divider()
    }
    if checkout.status.branch != nil, repository.checkout(of: branch)?.id != checkout.id {
      Button("Merge into \(checkout.branchName)…") {
        show(checkout.id)
        editor[checkout.id].merge = .branch(branch.reference)
      }
    }
    Button("New Branch from Here…") { startBranch(branch.reference) }
    if !branch.isRemote {
      Divider()
      Button("Clean Up…") {
        model.showCleanup(.entry(repository: repository.path, branch: branch.name, worktreePath: repository.checkout(of: branch).map(\.id)))
      }
    }
  }

  private func checkOut(_ name: String, _ choice: NewBranch.Destination, in path: String) {
    let destination = NewBranch.destination(choice, of: name, in: repository, settings: model.settings(of: repository))
    editor.perform(
      branch.isRemote ? .createBranch(name, from: branch.reference, destination) : .checkOut(name, destination), in: path,
      of: model.workspaces)
  }
}

extension Branch {
  /// What it is called once it is checked out. Nil when it is checked out already, also as the local copy of a remote branch.
  func nameForCheckout(among branches: [Branch], in repository: RepositoryEntry) -> String? {
    guard isRemote else { return repository.checkout(of: self) == nil ? name : nil }
    let remotes = repository.status?.remotes ?? []
    guard let local = remotes.compactMap({ name.path(below: $0) }).min(by: { $0.utf8.count < $1.utf8.count }) else { return nil }
    return branches.contains { !$0.isRemote && $0.name == local } ? nil : local
  }
}
