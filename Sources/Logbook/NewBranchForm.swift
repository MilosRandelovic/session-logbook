import LogbookCore
import SwiftUI

/// What is written down for a new branch.
struct NewBranch: Equatable {
  enum Place: String, CaseIterable, Identifiable {
    case worktree = "In a New Worktree"
    case here = "Here"
    case nowhere = "Not Yet"
    var id: String { rawValue }
  }

  var name = ""
  var start: Branch.Reference?
  var place = Place.worktree

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  /// Nil while something is missing.
  func action(in repository: RepositoryEntry, branches: [Branch], settings: LogbookConfiguration.Settings) -> CheckoutAction? {
    guard !trimmedName.isEmpty, let start, !isTaken(among: branches) else { return nil }
    return .createBranch(trimmedName, from: start, Self.destination(place, of: trimmedName, in: repository, settings: settings))
  }

  func isTaken(among branches: [Branch]) -> Bool { branches.contains { !$0.isRemote && $0.name == trimmedName } }

  static func destination(_ place: Place, of branch: String, in repository: RepositoryEntry, settings: LogbookConfiguration.Settings)
    -> BranchDestination
  {
    switch place {
    case .here: .here
    case .nowhere: .nowhere
    case .worktree: .worktree(folder: folder(settings), name: worktreeName(for: branch, in: repository, settings: settings))
    }
  }

  static func folder(_ settings: LogbookConfiguration.Settings) -> String { settings.worktrees ?? LogbookConfiguration.defaultWorktrees }

  /// The last part of the branch’s name, which is what tells worktrees apart, or all of it when another worktree has that already.
  static func worktreeName(for branch: String, in repository: RepositoryEntry, settings: LogbookConfiguration.Settings) -> String {
    let last = branch.pathComponents.last ?? branch
    let names = repository.worktrees.compactMap(\.id.pathComponents.last)
    return names.contains { ActivityReconciler.sameIdentity($0, as: last) } ? branch.replacingOccurrences(of: "/", with: "-") : last
  }

  /// The default branch, or what is checked out in a repository without one.
  static func start(in repository: RepositoryEntry, branches: [Branch], checkout: CheckoutEntry) -> Branch.Reference? {
    let isListed = { (reference: Branch.Reference) in branches.contains { $0.reference == reference } }
    let names = [repository.status?.defaultBranch, checkout.status.branch].compactMap { $0 }
    return names.flatMap { [Branch.Reference(name: $0), .init(name: "origin/" + $0, isRemote: true)] }.first(where: isListed)
      ?? branches.first?.reference
  }

  func explanation(in repository: RepositoryEntry, checkout: CheckoutEntry, settings: LogbookConfiguration.Settings) -> String {
    switch place {
    case .worktree:
      let name = trimmedName.isEmpty ? "" : "/" + Self.worktreeName(for: trimmedName, in: repository, settings: settings)
      let source = settings.worktrees == nil ? "" : settings.workspace.map { ", as config.yml says for \($0)" } ?? ""
      return "The worktree will be in \(Self.folder(settings))\(name)\(source)."
    case .here:
      let isMain = checkout.id == repository.path
      return "\(isMain ? "The main checkout" : "This worktree") changes to the new branch. Uncommitted changes stay as they are."
    case .nowhere: return "The branch is made, and every checkout stays as it is."
    }
  }
}

struct NewBranchRequest: Identifiable {
  let id = UUID()
  /// The branch it starts at, when that was chosen already.
  let start: Branch.Reference?
}

struct NewBranchForm: View {
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let checkout: CheckoutEntry
  let settings: LogbookConfiguration.Settings
  let model: LogbookModel
  let close: () -> Void
  @State private var branch: NewBranch

  init(
    browser: RepositoryBrowser, editor: CheckoutEditor, repository: RepositoryEntry, checkout: CheckoutEntry,
    settings: LogbookConfiguration.Settings, model: LogbookModel, start: Branch.Reference? = nil, close: @escaping () -> Void
  ) {
    self.browser = browser
    self.editor = editor
    self.repository = repository
    self.checkout = checkout
    self.settings = settings
    self.model = model
    self.close = close
    self._branch = State(initialValue: NewBranch(start: start))
  }

  private var branches: [Branch] { browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) ?? [] }

  var body: some View {
    let branches = branches
    let action = branch.action(in: repository, branches: branches, settings: settings)
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 2) {
        Text("New branch").font(.headline)
        Text("in \(repository.name)").font(.callout).foregroundStyle(.secondary)
      }
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
        GridRow {
          label("Name")
          TextField("feature/…", text: $branch.name).textFieldStyle(.roundedBorder).onSubmit { create(action) }.accessibilityLabel("Name")
            .accessibilityIdentifier("new-branch-name")
        }
        GridRow {
          label("Starts at")
          BranchPicker(title: "Starts at", branches: branches, selection: $branch.start)
        }
        GridRow {
          label("Check out")
          Picker("Check out", selection: $branch.place) { ForEach(NewBranch.Place.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(
            .segmented
          ).labelsHidden().accessibilityIdentifier("new-branch-place")
        }
        GridRow {
          Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
          Text(
            branch.isTaken(among: branches)
              ? "There is a branch with this name already." : branch.explanation(in: repository, checkout: checkout, settings: settings)
          ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(
            maxWidth: .infinity, minHeight: 34, alignment: .topLeading
          ).accessibilityIdentifier("new-branch-explanation")
        }
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
        Button("Create Branch") { create(action) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(
          action == nil || editor[checkout.id].isWorking
        ).accessibilityIdentifier("create-branch")
      }
    }.padding(18).frame(width: 440).task {
      await browser.loadBranches(of: repository, in: model.workspaces)
      if branch.start == nil { branch.start = NewBranch.start(in: repository, branches: self.branches, checkout: checkout) }
    }
  }

  private func label(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).gridColumnAlignment(.trailing) }

  private func create(_ action: CheckoutAction?) {
    guard let action else { return }
    close()
    editor.perform(action, in: checkout.id, of: model.workspaces)
  }
}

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

  private func checkOut(_ name: String, _ place: NewBranch.Place, in path: String) {
    let destination = NewBranch.destination(place, of: name, in: repository, settings: model.settings(of: repository))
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
