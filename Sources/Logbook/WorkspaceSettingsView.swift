import AppKit
import LogbookCore
import SwiftUI

package struct WorkspaceSettingsView: View {
  @Bindable private var model: WorkspaceSettingsModel
  @State private var removing: LogbookConfiguration.Workspace?

  package init(model: WorkspaceSettingsModel) { self.model = model }

  package var body: some View {
    VStack(spacing: 0) {
      if model.isEditingCode {
        TextEditor(text: $model.code).font(.system(.body, design: .monospaced)).autocorrectionDisabled().scrollContentBackground(.hidden)
          .padding(8).accessibilityLabel("Configuration file").accessibilityIdentifier("workspace-settings-code")
      } else {
        HStack(spacing: 0) {
          workspaceList.frame(width: 190)
          Divider()
          if let workspace = model.selected {
            WorkspaceForm(model: model, workspace: workspace).id(workspace.name)
          } else {
            ContentUnavailableView {
              Label("No Workspaces", systemImage: "square.stack.3d.up")
            } description: {
              Text("A workspace is a folder with the repositories you want to see in Logbook.")
            } actions: {
              Button("Add Workspace…", action: chooseWorkspace)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      }
      if let message = model.errorMessage {
        Divider()
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout).textSelection(.enabled).fixedSize(
          horizontal: false, vertical: true
        ).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 8).accessibilityIdentifier(
          "workspace-settings-error")
      }
      Divider()
      footer
    }.frame(width: 860, height: 600).onAppear { model.load() }.onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in model.load() }.confirmationDialog(
      "Remove the workspace “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      presenting: removing
    ) { workspace in
      Button("Remove Workspace", role: .destructive) { model.perform(.removeWorkspace(workspace.name)) }
    } message: { _ in
      Text("This removes it from the configuration file. The folder and its repositories stay where they are.")
    }
  }

  private var workspaceList: some View {
    VStack(spacing: 0) {
      List(selection: Binding(get: { model.selected?.name }, set: { model.selectedName = $0 })) {
        ForEach(model.workspaces) { workspace in
          Label(workspace.name, systemImage: "folder").badge(workspace.repositories.count).tag(workspace.name).contextMenu {
            Button("Remove Workspace…", role: .destructive) { removing = workspace }
          }
        }.onMove { source, destination in
          guard let index = source.first else { return }
          model.perform(.moveWorkspace(model.workspaces[index].name, to: index < destination ? destination - 1 : destination))
        }
      }.listStyle(.sidebar).onDeleteCommand { removing = model.selected }.accessibilityIdentifier("workspace-settings-list")
      HStack {
        Button(action: chooseWorkspace) { Label("Add Workspace", systemImage: "plus") }.buttonStyle(.borderless).disabled(
          model.isFindingRepositories)
        Spacer()
        if model.isFindingRepositories { ProgressView().controlSize(.small) }
      }.padding(10)
    }
  }

  private var footer: some View {
    HStack(spacing: 8) {
      Image(systemName: "doc.text").foregroundStyle(.secondary)
      Text("Saved in \(model.fileURL.path.abbreviatedPath)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      Spacer()
      if model.isEditingCode {
        Button("Revert") { model.revertCode() }.disabled(!model.hasUnsavedCode)
        Button("Save") { model.saveCode() }.keyboardShortcut("s", modifiers: .command).disabled(!model.hasUnsavedCode)
        Button("Back to Form") { model.showForm() }.disabled(model.hasUnsavedCode || model.unreadableText != nil).help(
          model.unreadableText != nil ? "Correct the file first" : model.hasUnsavedCode ? "Save or revert your changes first" : "")
      } else {
        Button {
          model.showCode()
        } label: {
          Label("Edit as Code", systemImage: "chevron.left.forwardslash.chevron.right")
        }
      }
    }.font(.callout).padding(.horizontal, 16).padding(.vertical, 10)
  }

  private func chooseWorkspace() {
    guard let folder = chooseFolder(title: "Add Workspace", prompt: "Add Workspace") else { return }
    Task { await model.addWorkspace(folder) }
  }
}

@MainActor private func chooseFolder(title: String, prompt: String) -> URL? {
  let panel = NSOpenPanel()
  panel.title = title
  panel.prompt = prompt
  panel.canChooseFiles = false
  panel.canChooseDirectories = true
  return panel.runModal() == .OK ? panel.url : nil
}

private struct WorkspaceForm: View {
  let model: WorkspaceSettingsModel
  let workspace: LogbookConfiguration.Workspace
  @State private var search = ""
  @State private var expanded: String?
  @State private var isAdding = false

  private var repositories: [LogbookConfiguration.Repository] {
    workspace.repositories.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  @discardableResult private func set(_ setting: ConfigurationEdit.WorkspaceSetting) -> Task<Bool, Never> {
    model.perform(.setWorkspace(workspace.name, setting))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SettingRow("Name") { CommittedField("Name", text: workspace.name) { set(.name($0)) }.frame(width: 220) }
      SettingRow("Folder") {
        CommittedField("Folder", text: workspace.root) { set(.root($0)) }
        Button("Choose…") {
          if let folder = chooseFolder(title: "Workspace Folder", prompt: "Choose") { set(.root(folder.path.abbreviatedPath)) }
        }
      }
      Divider().padding(.vertical, 2)
      SettingRow("Remote") {
        CommittedField("Remote", text: workspace.remote ?? "", prompt: "git@github.com:owner/{name}.git") {
          set(.remote($0.isEmpty ? nil : $0))
        }.help("{name} stands for each repository’s name")
      }
      SettingRow("New worktrees") {
        CommittedField("New worktrees", text: workspace.worktrees ?? "", prompt: "A folder inside each repository") {
          set(.worktrees($0.isEmpty ? nil : $0))
        }
      }
      SettingRow("Protected") { BranchTokens(branches: workspace.protectedBranches) { set(.protectedBranches($0)) } }
      SettingRow("") {
        Text(
          "The remote, new worktrees, protected branches and checks are saved, but Logbook doesn’t use them yet. A branch listed as protected is not yet protected from Clean Up."
        ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Text(workspace.repositories.count == 1 ? "1 repository" : "\(workspace.repositories.count) repositories").font(.headline)
        Spacer()
        TextField("Find", text: $search).textFieldStyle(.roundedBorder).frame(width: 180).accessibilityLabel("Find a repository")
        Button {
          isAdding = true
        } label: {
          Label("Add", systemImage: "plus")
        }.accessibilityLabel("Add Repositories").accessibilityIdentifier("workspace-settings-add-repositories")
      }.padding(.top, 8)
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(repositories) { repository in
            RepositoryRow(
              model: model, workspace: workspace, repository: repository, isExpanded: expanded == repository.name,
              toggle: { expanded = expanded == repository.name ? nil : repository.name })
            Divider()
          }
        }
      }.background(.background).clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
    }.padding(.horizontal, 20).padding(.vertical, 16).sheet(isPresented: $isAdding) {
      AddRepositoriesSheet(model: model, workspace: workspace)
    }
  }
}

