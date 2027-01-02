import AppKit
import LogbookCore
import SwiftUI

package struct WorkspaceSettingsView: View {
  @Bindable private var model: WorkspaceSettingsModel
  @State private var removing: Removal?

  package init(model: WorkspaceSettingsModel) { self.model = model }

  package var body: some View {
    VStack(spacing: 0) {
      if model.isEditingCode {
        TextEditor(text: $model.code).font(.system(.body, design: .monospaced)).autocorrectionDisabled().scrollContentBackground(.hidden)
          .padding(8).settingsBox().padding(SettingsPage.margin).accessibilityLabel("Configuration file").accessibilityIdentifier(
            "workspace-settings-code")
      } else {
        // A point below the title bar, which a form that touches it would tint, and only above itself.
        HStack(spacing: 0) {
          workspaceList.frame(width: 180).padding([.leading, .vertical], SettingsPage.margin)
          if let workspace = model.selected {
            WorkspaceForm(model: model, workspace: workspace, remove: { removing = $0 }).id(workspace.name)
          } else {
            ContentUnavailableView {
              Label("No Workspaces", systemImage: "square.stack.3d.up")
            } description: {
              Text("A workspace is a folder with the repositories you want to see in Logbook.")
            } actions: {
              Button("Add Workspace…", action: chooseWorkspace)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }.padding(.top, 1)
      }
      if let message = model.errorMessage {
        Divider()
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout).textSelection(.enabled).fixedSize(
          horizontal: false, vertical: true
        ).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, SettingsPage.margin).padding(.vertical, 8)
          .accessibilityIdentifier("workspace-settings-error")
      }
      Divider()
      footer
    }.onAppear { model.load() }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      model.load()
    }.asksAboutRemoval($removing) { model.perform($0.edit) }
  }

  private var workspaceList: some View {
    VStack(spacing: 0) {
      List(selection: Binding(get: { model.selected?.name }, set: { model.selectedName = $0 })) {
        ForEach(model.workspaces) { workspace in
          Label(workspace.name, systemImage: "folder").badge(workspace.repositories.count).tag(workspace.name).contextMenu {
            Button("Remove Workspace…", role: .destructive) { removing = .workspace(workspace.name) }
          }
        }.onMove { source, destination in
          guard let index = source.first else { return }
          model.perform(.moveWorkspace(model.workspaces[index].name, to: index < destination ? destination - 1 : destination))
        }
      }.listStyle(.inset).scrollContentBackground(.hidden).onDeleteCommand { removeSelected() }.accessibilityIdentifier(
        "workspace-settings-list")
      Divider()
      HStack(spacing: 2) {
        Button(action: chooseWorkspace) { Image(systemName: "plus").frame(width: 24, height: 22).contentShape(Rectangle()) }.disabled(
          model.isFindingRepositories
        ).help("Add a workspace").accessibilityLabel("Add Workspace")
        Button {
          removeSelected()
        } label: {
          Image(systemName: "minus").frame(width: 24, height: 22).contentShape(Rectangle())
        }.disabled(model.selected == nil).help("Remove the selected workspace").accessibilityLabel("Remove Workspace")
        Spacer()
        if model.isFindingRepositories { ProgressView().controlSize(.small) }
      }.buttonStyle(.borderless).padding(4)
    }.settingsBox()
  }

  private func removeSelected() { removing = model.selected.map { .workspace($0.name) } }

  private var footer: some View {
    HStack(spacing: 8) {
      Image(systemName: "doc.text").foregroundStyle(.secondary)
      Text("Saved in \(model.fileURL.path.abbreviatedPath)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      Spacer()
      if model.isEditingCode {
        Button("Revert") { model.revertCode() }.disabled(!model.hasUnsavedCode || model.isSavingCode)
        Button("Save") { model.saveCode() }.keyboardShortcut("s", modifiers: .command).disabled(!model.hasUnsavedCode || model.isSavingCode)
        Button("Back to Form") { model.showForm() }.disabled(model.hasUnsavedCode || model.isSavingCode || model.unreadableText != nil)
          .help(
            model.isSavingCode
              ? "Your changes are being saved"
              : model.unreadableText != nil ? "Correct the file first" : model.hasUnsavedCode ? "Save or revert your changes first" : "")
      } else {
        Button {
          model.showCode()
        } label: {
          Label("Edit as Code", systemImage: "chevron.left.forwardslash.chevron.right")
        }
      }
    }.font(.callout).padding(.horizontal, SettingsPage.margin).padding(.vertical, 10)
  }

  private func chooseWorkspace() {
    guard let folder = chooseFolders(title: "Add Workspace", prompt: "Add Workspace", allowsSeveral: false)?.first else { return }
    model.addWorkspace(folder)
  }
}

