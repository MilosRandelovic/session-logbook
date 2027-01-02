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
  /// Looks in a folder that becomes a workspace.
  private(set) var isFindingRepositories = false
  /// Repositories below the folder of a workspace that the configuration doesn’t list yet, by the workspace’s name.
  let unlistedRepositories = Loader<String, [String]>()
  @ObservationIgnored private var lastChange: Task<Bool, Never>?
  @ObservationIgnored private var pendingEdit: (edit: ConfigurationEdit, change: Task<Bool, Never>)?
  private var codeSave: Task<Bool, Never>?
  var selectedName: String?
  var isEditingCode = false
  var code = ""
  /// What the file must still hold when the text in the code view is saved: the text it was typed on top of. After a save was refused because the
  /// file changed, it is the file as it is then, so that saving again replaces that change. Nil when there was no file.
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
  var isSavingCode: Bool { codeSave != nil }

  func load() {
    // A half-written edit in the code view outlives a switch to another window and back.
    guard !hasUnsavedCode else { return }
    errorMessage = nil
    readFile()
  }

  /// Shows the file as it is now. One that can’t be read as a configuration opens in the code view, with the reason in `errorMessage`.
  private func readFile() {
    keepingTypedCode {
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
  private func keepingTypedCode(_ update: () -> Void) {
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
  /// The same edit made twice in a row before it is saved, such as by pressing a button twice, is one change. `saved` is called once it is in
  /// the file.
  @discardableResult func perform(_ edit: ConfigurationEdit, saved finish: @escaping @MainActor () -> Void = {}) -> Task<Bool, Never> {
    if let pendingEdit, pendingEdit.edit == edit { return pendingEdit.change }
    let change = inTurn { [self, document] in
      defer { if pendingEdit?.edit == edit { pendingEdit = nil } }
      do {
        let saved = try await ownedBackgroundTask { [store, configuration] in try configuration.edit(edit, of: document, for: store) }
        keepingTypedCode { show(saved) }
        switch edit {
        case .addWorkspace(let workspace): selectedName = workspace.name
        case .setWorkspace(let name, .name(let newName)) where selectedName == name: selectedName = newName
        default: break
        }
        finish()
        return true
      } catch {
        // Without the line number, because it is a line of the edited text, which the user never sees. Set before the file is read again, because
        // a file that can’t be read has a reason of its own, and that is the one to correct.
        errorMessage = (error as? ConfigurationError)?.message ?? error.localizedDescription
        readFile()
        return false
      }
    }
    pendingEdit = (edit, change)
    return change
  }

  /// One at a time, and without Revert or Back to Form meanwhile, so that the code view then holds the saved text or what the user typed on top of
  /// it. `codeBase` moves only once the text is in the file: when this fails, the text still stands on what the file held before.
  @discardableResult func saveCode() -> Task<Bool, Never> {
    if let codeSave { return codeSave }
    let (saving, base) = (code, codeBase)
    let save = inTurn { [self] in
      defer { codeSave = nil }
      do {
        // Not inside `keepingTypedCode`: text typed back to what the file held before would be replaced by the text just saved.
        show(try await ownedBackgroundTask { [store, configuration] in try configuration.save(saving, replacing: base, for: store) })
        codeBase = saving
        return true
      } catch let error as ConfigurationError where error == .fileChanged {
        readFile()
        codeBase = fileText
        errorMessage =
          "The file changed in the meantime, so your text isn’t saved yet. Save again to replace that change, or Revert to load it."
      } catch { errorMessage = error.localizedDescription }
      return false
    }
    codeSave = save
    return save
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
  private func show(_ saved: ConfigurationStore.Document) {
    document = saved
    unreadableText = nil
    errorMessage = nil
    updateMissingRepositories()
    Task { await changed() }
  }

  func revertCode() {
    guard !isSavingCode else { return }
    showSavedCode()
    load()
  }

  func showForm() {
    guard unreadableText == nil, !hasUnsavedCode, !isSavingCode else { return }
    isEditingCode = false
  }

  func showCode() {
    showSavedCode()
    isEditingCode = true
  }

  /// Goes on when the window closes, as every change does.
  @discardableResult func addWorkspace(_ folder: URL) -> Task<Void, Never>? {
    if let existing = workspaces.first(where: { $0.usesFolder(folder) }) {
      selectedName = existing.name
      return nil
    }
    guard !isFindingRepositories else { return nil }
    isFindingRepositories = true
    return Task { [findRepositories, others = workspaces] in
      do {
        let workspace = try await ownedBackgroundTask {
          LogbookConfiguration.Workspace(folder: folder, besides: others, repositories: try findRepositories(folder))
        }
        _ = await perform(.addWorkspace(workspace)).value
      } catch { errorMessage = error.localizedDescription }
      isFindingRepositories = false
    }
  }

  func loadUnlistedRepositories(in workspace: LogbookConfiguration.Workspace) async {
    let folder = URL(fileURLWithPath: NSString(string: workspace.root).expandingTildeInPath)
    let listed = Set(workspace.repositories.map(\.name))
    await unlistedRepositories.load(workspace.name) { [findRepositories] in try findRepositories(folder).filter { !listed.contains($0) } }
  }
}
