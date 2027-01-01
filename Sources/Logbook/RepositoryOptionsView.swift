import LogbookCore
import SwiftUI

/// The View options of the Repositories sidebar.
struct RepositoryOptionsView: View {
  @Binding var options: RepositoryViewOptions
  let workspaces: [WorkspaceRoot]
  let repositories: [RepositoryEntry]
  let date: Date

  /// The agents that are there to choose, and the chosen one even when it is gone.
  private var agents: [String] {
    var names = Set(repositories.flatMap(\.checkouts).compactMap { $0.harness(at: date) }.map(ActivityReconciler.canonicalHarness))
    if case .harness(let name) = options.agent { names.insert(name) }
    return names.sorted()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("View options").font(.headline)
        Spacer()
        Button("Reset") { options = RepositoryViewOptions() }.buttonStyle(.link).disabled(options == RepositoryViewOptions())
          .accessibilityIdentifier("repository-options-reset")
      }
      choice("Worktrees", $options.worktrees) {
        Text("All repositories").tag(RepositoryViewOptions.Worktrees.all)
        Text("With worktrees").tag(RepositoryViewOptions.Worktrees.with)
        Text("Without").tag(RepositoryViewOptions.Worktrees.without)
      }
      HStack {
        Text("Show worktrees in the list").accessibilityHidden(true)
        Spacer()
        Toggle("Show worktrees in the list", isOn: $options.showsWorktrees).toggleStyle(.switch).labelsHidden().controlSize(.small)
          .accessibilityIdentifier("repository-options-show-worktrees")
      }
      VStack(alignment: .leading, spacing: 6) {
        heading("Workspaces")
        ForEach(workspaces) { workspace in
          HStack {
            Toggle(workspace.name, isOn: isShown(workspace))
            Spacer()
            Text("\(repositories.count { $0.workspaceID == workspace.id })").foregroundStyle(.secondary)
          }
        }
      }
      choice("Checked out", $options.checkedOut) {
        Text("Any branch").tag(RepositoryViewOptions.CheckedOut.any)
        Text("Default").tag(RepositoryViewOptions.CheckedOut.defaultBranch)
        Text("Not default").tag(RepositoryViewOptions.CheckedOut.otherBranch)
      }
      choice("Agent", $options.agent) {
        Text("Any").tag(RepositoryViewOptions.Agent.any)
        ForEach(agents, id: \.self) { Text($0.displayHarnessName).tag(RepositoryViewOptions.Agent.harness($0)) }
        Text("None").tag(RepositoryViewOptions.Agent.none)
      }
      choice("Remote", $options.remote) {
        Text("Any").tag(RepositoryViewOptions.Remote.any)
        Text("Published").tag(RepositoryViewOptions.Remote.published)
        Text("Not published").tag(RepositoryViewOptions.Remote.unpublished)
      }
      choice("Sort by", $options.order) {
        Text("Name").tag(RepositoryViewOptions.Order.name)
        Text("Last commit").tag(RepositoryViewOptions.Order.lastCommit)
        Text("Most behind").tag(RepositoryViewOptions.Order.mostBehind)
      }
    }.padding(16).frame(width: 340)
  }

  private func heading(_ title: String) -> some View { Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary) }

  private func choice<Value: Hashable, Choices: View>(_ title: String, _ selection: Binding<Value>, @ViewBuilder choices: () -> Choices)
    -> some View
  {
    VStack(alignment: .leading, spacing: 5) {
      heading(title).accessibilityHidden(true)
      Picker(title, selection: selection, content: choices).pickerStyle(.segmented).labelsHidden()
    }
  }

  private func isShown(_ workspace: WorkspaceRoot) -> Binding<Bool> {
    Binding {
      !options.hiddenWorkspaces.contains(workspace.path)
    } set: { isShown in
      if isShown { options.hiddenWorkspaces.remove(workspace.path) } else { options.hiddenWorkspaces.insert(workspace.path) }
    }
  }
}