private struct WorkspaceForm: View {
  let model: WorkspaceSettingsModel
  let workspace: LogbookConfiguration.Workspace
  let remove: (_ removal: Removal) -> Void
  @State private var search = ""
  @State private var expanded: String?
  @State private var isAdding = false

  private var repositories: [LogbookConfiguration.Repository] {
    workspace.repositories.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  private func set(_ setting: ConfigurationEdit.WorkspaceSetting, saved: @escaping @MainActor () -> Void = {}) {
    model.perform(.setWorkspace(workspace.name, setting), saved: saved)
  }

  /// A field can go away together with what it is about, and what was typed there then has no place any more.
  private func commit(_ setting: ConfigurationEdit.WorkspaceSetting) { if model.workspaces.contains(workspace) { set(setting) } }

  var body: some View {
    Form {
      Section {
        CommittedField("Name", text: workspace.name) { commit(.name($0)) }
        HStack {
          CommittedField("Folder", text: workspace.root) { commit(.root($0)) }
          Button("Choose…") {
            if let folder = chooseFolders(title: "Workspace Folder", prompt: "Choose", allowsSeveral: false)?.first {
              set(.root(folder.path.abbreviatedPath))
            }
          }
        }
      }
      Section {
        CommittedField("Remote", text: workspace.remote ?? "", prompt: "git@github.com:owner/{name}.git") {
          commit(.remote($0.isEmpty ? nil : $0))
        }.help("{name} stands for each repository’s name")
        CommittedField("New worktrees", text: workspace.worktrees ?? "", prompt: "A folder inside each repository") {
          commit(.worktrees($0.isEmpty ? nil : $0))
        }
        LabeledContent("Protected branches") {
          BranchTokens(branches: workspace.protectedBranches) { set(.protectedBranches($0), saved: $1) }
        }
      } header: {
        Text("Defaults for its repositories")
      } footer: {
        Text(
          "Clean Up keeps protected branches, and Logbook asks before it commits on one or pushes it. It marks a repository whose remote isn’t this one, and runs checks only when you ask it to."
        ).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
      }
      Section {
        ForEach(repositories) { repository in
          RepositoryRows(
            model: model, workspace: workspace, repository: repository, isExpanded: expanded == repository.name,
            toggle: { expanded = expanded == repository.name ? nil : repository.name }, remove: remove)
        }
      } header: {
        HStack {
          Text(workspace.repositories.count.counted("repository", plural: "repositories"))
          Spacer()
          TextField("Find", text: $search, prompt: Text("Find")).labelsHidden().textFieldStyle(.roundedBorder).font(.body).frame(width: 160)
            .accessibilityLabel("Find a repository")
          Button {
            isAdding = true
          } label: {
            Label("Add", systemImage: "plus")
          }.font(.body).accessibilityLabel("Add Repositories").accessibilityIdentifier("workspace-settings-add-repositories")
        }
      }
    }.formStyle(.grouped).sheet(isPresented: $isAdding) { AddRepositoriesSheet(model: model, workspace: workspace) }
  }
}

/// Saves when editing ends, also because the field goes away. A value that could not be saved stays in the field so it can be corrected, until the file has another one.
private struct CommittedField: View {
  let title: String
  let text: String
  let prompt: String
  let commit: (_ text: String) -> Void
  @State private var draft: String
  /// What was handed over last, whether or not it could be saved.
  @State private var committed: String?
  @FocusState private var isFocused: Bool

  init(_ title: String, text: String, prompt: String = "", commit: @escaping (_ text: String) -> Void) {
    self.title = title
    self.text = text
    self.prompt = prompt
    self.commit = commit
    _draft = State(initialValue: text)
  }

  var body: some View {
    TextField(title, text: $draft, prompt: Text(prompt)).focused($isFocused).onSubmit(save).onChange(of: isFocused) { _, focused in
      if !focused { save() }
    }.onChange(of: text) { _, value in
      // This also replaces text typed since. The field for a check stands for a position in the list, so after a check is removed, that text
      // would be saved over the one that took its place.
      draft = value
    }.onDisappear { if value != committed { save() } }.accessibilityLabel(title)
  }

