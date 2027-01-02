import Foundation
import LogbookCore

let repositoryTools: [ToolDefinition] = [
  ToolDefinition(
    name: "list_repositories",
    description:
      "List the repositories in the user's configuration with their checkouts: the main one and every worktree, each with its branch, uncommitted changes and the sessions that claim it. Also says which branches are protected, in which folder new worktrees go and which checks the user runs. Follow these rules: make a new worktree with git worktree add in worktreeFolder, and if that folder is inside the repository and not ignored, list it in the info/exclude file of the repository first. Results can be provisional: inspect scanComplete and scanDiagnostics.",
    inputSchema: ObjectSchema(properties: [
      "repositoryPath": PropertySchema(type: "string", description: "Absolute path of one repository, or of one of its worktrees.")
    ]))
]

private struct RepositoryPayload: Encodable {
  struct Checkout: Encodable {
    struct Claim: Encodable {
      let workId: String
      let harness: String
      let sessionId: String
      let status: WorkStatus
      let summary: String
      let stale: Bool
    }

    let path: String
    let isMain: Bool
    let state: String
    let branch: String?
    let head: String
    let upstream: String?
    let upstreamGone: Bool
    let ahead: Int?
    let behind: Int?
    let aheadOfDefault: Int?
    let merged: Bool
    let changedFiles: Int?
    let conflictedFiles: Int?
    let claims: [Claim]
  }

  let name: String
  let path: String
  let workspace: String
  let state: String
  let defaultBranch: String?
  let remote: String?
  let protectedBranches: [String]?
  let worktreeFolder: String?
  let checks: [String]?
  let checkouts: [Checkout]
}

private struct RepositoryListPayload: Encodable {
  let count: Int
  let repositories: [RepositoryPayload]
  let scanComplete: Bool
  let scanDiagnostics: [String]
}

extension MCPServer {
  func callRepositoryTool(id: JSONValue, name: String, arguments: JSONValue?, evaluatedAt: Date, configurationProblem: String?) throws
    -> Bool
  {
    switch name {
    case "list_repositories":
      let arguments = try ToolArguments(arguments, allowedKeys: ["repositoryPath"])
      let scan = try localScan(
        evaluatedAt: evaluatedAt, repositoryPath: arguments.optionalString("repositoryPath"), configurationProblem: configurationProblem)
      let claims = scan.items.filter(\.status.isOpen)
      let repositories = scan.repositories.filter { repository in scan.repositoryPath.map(repository.isAt) ?? true }.map {
        payload(of: $0, claims: claims, workspaces: scan.workspaces, areRulesKnown: configurationProblem == nil, evaluatedAt: evaluatedAt)
      }
      respond(
        id: id,
        result: toolResult(
          summary: (repositories.isEmpty
            ? "No matching repository is in the configuration."
            : "Found \(repositories.count == 1 ? "1 repository" : "\(repositories.count) repositories").")
            + (scan.diagnostics.isEmpty ? "" : " Discovery was incomplete; see scanDiagnostics."),
          payload: RepositoryListPayload(
            count: repositories.count, repositories: repositories, scanComplete: scan.diagnostics.isEmpty, scanDiagnostics: scan.diagnostics
          )))
    default: return false
    }
    return true
  }

  private func payload(
    of repository: RepositoryStatus, claims: [WorkItem], workspaces: [WorkspaceRoot], areRulesKnown: Bool, evaluatedAt: Date
  ) -> RepositoryPayload {
    // Without the file nobody knows what the user decided, and an agent must not take the defaults for it.
    let settings = areRulesKnown ? settings(of: repository, workspaces) : nil
    return RepositoryPayload(
      name: repository.name, path: repository.path, workspace: workspaces.first { $0.id == repository.workspaceID }?.name ?? "",
      state: repository.condition.name, defaultBranch: repository.defaultBranch,
      remote: settings?.remote.map(RemoteAddress.withoutCredentials), protectedBranches: settings?.protectedBranches,
      worktreeFolder: settings?.worktreeFolder(ofRepositoryAt: repository.path), checks: settings?.checks,
      checkouts: repository.checkouts.map { checkout in
        // Nothing says how far a branch is from an upstream that was deleted, and a zero would read as pushed.
        let upstream = checkout.upstream.flatMap { $0.isGone ? nil : $0 }
        return .init(
          path: checkout.path, isMain: checkout.path == repository.path, state: checkout.location.name, branch: checkout.branch,
          head: checkout.head, upstream: checkout.upstream?.name, upstreamGone: checkout.upstream?.isGone ?? false, ahead: upstream?.ahead,
          behind: upstream?.behind, aheadOfDefault: checkout.aheadOfDefault, merged: checkout.isMerged,
          changedFiles: checkout.changes?.count, conflictedFiles: checkout.changes?.conflictCount,
          claims: claims.filter { ActivityReconciler().claimMatches($0, checkout: checkout, of: repository, workspaces: workspaces) }.map {
            .init(
              workId: $0.id, harness: $0.harness, sessionId: $0.sessionID, status: $0.status, summary: $0.summary,
              stale: $0.isStale(at: evaluatedAt))
          })
      })
  }

  private func settings(of repository: RepositoryStatus, _ workspaces: [WorkspaceRoot]) -> LogbookConfiguration.Settings {
    configured.settings(ofRepositoryAt: repository.path, in: workspaces.first { $0.id == repository.workspaceID })
  }
}

extension RepositoryStatus {
  /// The path of one of its checkouts, also when a link leads there.
  func isAt(_ path: String) -> Bool {
    let path = canonicalWorkspacePath(path)
    return ([self.path] + checkouts.map(\.path)).contains { canonicalWorkspacePath($0) == path }
  }
}

private extension RepositoryStatus.Condition {
  var name: String {
    switch self {
    case .read: "read"
    case .absent: "absent"
    case .unreadable: "unreadable"
    }
  }
}

private extension CheckoutStatus.Location {
  var name: String {
    switch self {
    case .inWorkspace: "read"
    case .outsideWorkspaces: "outside-workspaces"
    case .unreachable: "unreachable"
    }
  }
}
