import Foundation
import LogbookCore
import SwiftUI

struct ScanDiagnosticGroup: Identifiable {
  let scope: ScanDiagnostic.Scope
  let title: String
  let path: String?
  let issues: [ScanDiagnostic]
  var id: ScanDiagnostic.Scope { scope }

  static func groups(issues: [ScanDiagnostic], workspaces: [WorkspaceRoot]) -> [ScanDiagnosticGroup] {
    var order: [ScanDiagnostic.Scope] = []
    var grouped: [ScanDiagnostic.Scope: [ScanDiagnostic]] = [:]
    for issue in issues {
      if grouped[issue.scope] == nil { order.append(issue.scope) }
      if grouped[issue.scope]?.contains(issue) != true { grouped[issue.scope, default: []].append(issue) }
    }
    return order.map { scope in
      let title: String
      let path: String?
      switch scope {
      case .general:
        title = "Scan"
        path = nil
      case .workspace(let value):
        title = "Workspace · \(workspaceNames(of: scope, workspaces: workspaces) ?? URL(fileURLWithPath: value).lastPathComponent)"
        path = value
      case .repository(let value):
        let repository = URL(fileURLWithPath: value).lastPathComponent
        title = workspaceNames(of: scope, workspaces: workspaces).map { "\($0) · \(repository)" } ?? "Repository · \(repository)"
        path = value
      case .harnessStore(let value):
        title = "Harness activity"
        path = value
      }
      return ScanDiagnosticGroup(scope: scope, title: title, path: path, issues: grouped[scope] ?? [])
    }
  }

  private static func workspaceNames(of scope: ScanDiagnostic.Scope, workspaces: [WorkspaceRoot]) -> String? {
    let names = workspaces.concerned(by: scope).map(\.name)
    return names.isEmpty ? nil : names.joined(separator: ", ")
  }
}

extension [WorkspaceRoot] {
  /// Those a diagnostic is about: all that list the repository at its path, or else the innermost one around that path. No workspace lists a
  /// worktree, so its problem goes to the one it is in. This goes by the text alone and never authorizes looking at the path.
  func concerned(by scope: ScanDiagnostic.Scope) -> [WorkspaceRoot] {
    switch scope {
    case .general, .harnessStore: return []
    case .workspace(let path): return closest { $0.contains(diagnosticPath: path) }.map { [$0] } ?? []
    case .repository(let path):
      let listing = filter { $0.repositories.contains { macOSRootAlias($0) == path } }
      return listing.isEmpty ? concerned(by: .workspace(path)) : listing
    }
  }
}

private extension WorkspaceRoot {
  func contains(diagnosticPath: String) -> Bool {
    ([path] + aliases).map(macOSRootAlias).contains { diagnosticPath == $0 || diagnosticPath.path(below: $0) != nil }
  }
}

struct ScanDiagnosticsView: View {
  let issues: [ScanDiagnostic]
  let workspaces: [WorkspaceRoot]
  let isScanning: Bool
  let retry: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Scan details").font(.headline)
      Text(
        issues.contains { $0.kind == .inventory }
          ? "Some repositories, branches or worktrees could not be inspected. Saved claims remain available; missing discoveries are not proof that no work exists."
          : "Branch inventory is available, but some activity evidence could not be verified. Stale and Drifted may miss recent work."
      ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          ForEach(ScanDiagnosticGroup.groups(issues: issues, workspaces: workspaces)) { group in
            VStack(alignment: .leading, spacing: 6) {
              Text(group.title).font(.subheadline.weight(.semibold))
              if let path = group.path { Text((path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary) }
              ForEach(Array(group.issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: 2) {
                  Text(issue.kind == .inventory ? "Inventory" : "Activity").font(.caption).foregroundStyle(.secondary)
                  Text(issue.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }.padding(.trailing, 8).textSelection(.enabled)
      }.frame(maxHeight: 300)
      Text(
        "Reload retries the configured workspaces. If a folder is unavailable, restore it, or remove the workspace and add it again. Historical sessions may remain unverifiable."
      ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Reload", action: retry).disabled(isScanning).accessibilityIdentifier("scan-diagnostics-reload")
      }
    }.padding(20).frame(width: 440)
  }
}