  private var value: String { draft.trimmingCharacters(in: .whitespaces) }

  private func save() {
    guard value != text else { return }
    committed = value
    commit(value)
  }
}

private struct BranchTokens: View {
  let branches: [String]
  /// Calls `saved` once they are in the file.
  let commit: (_ branches: [String], _ saved: @escaping @MainActor () -> Void) -> Void
  @State private var isAdding = false
  @State private var name = ""

  var body: some View {
    HStack(spacing: 6) {
      ForEach(branches, id: \.self) { branch in
        HStack(spacing: 4) {
          Text(branch)
          Button {
            commit(branches.filter { $0 != branch }) {}
          } label: {
            Image(systemName: "xmark").font(.caption2.bold())
          }.buttonStyle(.plain).accessibilityLabel("Stop protecting \(branch)")
        }.font(.callout.weight(.medium)).foregroundStyle(.primary).padding(.horizontal, 8).padding(.vertical, 3).background(
          Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
      }
      Button {
        isAdding = true
      } label: {
        Image(systemName: "plus")
      }.accessibilityLabel("Add protected branch").popover(isPresented: $isAdding, arrowEdge: .bottom) {
        TextField("Such as main or release/*", text: $name).textFieldStyle(.roundedBorder).frame(width: 200).padding(12).onSubmit {
          let branch = name.trimmingCharacters(in: .whitespaces)
          guard !branch.isEmpty else { return }
          let finish = { @MainActor in
            name = ""
            isAdding = false
          }
          if branches.contains(branch) { finish() } else { commit(branches + [branch], finish) }
        }
      }
    }
  }
}

/// The row of a repository in the form and, when it is expanded, the rows with its settings.
private struct RepositoryRows: View {
  private enum Source: Hashable { case workspace, own, none }

  let model: WorkspaceSettingsModel
  let workspace: LogbookConfiguration.Workspace
  let repository: LogbookConfiguration.Repository
  let isExpanded: Bool
  let toggle: () -> Void
  let remove: (_ removal: Removal) -> Void
  @State private var isEnteringRemote = false
  @State private var isAddingCheck = false

  private func set(_ setting: ConfigurationEdit.RepositorySetting, saved: @escaping @MainActor () -> Void = {}) {
    model.perform(.setRepository(repository.name, in: workspace.name, setting), saved: saved)
  }

  /// A field can go away together with what it is about, and what was typed there then has no place any more.
  private func commit(_ setting: ConfigurationEdit.RepositorySetting, saved: @escaping @MainActor () -> Void = {}) {
    if model.workspaces.contains(where: { $0.name == workspace.name && $0.repositories.contains(repository) }) {
      set(setting, saved: saved)
    }
  }

  private var summary: String {
    [
      model.isMissing(repository, in: workspace) ? "Not on this Mac" : nil,
      repository.remote.map { $0 == .noRemote ? "No remote" : "Own remote" },
      repository.protectedBranches.map { _ in "Own protected branches" }, repository.checks.isEmpty ? nil : "Checks",
    ].compactMap { $0 }.joined(separator: " · ")
  }

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 9) {
        Image(systemName: "chevron.right").font(.caption.bold()).rotationEffect(.degrees(isExpanded ? 90 : 0)).foregroundStyle(.secondary)
          .frame(width: 12)
        Text(repository.name).fontWeight(.medium).lineLimit(1)
        Spacer()
        Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel(repository.name).accessibilityValue(
      [isExpanded ? "Expanded" : "Collapsed", summary].joined(separator: ", ")
    ).contextMenu {
      let others = model.workspaces.filter { $0.name != workspace.name }
      if !others.isEmpty {
        Menu("Move to") {
          ForEach(others) { other in
            Button(other.name) { model.perform(.moveRepository(repository.name, from: workspace.name, to: other.name)) }
          }
        }.help("Only the entry moves. The folder stays where it is.")
      }
      Button("Remove from \(workspace.name)…", role: .destructive) { remove(.repository(repository.name, from: workspace.name)) }
    }
    // Under the name, which the chevron moves in.
    if isExpanded { Group { details }.padding(.leading, 21) }
  }

