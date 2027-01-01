import Foundation
import LogbookCore
import Observation

/// The Workspaces settings: each change is written to the configuration file as soon as it is made.
@MainActor @Observable package final class WorkspaceSettingsModel {
  @ObservationIgnored private let store: LogbookStore
  @ObservationIgnored private let configuration: ConfigurationStore
  @ObservationIgnored private let findRepositories: @Sendable (_ folder: URL) throws -> [String]
  @ObservationIgnored private let changed: @MainActor () async -> Void
  private(set) var document: ConfigurationStore.Document?
  /// The file as it is on disk while it can’t be read as a configuration, so the code view can show what to correct.
  private(set) var unreadableText: String?
  private(set) var errorMessage: String?
  private(set) var missingRepositories: Set<String> = []
  private(set) var isFindingRepositories = false
  var selectedName: String?
  var isEditingCode = false
  var code = ""

  package init(
    store: LogbookStore, configuration: ConfigurationStore, findRepositories: @escaping @Sendable (_ folder: URL) throws -> [String],
    changed: @escaping @MainActor () async -> Void
  ) {
    self.store = store
    self.configuration = configuration
    self.findRepositories = findRepositories
    self.changed = changed
  }

  var fileURL: URL { configuration.fileURL }
  var workspaces: [LogbookConfiguration.Workspace] { document?.configuration.workspaces ?? [] }
  var selected: LogbookConfiguration.Workspace? { workspaces.first { $0.name == selectedName } ?? workspaces.first }
  var savedText: String { unreadableText ?? document?.text ?? "" }
  var hasUnsavedCode: Bool { isEditingCode && code != savedText }

  func load() {
    // A half-written edit in the code view outlives a switch to another window and back.
    guard !hasUnsavedCode else { return }
    errorMessage = nil
    readFile()
    if unreadableText != nil { isEditingCode = true }
    code = savedText
  }

  private func readFile() {
    do {
      document = try configuration.read()
      unreadableText = nil
    } catch {
      unreadableText = (try? configuration.readText()) ?? ""
      errorMessage = error.localizedDescription
    }
    updateMissingRepositories()
  }

  private func updateMissingRepositories() {
    missingRepositories = Set(
      workspaces.flatMap { workspace in
        workspace.repositories.map { path(of: $0.name, in: workspace) }.filter { !FileManager.default.fileExists(atPath: $0) }
      })
  }

  func isMissing(_ repository: LogbookConfiguration.Repository, in workspace: LogbookConfiguration.Workspace) -> Bool {
    missingRepositories.contains(path(of: repository.name, in: workspace))
  }

  private func path(of repository: String, in workspace: LogbookConfiguration.Workspace) -> String {
    NSString(string: workspace.root).expandingTildeInPath + "/" + repository
  }

  /// False leaves the file as it was, with the reason in `errorMessage`.
  @discardableResult func perform(_ edit: ConfigurationEdit) -> Bool {
    do {
      document = try configuration.edit(edit, of: document, for: store)
      finishChange(after: edit)
      return true
    } catch {
      let message = (error as? ConfigurationError)?.message ?? error.localizedDescription
      readFile()
      errorMessage = message
      return false
    }
  }

  private func finishChange(after edit: ConfigurationEdit?) {
    errorMessage = nil
    switch edit {
    case .addWorkspace(let workspace): selectedName = workspace.name
    case .setWorkspace(let name, .name(let newName)) where selected?.name != newName || selectedName == name: selectedName = newName
    default: break
    }
    code = savedText
    updateMissingRepositories()
    Task { await changed() }
  }

  func saveCode() {
    do {
      document = try configuration.save(code, replacing: unreadableText ?? document?.text, for: store)
      unreadableText = nil
      finishChange(after: nil)
    } catch let error as ConfigurationError where error == .changedElsewhere {
      let text = code
      readFile()
      code = text
      errorMessage =
        "The file was changed elsewhere, so your text isn’t saved yet. Save again to replace that change, or Revert to load it."
    } catch { errorMessage = error.localizedDescription }
  }

  func revertCode() {
    code = savedText
    load()
  }

  func showForm() {
    guard unreadableText == nil, !hasUnsavedCode else { return }
    isEditingCode = false
  }

  func showCode() {
    code = savedText
    isEditingCode = true
  }

  func addWorkspace(_ folder: URL) async {
    if let existing = workspaces.first(where: { $0.usesFolder(folder) }) {
      selectedName = existing.name
      return
    }
    let others = workspaces
    let workspace = await finding { [findRepositories] in
      LogbookConfiguration.Workspace(folder: folder, besides: others, repositories: try findRepositories(folder))
    }
    if let workspace { perform(.addWorkspace(workspace)) }
  }

  /// Repositories below the workspace’s folder that the configuration does not list yet.
  func unlistedRepositories(in workspace: LogbookConfiguration.Workspace) async -> [String] {
    let folder = URL(fileURLWithPath: NSString(string: workspace.root).expandingTildeInPath)
    let listed = Set(workspace.repositories.map(\.name))
    return await finding { [findRepositories] in try findRepositories(folder).filter { !listed.contains($0) } } ?? []
  }

  private func finding<Result: Sendable>(_ find: @escaping @Sendable () throws -> Result) async -> Result? {
    isFindingRepositories = true
    defer { isFindingRepositories = false }
    do { return try await ownedBackgroundTask(find) } catch is CancellationError { return nil } catch {
      errorMessage = error.localizedDescription
      return nil
    }
  }
}