private struct SettingRow<Content: View>: View {
  let title: String
  let content: Content

  init(_ title: String, @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }

  var body: some View {
    HStack(spacing: 12) {
      Text(title).foregroundStyle(.secondary).frame(width: 105, alignment: .trailing).accessibilityHidden(true)
      content
      Spacer(minLength: 0)
    }
  }
}

/// Saves when editing ends. A value that could not be saved stays in the field so it can be corrected.
private struct CommittedField: View {
  let title: String
  let text: String
  let prompt: String
  let commit: (_ text: String) -> Task<Bool, Never>
  @State private var draft: String
  @State private var saving: String?
  @FocusState private var isFocused: Bool

  init(_ title: String, text: String, prompt: String = "", commit: @escaping (_ text: String) -> Task<Bool, Never>) {
    self.title = title
    self.text = text
    self.prompt = prompt
    self.commit = commit
    _draft = State(initialValue: text)
  }

  var body: some View {
    TextField(title, text: $draft, prompt: Text(prompt)).labelsHidden().textFieldStyle(.roundedBorder).focused($isFocused).onSubmit(save)
      .onChange(of: isFocused) { _, focused in if !focused { save() } }.onChange(of: text) { previous, value in
        // Text typed since the value was handed over to be saved stays.
        if [previous, saving].contains(trimmedDraft) { draft = value }
      }.accessibilityLabel(title)
  }

  private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespaces) }

  private func save() {
    let value = trimmedDraft
    // Return and then leaving the field would otherwise save one value twice.
    guard value != text, value != saving else { return }
    saving = value
    let change = commit(value)
    Task {
      _ = await change.value
      if saving == value { saving = nil }
    }
  }
}

private struct BranchTokens: View {
  let branches: [String]
  let commit: (_ branches: [String]) -> Task<Bool, Never>
  @State private var isAdding = false
  @State private var name = ""

  var body: some View {
    ForEach(branches, id: \.self) { branch in
      HStack(spacing: 4) {
        Text(branch)
        Button {
          _ = commit(branches.filter { $0 != branch })
        } label: {
          Image(systemName: "xmark").font(.caption2.bold())
        }.buttonStyle(.plain).accessibilityLabel("Stop protecting \(branch)")
      }.font(.callout.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 3).background(
        Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
    }
    Button {
      isAdding = true
    } label: {
      Image(systemName: "plus")
    }.accessibilityLabel("Add protected branch").popover(isPresented: $isAdding, arrowEdge: .bottom) {
      TextField("Branch name", text: $name).textFieldStyle(.roundedBorder).frame(width: 200).padding(12).onSubmit {
        let branch = name.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty else { return }
        let change = branches.contains(branch) ? nil : commit(branches + [branch])
        Task {
          guard await change?.value ?? true else { return }
          name = ""
          isAdding = false
        }
      }
    }
  }
}

private struct RepositoryRow: View {
  private enum Source: Hashable { case workspace, own, none }