  @ViewBuilder private var details: some View {
    Picker(selection: remoteSource) {
      Text("From Workspace").tag(Source.workspace)
      Text("Its Own").tag(Source.own)
      Text("None").tag(Source.none)
    } label: {
      Text("Remote")
      if remoteSource.wrappedValue == .workspace, let remote = workspace.remote(for: repository) { Text(remote).textSelection(.enabled) }
    }
    if remoteSource.wrappedValue == .own { CommittedField("Address", text: ownRemote) { commit(.remote($0.isEmpty ? nil : .address($0))) } }
    Picker(selection: protectedSource) {
      Text("From Workspace").tag(Source.workspace)
      Text("Its Own").tag(Source.own)
    } label: {
      Text("Protected branches")
      if repository.protectedBranches == nil { Text(workspace.protectedBranches.joined(separator: ", ")) }
    }
    if let branches = repository.protectedBranches {
      LabeledContent("Branches") { BranchTokens(branches: branches) { set(.protectedBranches($0), saved: $1) } }
    }
    ForEach(Array(repository.checks.enumerated()), id: \.offset) { index, check in
      HStack {
        CommittedField("Check", text: check) { value in
          var checks = repository.checks
          if value.isEmpty { checks.remove(at: index) } else { checks[index] = value }
          commit(.checks(checks))
        }
        Button {
          set(.checks(repository.checks.filter { $0 != check }))
        } label: {
          Image(systemName: "minus.circle")
        }.buttonStyle(.borderless).accessibilityLabel("Remove check \(check)")
      }
    }
    if isAddingCheck {
      CommittedField("New check", text: "", prompt: "make test") { value in
        commit(.checks(repository.checks + [value])) { isAddingCheck = false }
      }
    } else {
      Button("Add a Check") { isAddingCheck = true }
    }
  }

  private var ownRemote: String {
    if case .address(let address)? = repository.remote { return address }
    return ""
  }

  private var remoteSource: Binding<Source> {
    Binding {
      switch repository.remote {
      case .noRemote?: .none
      case .address?: .own
      case nil: isEnteringRemote ? .own : .workspace
      }
    } set: { source in
      isEnteringRemote = false
      switch source {
      case .workspace: set(.remote(nil))
      case .none: set(.remote(.noRemote))
      case .own:
        // Its own address starts as the one it has now. Without one there is nothing to save until the user types it.
        if let remote = workspace.remote(for: repository) {
          set(.remote(.address(remote)))
        } else {
          if repository.remote != nil { set(.remote(nil)) }
          isEnteringRemote = true
        }
      }
    }
  }

  private var protectedSource: Binding<Source> {
    Binding {
      repository.protectedBranches == nil ? .workspace : .own
    } set: {
      set(.protectedBranches($0 == .own ? workspace.protectedBranches : nil))
    }
  }
}

private struct AddRepositoriesSheet: View {
  let model: WorkspaceSettingsModel
  let workspace: LogbookConfiguration.Workspace
  @Environment(\.dismiss) private var dismiss
  @State private var chosen: Set<String> = []
  @State private var name = ""

  private var found: [String] { model.unlistedRepositories.value(for: workspace.name) ?? [] }
  private var names: [String] {
    let typed = name.trimmingCharacters(in: .whitespaces)
    return found.filter(chosen.contains) + (typed.isEmpty || chosen.contains(typed) ? [] : [typed])
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Add Repositories to \(workspace.name)").font(.headline)
      Group {
        if let failure = model.unlistedRepositories.failure(for: workspace.name) {
          ContentUnavailableView("Couldn’t Look in the Folder", systemImage: "exclamationmark.triangle", description: Text(failure))
        } else if model.unlistedRepositories.value(for: workspace.name) == nil {
          ProgressView("Looking in \(workspace.root)…")
        } else if found.isEmpty {
          Text("Every repository in \(workspace.root) is already listed.").foregroundStyle(.secondary)
        } else {
          List(found, id: \.self) { repository in
            Toggle(
              repository,
              isOn: Binding(
                get: { chosen.contains(repository) }, set: { if $0 { chosen.insert(repository) } else { chosen.remove(repository) } }))
          }.listStyle(.bordered)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      TextField("Name of one that isn’t on this Mac yet", text: $name).textFieldStyle(.roundedBorder)
      HStack {
        if !found.isEmpty {
          Button(chosen.count == found.count ? "Select None" : "Select All") { chosen = chosen.count == found.count ? [] : Set(found) }
        }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Add") { model.perform(.addRepositories(names, to: workspace.name)) { dismiss() } }.keyboardShortcut(.defaultAction)
          .disabled(names.isEmpty)
      }
    }.padding(20).frame(width: 440, height: 420).task { await model.loadUnlistedRepositories(in: workspace) }
  }
}
