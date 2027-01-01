import Darwin
import Foundation

public func pathIsInsideWorkspace(_ path: String, workspaces: [String], aliases: [String: String] = [:]) -> Bool {
  workspacePathAuthorization(path, workspaces: workspaces, aliases: aliases) == .inside
}

// Metadata association only: this must never authorize filesystem inspection or inferred activity.
public func pathIsAssociatedWithWorkspace(_ path: String, workspace: WorkspaceRoot) -> Bool {
  guard path.utf8.first == 0x2F, !path.utf8.contains(0), workspace.path.utf8.first == 0x2F, !workspace.path.utf8.contains(0),
    !workspace.isUngranted, URL(fileURLWithPath: workspace.path).standardizedFileURL.path != "/"
  else { return false }
  let lexicalPath = macOSRootAlias(URL(fileURLWithPath: path).standardizedFileURL.path)
  let isLexicallyAssociated = ([workspace.path] + workspace.aliases).contains { root in
    guard root.utf8.first == 0x2F, !root.utf8.contains(0) else { return false }
    let lexicalRoot = macOSRootAlias(URL(fileURLWithPath: root).standardizedFileURL.path)
    return lexicalPath == lexicalRoot || lexicalPath.utf8.starts(with: (lexicalRoot + "/").utf8)
  }
  guard isLexicallyAssociated else { return false }
  guard workspace.hasStablePath else { return true }
  let authorization = workspacePathAuthorization(
    path, workspaces: [workspace.path],
    aliases: Dictionary(workspace.aliases.map { ($0, workspace.path) }, uniquingKeysWith: { first, _ in first }))
  return authorization == .inside || authorization == .unresolved
}

enum WorkspacePathAuthorization { case noMatchingGrant, unresolved, outside, inside }

struct WorkspacePathGrant {
  let lexicalPath: String
  let canonicalRoot: String
}

enum WorkspacePathResolution {
  case metadataOnly(path: String, reason: WorkspacePathAuthorization)
  case authorized(path: String, root: String)

  var path: String {
    switch self {
    case .metadataOnly(let path, _), .authorized(let path, _): path
    }
  }

  var authorizedRoot: String? {
    guard case .authorized(_, let root) = self else { return nil }
    return root
  }

  var authorization: WorkspacePathAuthorization {
    switch self {
    case .metadataOnly(_, let reason): reason
    case .authorized: .inside
    }
  }
}

func workspacePathAuthorization(_ path: String, workspaces: [String], aliases: [String: String]) -> WorkspacePathAuthorization {
  let grants =
    workspaces.map { WorkspacePathGrant(lexicalPath: $0, canonicalRoot: $0) }
    + aliases.map { WorkspacePathGrant(lexicalPath: $0.key, canonicalRoot: $0.value) }
  return workspacePathResolution(path, grants: grants).authorization
}

func workspacePathResolution(_ path: String, grants: [WorkspacePathGrant], resolutionWillStart: (@Sendable (_ path: String) -> Void)? = nil)
  -> WorkspacePathResolution
{
  guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { return .metadataOnly(path: path, reason: .noMatchingGrant) }
  let lexicalPath = URL(fileURLWithPath: path).standardizedFileURL.path
  let lexicalIdentity = macOSRootAlias(lexicalPath)
  let validGrants = grants.filter { grant in
    guard grant.lexicalPath.utf8.first == 0x2F, !grant.lexicalPath.utf8.contains(0), grant.canonicalRoot.utf8.first == 0x2F,
      !grant.canonicalRoot.utf8.contains(0), macOSRootAlias(grant.canonicalRoot) != "/"
    else { return false }
    return true
  }
  let matchingGrants = validGrants.filter { grant in
    let lexicalRoot = macOSRootAlias(URL(fileURLWithPath: grant.lexicalPath).standardizedFileURL.path)
    return lexicalIdentity == lexicalRoot || lexicalIdentity.utf8.starts(with: (lexicalRoot + "/").utf8)
  }
  guard !matchingGrants.isEmpty else { return .metadataOnly(path: lexicalPath, reason: .noMatchingGrant) }
  guard let resolvedPath = resolvedWorkspacePath(lexicalPath, resolutionWillStart: resolutionWillStart) else {
    return .metadataOnly(path: lexicalPath, reason: .unresolved)
  }
  let containsResolvedPath: (_ grant: WorkspacePathGrant) -> Bool = { grant in
    let canonicalRoot = macOSRootAlias(grant.canonicalRoot)
    return resolvedPath == canonicalRoot || resolvedPath.utf8.starts(with: (canonicalRoot + "/").utf8)
  }
  guard matchingGrants.contains(where: containsResolvedPath),
    let grant = validGrants.filter(containsResolvedPath).min(by: {
      macOSRootAlias($0.canonicalRoot).utf8.count < macOSRootAlias($1.canonicalRoot).utf8.count
    })
  else { return .metadataOnly(path: lexicalPath, reason: .outside) }
  return .authorized(path: resolvedPath, root: grant.canonicalRoot)
}

/// What the workspaces allow to be looked at now.
func stableGrants(_ workspaces: [WorkspaceRoot]) -> [WorkspacePathGrant] {
  workspaces.filter(\.hasStablePath).flatMap { workspace in
    ([workspace.path] + workspace.aliases).map { WorkspacePathGrant(lexicalPath: $0, canonicalRoot: workspace.path) }
  }
}

public func canonicalWorkspacePath(_ path: String) -> String {
  resolvedWorkspacePath(path) ?? macOSRootAlias(URL(fileURLWithPath: path).standardizedFileURL.path)
}

private func resolvedWorkspacePath(_ path: String, resolutionWillStart: (@Sendable (_ path: String) -> Void)? = nil) -> String? {
  let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
  resolutionWillStart?(standardized)
  guard let resolved = realpath(standardized, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}

extension WorkspaceRoot {
  /// True while the workspace is granted and the stored path is still a real folder that no link redirects.
  public var hasStablePath: Bool {
    guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { return false }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    var information = stat()
    guard !isUngranted, root.path != "/", lstat(root.path, &information) == 0, information.st_mode & S_IFMT == S_IFDIR else { return false }
    return macOSRootAlias(root.path) == macOSRootAlias(root.resolvingSymlinksInPath().path)
  }
}
