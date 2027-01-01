import AppKit

/// Asks for folders that are already there. Empty when none was chosen.
@MainActor func chooseFolders(title: String, message: String = "", prompt: String, allowsSeveral: Bool = true) -> [URL] {
  let panel = NSOpenPanel()
  panel.title = title
  panel.message = message
  panel.prompt = prompt
  panel.canChooseFiles = false
  panel.canChooseDirectories = true
  panel.allowsMultipleSelection = allowsSeveral
  panel.canCreateDirectories = false
  return panel.runModal() == .OK ? panel.urls : []
}

extension LogbookModel {
  func chooseWorkspaces() {
    addWorkspaces(
      chooseFolders(
        title: "Add Workspace Folders", message: "Logbook adds each folder as a workspace, with the Git repositories it finds inside.",
        prompt: "Add Workspace"))
  }
}
