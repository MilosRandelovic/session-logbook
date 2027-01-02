import Foundation
import LogbookCore

let repositoryTools: [ToolDefinition] = [
  ToolDefinition(
    name: "list_repositories",
    description:
      "List the repositories in the user's configuration with their checkouts: the main one and every worktree, each with its branch, uncommitted changes and the sessions that claim it. Also says which branches are protected, where new worktrees go and which checks the user runs. Follow these rules. Results can be provisional: inspect scanComplete and scanDiagnostics.",
    inputSchema: ObjectSchema(properties: [
      "repositoryPath": PropertySchema(type: "string", description: "Absolute path of one repository, or of one of its worktrees.")
    ])),
  ToolDefinition(
    name: "create_worktree",
    description:
      "Check a branch out in a new worktree, in the folder that the user's configuration names. A branch that is only on a remote continues from there. Any other branch that does not exist yet is created from the default branch, or from startingFrom. Nothing is fetched. Call register_work for it afterwards.",
    inputSchema: ObjectSchema(
      properties: [
        "repositoryPath": PropertySchema(type: "string", description: "Absolute path of a repository in the user's configuration."),
        "branch": PropertySchema(type: "string", description: "The branch to check out, such as feature/search."),
        "startingFrom": PropertySchema(
          type: "string", description: "The branch to start a new one from, such as main or origin/main. Omit it for an existing branch."),
      ], required: ["repositoryPath", "branch"])),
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

private struct WorktreePayload: Encodable {
  let repositoryPath: String
  let worktreePath: String
  let branch: String
  let createdBranch: Bool
  let startedFrom: String?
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
    case "create_worktree":
      let arguments = try ToolArguments(arguments, allowedKeys: ["repositoryPath", "branch", "startingFrom"])
      // Where the folder goes depends on the configuration.
      if let configurationProblem { throw LogbookError.invalid(configurationProblem) }
      let worktree = try createWorktree(
        for: arguments.requiredString("branch").trimmingCharacters(in: .whitespacesAndNewlines),
        startingFrom: arguments.optionalString("startingFrom"), in: arguments.requiredString("repositoryPath"))
      respond(
        id: id,
        result: toolResult(
          summary: "Checked out \(worktree.branch) in \(worktree.worktreePath). Claim it with register_work.", payload: worktree))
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
      worktreeFolder: settings.map { $0.worktrees ?? LogbookConfiguration.defaultWorktrees }, checks: settings?.checks,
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

  private func createWorktree(for branch: String, startingFrom start: String?, in path: String) throws -> WorktreePayload {
    let snapshot = try store.snapshot(repositoryPath: path)
    let (workspaces, path) = (snapshot.workspaces, snapshot.repositoryPath ?? path)
    // Only this repository is looked at, whichever workspaces list others.
    let scanned = workspaces.compactMap { workspace -> WorkspaceRoot? in
      var workspace = workspace
      workspace.repositories = workspace.repositories.filter { canonicalWorkspacePath($0) == canonicalWorkspacePath(path) }
      return workspace.repositories.isEmpty ? nil : workspace
    }.prefix(1)
    let scan = scanned.isEmpty ? nil : discovery.waitForScan(in: Array(scanned))
    guard let repository = scan?.repositories.first else {
      throw LogbookError.invalid("\(path) is not a repository in the user's configuration. list_repositories shows those that are.")
    }
    guard repository.condition == .read else { throw LogbookError.invalid(scan?.diagnostics.first ?? "There is no repository in \(path).") }
    let branches = try writer.reader.branches(at: repository.path, in: workspaces)
    let destination = BranchDestination.worktree(
      for: branch, besides: repository.worktrees.map(\.path), settings: settings(of: repository, workspaces))
    let isNew = !branches.contains { !$0.isRemote && $0.name == branch }
    guard isNew else {
      guard start == nil else { throw LogbookError.invalid("\(branch) exists already, so it can't start from another branch.") }
      let folder = try writer.checkOut(branch, destination, at: repository.path, in: workspaces)
      return WorktreePayload(
        repositoryPath: repository.path, worktreePath: folder ?? "", branch: branch, createdBranch: false, startedFrom: nil)
    }
    guard !branches.contains(where: { $0.isRemote && $0.name == branch }) else {
      throw LogbookError.invalid("\(branch) is the branch of a remote. Leave out the name of the remote to check it out here.")
    }
    // One that somebody pushed goes on from there. Otherwise there would be two different branches with its name.
    let pushed = (["origin"] + (repository.remotes ?? [])).map { $0 + "/" + branch }
    if let start, !pushed.contains(start), let existing = branches.first(where: { $0.isRemote && pushed.contains($0.name) }) {
      throw LogbookError.invalid(
        "\(branch) exists already, as \(existing.name), so it can't start from another branch. Leave out startingFrom to continue it.")
    }
    let names = start.map { [$0] } ?? pushed + (repository.defaultBranch.map { [$0, "origin/" + $0] } ?? [])
    guard let origin = names.lazy.compactMap({ name in branches.first { $0.name == name } }).first else {
      throw LogbookError.invalid(
        start.map { "There is no branch \($0)." } ?? "This repository has no default branch to start from. Name one with startingFrom.")
    }
    let folder = try writer.createBranch(branch, from: origin.reference, checkedOut: destination, at: repository.path, in: workspaces)
    return WorktreePayload(
      repositoryPath: repository.path, worktreePath: folder ?? "", branch: branch, createdBranch: true, startedFrom: origin.name)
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
