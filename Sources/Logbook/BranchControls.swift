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

/// Says which branch is checked out, and checks out another one in its place.
struct BranchMenu: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let checkout: CheckoutEntry

  private struct Key: Equatable {
    let repository: String
    let revision: Int
  }

  private var worker: String? {
    let date = model.activityEvaluationDate
    return checkout.isActive(at: date) ? checkout.harness(at: date)?.displayHarnessName : nil
  }

  var body: some View {
    let branches = browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) ?? []
    let isElsewhere = { (branch: Branch) in repository.checkout(of: branch).map { $0.id != checkout.id } ?? false }
    let (local, remote) = (branches.filter { !$0.isRemote }, branches.filter(\.isRemote))
    Menu {
      Section {
        // Nothing is checked out by its name, or the branch has no commit yet.
        if !local.contains(where: { $0.name == checkout.status.branch }) { Toggle(checkout.branchName, isOn: .constant(true)) }
        ForEach(local.filter { !isElsewhere($0) }) { branch in
          Toggle(branch.name, isOn: Binding(get: { branch.name == checkout.status.branch }, set: { if $0 { checkOut(branch.name) } }))
        }
      } header: {
        // Another branch changes the files under it.
        if let worker { Text("\(worker) is working here") }
      }
      let elsewhere = local.filter(isElsewhere)
      if !elsewhere.isEmpty {
        Section("Checked Out Elsewhere") {
          ForEach(elsewhere) { branch in
            Button(branch.name) { if let other = repository.checkout(of: branch) { browser.show(other.id, of: repository) } }
          }
        }
      }
      let new = remote.compactMap { branch in branch.nameForCheckout(among: branches, in: repository).map { (branch, $0) } }
      if !new.isEmpty {
        Divider()
        Menu("On a Remote") { ForEach(new, id: \.0.id) { branch, name in Button(branch.name) { create(name, from: branch) } } }
      }
    } label: {
      Label(checkout.branchName, systemImage: "arrow.triangle.branch").lineLimit(1).truncationMode(.middle)
    }.menuStyle(.borderlessButton).labelStyle(.titleAndIcon).font(.callout).padding(.leading, -4).disabled(
      editor[checkout.id].isWorking || checkout.status.location != .inWorkspace
    ).help("Check out another branch here").accessibilityLabel("Branch \(checkout.branchName)").accessibilityIdentifier("branch-menu").task(
      id: Key(repository: repository.id, revision: model.scanRevision)
    ) { await browser.loadBranches(of: repository, in: model.workspaces) }
  }

  private func checkOut(_ name: String) { editor.perform(.checkOut(name, .here), in: checkout.id, of: model.workspaces) }

  private func create(_ name: String, from branch: Branch) {
    editor.perform(.createBranch(name, from: branch.reference, .here), in: checkout.id, of: model.workspaces)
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
      }.disabled(repository.main == nil || editor[repository.path].isWorking)
      Button("Check Out in New Worktree") { checkOut(name, .worktree, in: checkout.id) }.disabled(
        model.knownSettings(of: repository) == nil || editor[checkout.id].isWorking
      ).help(model.knownSettings(of: repository) == nil ? NewBranch.unknownWorktree : "")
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
        model.cleanup.show(
          .entry(repository: repository.path, branch: branch.name, worktreePath: repository.checkout(of: branch).map(\.id)))
      }
    }
  }

  private func checkOut(_ name: String, _ choice: NewBranch.Destination, in path: String) {
    guard let destination = NewBranch.destination(choice, of: name, in: repository, settings: model.knownSettings(of: repository)) else {
      return
    }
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