  let model: WorkspaceSettingsModel
  let workspace: LogbookConfiguration.Workspace
  let repository: LogbookConfiguration.Repository
  let isExpanded: Bool
  let toggle: () -> Void
  @State private var isEnteringRemote = false
  @State private var isAddingCheck = false

  @discardableResult private func set(_ setting: ConfigurationEdit.RepositorySetting) -> Task<Bool, Never> {
    model.perform(.setRepository(repository.name, in: workspace.name, setting))
  }

  private var summary: String {
    [
      model.isMissing(repository, in: workspace) ? "Not on this Mac" : nil,
      repository.remote.map { $0 == .noRemote ? "No remote" : "Own remote" },
      repository.protectedBranches.map { _ in "Own protected branches" }, repository.checks.isEmpty ? nil : "Checks",
    ].compactMap { $0 }.joined(separator: " · ")
  }

  var body: some View {
    VStack(spacing: 0) {
      Button(action: toggle) {
        HStack(spacing: 9) {
          Image(systemName: "chevron.right").font(.caption.bold()).rotationEffect(.degrees(isExpanded ? 90 : 0)).foregroundStyle(.secondary)
          Text(repository.name).fontWeight(.medium).lineLimit(1)
          Spacer()
          Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }.padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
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
        Button("Remove from \(workspace.name)", role: .destructive) {
          model.perform(.removeRepository(repository.name, from: workspace.name))
        }
      }
      if isExpanded { details.padding(.horizontal, 14).padding(.top, 4).padding(.bottom, 12) }
    }
  }

  private var details: some View {
    VStack(alignment: .leading, spacing: 8) {
      SettingRow("Remote") {
        Picker("Remote", selection: remoteSource) {
          Text("From Workspace").tag(Source.workspace)
          Text("Its Own").tag(Source.own)
          Text("None").tag(Source.none)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        if remoteSource.wrappedValue == .workspace, let remote = workspace.remote(for: repository) {
          Text(remote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
      }
      if remoteSource.wrappedValue == .own {
        SettingRow("") { CommittedField("Repository remote", text: ownRemote) { set(.remote($0.isEmpty ? nil : .address($0))) } }
      }
      SettingRow("Protected") {
        Picker("Protected branches", selection: protectedSource) {
          Text("From Workspace").tag(Source.workspace)
          Text("Its Own").tag(Source.own)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        if let branches = repository.protectedBranches {
          BranchTokens(branches: branches) { set(.protectedBranches($0)) }
        } else {
          Text(workspace.protectedBranches.joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      ForEach(Array(repository.checks.enumerated()), id: \.offset) { index, check in
        SettingRow(index == 0 ? "Checks" : "") {
          CommittedField("Check", text: check) { value in
            var checks = repository.checks
            if value.isEmpty { checks.remove(at: index) } else { checks[index] = value }
            return set(.checks(checks))
          }
          Button {
            set(.checks(repository.checks.filter { $0 != check }))
          } label: {
            Image(systemName: "minus.circle")
          }.buttonStyle(.borderless).accessibilityLabel("Remove check \(check)")
        }
      }
      SettingRow(repository.checks.isEmpty ? "Checks" : "") {
        if isAddingCheck {
          CommittedField("New check", text: "", prompt: "make test") { value in
            let change = set(.checks(repository.checks + [value]))
            Task { if await change.value { isAddingCheck = false } }
            return change
          }
        } else {
          Button("Add a Command") { isAddingCheck = true }
        }
      }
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
  @State private var found: [String] = []
  @State private var chosen: Set<String> = []
  @State private var name = ""
  @State private var isSaving = false

  private var names: [String] {
    let typed = name.trimmingCharacters(in: .whitespaces)
    return found.filter(chosen.contains) + (typed.isEmpty || chosen.contains(typed) ? [] : [typed])
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Add Repositories to \(workspace.name)").font(.headline)
      Group {
        if model.isFindingRepositories {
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
        Button("Add") {
          isSaving = true
          let change = model.perform(.addRepositories(names, to: workspace.name))
          Task {
            if await change.value { dismiss() }
            isSaving = false
          }
        }.keyboardShortcut(.defaultAction).disabled(names.isEmpty || isSaving)
      }
    }.padding(20).frame(width: 440, height: 420).task { found = await model.unlistedRepositories(in: workspace) }
  }
}
