import LogbookCore
import SwiftUI

/// What is written down for a new branch.
struct NewBranch: Equatable {
  enum Destination: String, CaseIterable, Identifiable {
    case worktree = "In a New Worktree"
    case here = "Here"
    case nowhere = "Not Yet"
    var id: String { rawValue }
  }

  var name = ""
  var start: Branch.Reference?
  var destination = Destination.worktree

  static let unknownWorktree = "config.yml says where worktrees belong, but it couldn’t be read."

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  /// Nil while something is missing.
  func action(in repository: RepositoryEntry, branches: [Branch], settings: LogbookConfiguration.Settings?) -> CheckoutAction? {
    guard !trimmedName.isEmpty, let start, !isTaken(among: branches),
      let destination = Self.destination(destination, of: trimmedName, in: repository, settings: settings)
    else { return nil }
    return .createBranch(trimmedName, from: start, destination)
  }

  func isTaken(among branches: [Branch]) -> Bool { branches.contains { !$0.isRemote && $0.name == trimmedName } }

  /// Without settings, nobody knows where a worktree belongs.
  static func destination(
    _ choice: Destination, of branch: String, in repository: RepositoryEntry, settings: LogbookConfiguration.Settings?
  ) -> BranchDestination? {
    switch choice {
    case .here: .here
    case .nowhere: .nowhere
    case .worktree: settings.map { .worktree(for: branch, besides: repository.worktrees.map(\.id), settings: $0) }
    }
  }

  /// The default branch, or what is checked out in a repository without one.
  static func start(in repository: RepositoryEntry, branches: [Branch], checkout: CheckoutEntry) -> Branch.Reference? {
    let isListed = { (reference: Branch.Reference) in branches.contains { $0.reference == reference } }
    let names = [repository.status?.defaultBranch, checkout.status.branch].compactMap { $0 }
    return names.flatMap { [Branch.Reference(name: $0), .init(name: "origin/" + $0, isRemote: true)] }.first(where: isListed)
      ?? branches.first?.reference
  }

  func explanation(in repository: RepositoryEntry, checkout: CheckoutEntry, settings: LogbookConfiguration.Settings?) -> String {
    switch destination {
    case .worktree:
      guard let settings,
        case .worktree(let folder, let name) = Self.destination(.worktree, of: trimmedName, in: repository, settings: settings)
      else { return Self.unknownWorktree }
      let source = settings.worktrees == nil ? "" : settings.workspace.map { ", as config.yml says for \($0)" } ?? ""
      return "The worktree will be in \(folder)\(name.isEmpty ? "" : "/" + name)\(source)."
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
  let model: LogbookModel
  let close: () -> Void
  @State private var branch: NewBranch

  init(
    browser: RepositoryBrowser, editor: CheckoutEditor, repository: RepositoryEntry, checkout: CheckoutEntry, model: LogbookModel,
    start: Branch.Reference? = nil, close: @escaping () -> Void
  ) {
    self.browser = browser
    self.editor = editor
    self.repository = repository
    self.checkout = checkout
    self.model = model
    self.close = close
    self._branch = State(initialValue: NewBranch(start: start))
  }

  private var branches: [Branch] { browser.branches.value(for: RepositoryBrowser.repositorySubject(of: repository)) ?? [] }

  var body: some View {
    let (branches, settings) = (branches, model.knownSettings(of: repository))
    let action = branch.action(in: repository, branches: branches, settings: settings)
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 2) {
        Text("New branch").font(.headline)
        Text("in \(repository.name)").font(.callout).foregroundStyle(.secondary)
      }
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
        GridRow {
          FormLabel("Name")
          TextField("feature/…", text: $branch.name).textFieldStyle(.roundedBorder).onSubmit { create(action) }.accessibilityLabel("Name")
            .accessibilityIdentifier("new-branch-name")
        }
        GridRow {
          FormLabel("Starts at")
          BranchPicker(title: "Starts at", branches: branches, selection: $branch.start)
        }
        GridRow {
          FormLabel("Check out")
          Picker("Check out", selection: $branch.destination) { ForEach(NewBranch.Destination.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("new-branch-destination")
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

  private func create(_ action: CheckoutAction?) {
    guard let action else { return }
    close()
    editor.perform(action, in: checkout.id, of: model.workspaces)
  }
}
