import LogbookCore
import SwiftUI

/// What the user wants to take out of the configuration file. They are asked first, because everything that the file says about it goes too.
enum Removal: Equatable {
  case workspace(String)
  case repository(String, from: String)

  var edit: ConfigurationEdit {
    switch self {
    case .workspace(let name): .removeWorkspace(name)
    case .repository(let name, let workspace): .removeRepository(name, from: workspace)
    }
  }

  var title: String {
    switch self {
    case .workspace(let name): "Remove the workspace “\(name)”?"
    case .repository(let name, let workspace): "Remove “\(name)” from “\(workspace)”?"
    }
  }

  var confirm: String {
    switch self {
    case .workspace: "Remove Workspace"
    case .repository: "Remove Repository"
    }
  }

  var explanation: String {
    switch self {
    case .workspace:
      "This removes it from the configuration file, with what the file says about its repositories. The folder and its repositories stay where they are."
    case .repository: "This removes it from the configuration file, with what the file says about it. Its folder stays where it is."
    }
  }

  func isPossible(in configuration: LogbookConfiguration) -> Bool {
    switch self {
    case .workspace(let name): configuration.workspaces.contains { $0.name == name }
    case .repository(let name, let workspace):
      configuration.workspaces.first { $0.name == workspace }?.repositories.contains { $0.name == name } ?? false
    }
  }
}

extension View {
  func asksAboutRemoval(_ removal: Binding<Removal?>, remove: @escaping (_ removal: Removal) -> Void) -> some View {
    confirmationDialog(
      removal.wrappedValue?.title ?? "",
      isPresented: Binding(get: { removal.wrappedValue != nil }, set: { if !$0 { removal.wrappedValue = nil } }),
      presenting: removal.wrappedValue
    ) { removal in
      Button(removal.confirm, role: .destructive) { remove(removal) }.accessibilityIdentifier("confirm-removal")
    } message: {
      Text($0.explanation)
    }
  }
}
