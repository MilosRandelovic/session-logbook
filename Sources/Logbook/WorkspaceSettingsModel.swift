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
  @ObservationIgnored private var lastChange: Task<Bool, Never>?
  @ObservationIgnored private var pendingEdit: (edit: ConfigurationEdit, change: Task<Bool, Never>)?
  var selectedName: String?
  var isEditingCode = false
  var code = ""
  /// What the text in the code view was typed on top of: the file as it was then, or text handed over to be saved. Nil when there was no file.
  @ObservationIgnored private var codeBase: String?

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
  private var fileText: String? { unreadableText ?? document?.text }
  var savedText: String { fileText ?? "" }
  var hasUnsavedCode: Bool { isEditingCode && code != savedText }

  func load() {
    // A half-written edit in the code view outlives a switch to another window and back.
    guard !hasUnsavedCode else { return }
    errorMessage = nil
    readFile()
  }

  /// Opens the code view for a file that can’t be read as a configuration, with the reason in `errorMessage`.
  private func readFile() {
    updating {
      do {
        document = try configuration.read()
        unreadableText = nil
      } catch {
        unreadableText = (try? configuration.readText()) ?? ""
        errorMessage = error.localizedDescription
      }
    }
    if unreadableText != nil { isEditingCode = true }
    updateMissingRepositories()
  }

  /// Text typed in the code view stays when the file changes under it, and so does `codeBase`, so saving that text doesn’t undo the change.
  private func updating(_ update: () -> Void) {
    let isTyped = hasUnsavedCode
    update()
    if !isTyped { showSavedCode() }
  }

  private func showSavedCode() {
    code = savedText
    codeBase = fileText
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
  ///
  /// The change is made to the document that is shown now, not to what an earlier change leaves. A list of branches, for example, is saved
  /// whole, so one put together before an earlier change was shown would undo that change. It is refused like a change made elsewhere instead.
  /// The same edit made again before it is saved, such as by pressing a button twice, is one change.
  @discardableResult func perform(_ edit: ConfigurationEdit) -> Task<Bool, Never> {
    if let pendingEdit, pendingEdit.edit == edit { return pendingEdit.change }
    let change = inTurn { [self, document] in
      defer { if pendingEdit?.edit == edit { pendingEdit = nil } }
      do {
        finish(
          try await ownedBackgroundTask { [store, configuration] in try configuration.edit(edit, of: document, for: store) }, after: edit)
        return true
      } catch {
        errorMessage = (error as? ConfigurationError)?.message ?? error.localizedDescription
        readFile()
        return false
      }
    }
    pendingEdit = (edit, change)
    return change
  }

  @discardableResult func saveCode() -> Task<Bool, Never> {
    let (saving, base) = (code, codeBase)
    // More text typed while this is being saved is typed on top of it.
    codeBase = saving
    return inTurn { [self] in
      // Save was pressed twice, and the first time saved this text.
      guard saving != savedText else { return true }
      do {
        let saved = try await ownedBackgroundTask { [store, configuration] in try configuration.save(saving, replacing: base, for: store) }
        finish(saved)
        return true
      } catch let error as ConfigurationError where error == .fileChanged {
        readFile()
        codeBase = fileText
        errorMessage =
          "The file changed in the meantime, so your text isn’t saved yet. Save again to replace that change, or Revert to load it."
      } catch {
        if codeBase == saving { codeBase = base }
        errorMessage = error.localizedDescription
      }
      return false
    }
  }

  /// Saving waits for the store, which another process can hold, so it happens in the background. Changes follow each other, so that the
  /// message about a refused one is not cleared by an earlier one that was saved. Nothing cancels them: the user made the change, and closing
  /// the window does not take it back.
  private func inTurn(_ change: @escaping @MainActor () async -> Bool) -> Task<Bool, Never> {
    let earlier = lastChange
    let task = Task {
      _ = await earlier?.value
      return await change()
    }
    lastChange = task
    return task
  }

  /// Shows what was saved and lets the app load it.
  private func finish(_ saved: ConfigurationStore.Document, after edit: ConfigurationEdit? = nil) {
    updating {
      document = saved
      unreadableText = nil
    }
    errorMessage = nil
    switch edit {
    case .addWorkspace(let workspace): selectedName = workspace.name
    case .setWorkspace(let name, .name(let newName)) where selectedName == name: selectedName = newName
    default: break
    }
    updateMissingRepositories()
    Task { await changed() }
  }

  func revertCode() {
    showSavedCode()
    load()
  }

  func showForm() {
    guard unreadableText == nil, !hasUnsavedCode else { return }
    isEditingCode = false
  }

  func showCode() {
    showSavedCode()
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
    if let workspace { _ = await perform(.addWorkspace(workspace)).value }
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
