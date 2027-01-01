import Foundation

public protocol WorkDiscovering: Sendable { func scan(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> }

extension GitDiscovery: WorkDiscovering {}

public protocol HarnessActivityDiscovering: Sendable {
  func scan(in workspaces: [WorkspaceRoot], since: Date) -> DiscoveryScan<DetectedHarnessActivity>
}

extension HarnessActivityDiscovery: HarnessActivityDiscovering {}

public struct DiscoveryScan<Item: Sendable>: Sendable {
  public let items: [Item]
  /// Only a scan for work has these.
  public let repositories: [RepositoryStatus]
  public let issues: [ScanDiagnostic]
  public var diagnostics: [String] { issues.map(\.message) }

  public init(items: [Item], diagnostics: [String] = []) {
    self.init(items: items, issues: diagnostics.map { ScanDiagnostic(message: $0) })
  }

  public init(items: [Item], repositories: [RepositoryStatus] = [], issues: [ScanDiagnostic]) {
    self.items = items
    self.repositories = repositories
    self.issues = issues
  }
}

public struct ScanDiagnostic: Equatable, Sendable {
  public enum Kind: Sendable { case inventory, activity }
  public enum Scope: Hashable, Sendable {
    case general
    case workspace(String)
    case repository(String)
    case harnessStore(String)
  }

  public let message: String
  public let kind: Kind
  public let scope: Scope

  /// Unclassified provider diagnostics remain inventory omissions; consumers must not infer completeness from their wording.
  public init(message: String, kind: Kind = .inventory, scope: Scope = .general) {
    self.message = message
    self.kind = kind
    switch scope {
    case .general: self.scope = .general
    case .workspace(let path): self.scope = .workspace(macOSRootAlias(path))
    case .repository(let path): self.scope = .repository(macOSRootAlias(path))
    case .harnessStore(let path): self.scope = .harnessStore(macOSRootAlias(path))
    }
  }
}

/// The scan basis, which is what a scan depends on: a scan made for other folders or another list of repositories says nothing about the
/// current ones.
public struct ScanBasis: Equatable, Sendable {
  private struct Workspace: Equatable {
    let path: String
    let isUngranted: Bool
    let sortedAliases: [String]
    let repositories: [String]
  }

  private let workspacesByID: [String: Workspace]

  public init(_ workspaces: [WorkspaceRoot]) {
    workspacesByID = Dictionary(
      uniqueKeysWithValues: workspaces.map {
        ($0.id, Workspace(path: $0.path, isUngranted: $0.isUngranted, sortedAliases: $0.aliases.sorted(), repositories: $0.repositories))
      })
  }
}

final class ScanDiagnostics {
  var issues: [ScanDiagnostic] = []
  var kind: ScanDiagnostic.Kind
  var scope: ScanDiagnostic.Scope = .general

  init(kind: ScanDiagnostic.Kind = .inventory) { self.kind = kind }

  func record(_ message: String, kind: ScanDiagnostic.Kind? = nil, scope: ScanDiagnostic.Scope? = nil) {
    issues.append(ScanDiagnostic(message: message, kind: kind ?? self.kind, scope: scope ?? self.scope))
  }
}
