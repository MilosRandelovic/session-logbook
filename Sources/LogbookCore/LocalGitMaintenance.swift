import Darwin
import Foundation

public enum CheckoutAssociation: Equatable, Sendable {
  case worktree([String])
  case mainCheckout(String)
  case notCheckedOut
  case missingWorktree(String)
  case unknown

  public var title: String {
    switch self {
    case .worktree(let paths): paths.count == 1 ? "Worktree" : "Worktrees"
    case .mainCheckout: "Main checkout"
    case .notCheckedOut: "Not checked out"
    case .missingWorktree: "Missing worktree"
    case .unknown: "Checkout unknown"
    }
  }

  public var paths: [String] {
    switch self {
    case .worktree(let paths): paths
    case .mainCheckout(let path), .missingWorktree(let path): [path]
    case .notCheckedOut, .unknown: []
    }
  }
}

public struct CleanupTarget: Hashable, Sendable {
  public let repositoryPath: String
  public let branch: String?
  public let worktreePath: String?
  public let reviewedHead: String?
  public init(repositoryPath: String, branch: String? = nil, worktreePath: String? = nil, reviewedHead: String? = nil) {
    self.reviewedHead = reviewedHead
    self.repositoryPath = repositoryPath
    self.branch = branch
    self.worktreePath = worktreePath
  }
  public static func == (left: Self, right: Self) -> Bool {
    left.repositoryPath == right.repositoryPath && left.branch.map { Data($0.utf8) } == right.branch.map { Data($0.utf8) }
      && left.worktreePath == right.worktreePath && left.reviewedHead == right.reviewedHead
  }
  public func hash(into hasher: inout Hasher) {
    hasher.combine(repositoryPath)
    hasher.combine(branch.map { Data($0.utf8) })
    hasher.combine(worktreePath)
    hasher.combine(reviewedHead)
  }
}

public struct CleanupMergeEvidence: Sendable {
  var repositoryPath: String
  let branch: String
  let head: String
  let pullRequestURL: String

  package init(item: WorkItem, head: String) {
    repositoryPath = item.repositoryPath
    branch = item.branch
    self.head = head
    pullRequestURL = item.pullRequestURL ?? ""
  }
}

public struct LocalCleanupCandidate: Identifiable, Sendable {
  public enum Kind: String, Sendable { case branch, worktree }
  public let id: String
  public let kind: Kind
  public let repositoryPath: String
  public let branch: String?
  public let path: String?
  public let head: String
  public let baseReference: String?
  public let baseHead: String?
  public let blockers: [String]
  public let notes: [String]
  public let owners: [WorkItem]
  let ancestors: [OwnedDirectory]
  let repositoryCheckout: MaintenanceCheckoutProof?
  var repository: OwnedDirectory? { repositoryCheckout?.directory }
  var administration: OwnedDirectory? { repositoryCheckout?.commonAncestors.last }
  let requestedCheckout: MaintenanceCheckoutProof?
  let worktreeCheckout: MaintenanceCheckoutProof?
  public internal(set) var ignoredPaths: [String] = []
  var includeIgnoredFiles = false
  var discardLocalChanges = false
  public internal(set) var changedPaths: [String] = []
  var changedStatus = ""
  public var discardsLocalChanges: Bool { discardLocalChanges && !changedStatus.isEmpty }
  package var verifiedMerge: CleanupMergeEvidence?
  package var needsMergeVerification = false
  var requestedRepositoryPath: String?
  public var canSelect: Bool { blockers.isEmpty }
  public var ownershipIsVerified: Bool { repository != nil }

  package func refusal(_ message: String) -> LocalCleanupResult {
    LocalCleanupResult(id: id, title: path ?? branch ?? "Local work", repositoryPath: repositoryPath, succeeded: false, message: message)
  }
}

struct MaintenanceCheckoutProof: Sendable {
  let directory: OwnedDirectory
  let ancestors: [OwnedDirectory]
  let marker: GitCheckoutDiscovery.HeadSnapshot
  let administration: OwnedDirectory
  let administrativeAncestors: [OwnedDirectory]
  let commonAncestors: [OwnedDirectory]
  let commonMarker: GitCheckoutDiscovery.HeadSnapshot?

  func verifyBinding() throws {
    try Task.checkCancellation()
    guard ancestors.allSatisfy({ $0.matchesCurrentPath }), administrativeAncestors.allSatisfy({ $0.matchesCurrentPath }),
      commonAncestors.allSatisfy({ $0.matchesCurrentPath }), let information = try directory.information(named: ".git")
    else { throw LogbookError.invalid("Worktree ancestry or Git marker changed.") }
    let current = GitCheckoutDiscovery.metadataSnapshot(information)
    guard
      current == marker
        || (marker.kind == S_IFDIR && current.kind == S_IFDIR && current.device == marker.device && current.inode == marker.inode)
    else { throw LogbookError.invalid("Worktree ancestry or Git marker changed.") }
    guard try administration.information(named: "commondir").map({ GitCheckoutDiscovery.metadataSnapshot($0) }) == commonMarker else {
      throw LogbookError.invalid("Worktree Git commondir binding changed.")
    }
  }
}

public struct LocalCleanupResult: Identifiable, Sendable {
  public let id: String
  public let title: String
  public let repositoryPath: String
  public let succeeded: Bool
  public let message: String
}

struct MaintenanceWorktree: Equatable, Sendable {
  let path: String
  let head: String?
  let branch: String?
  let isBare: Bool
  let isLocked: Bool
  let isPrunable: Bool
}

/// Local maintenance shares the owned Git boundary with discovery, but is never exposed as an MCP mutation.
public struct LocalGitMaintenance: Sendable {
  private struct RecordedAlias: Sendable {
    let directory: OwnedDirectory
    let ancestors: [OwnedDirectory]
    let name: String
    let marker: GitCheckoutDiscovery.HeadSnapshot

    var stable: Bool {
      guard ancestors.allSatisfy({ $0.matchesCurrentPath }), let current = try? directory.information(named: name) else { return false }
      return GitCheckoutDiscovery.metadataSnapshot(current) == marker
    }
  }
  private struct RecordedPath: Sendable {
    let path: String
    let aliases: [RecordedAlias]
  }
  private struct RemovedWorktree: Sendable {
    let path: String
    let administration: OwnedDirectory
    let survivingAncestors: [OwnedDirectory]
    let recordedPaths: [RecordedPath]
  }
  private var removedWorktrees: [RemovedWorktree] = []
  var beforeMutation: (@Sendable (_ candidate: LocalCleanupCandidate) throws -> Void)?
  var beforeFinalProof: (@Sendable (_ candidate: LocalCleanupCandidate) throws -> Void)?
  var beforeSelectedRootOpen: (@Sendable (_ root: WorkspaceRoot) throws -> Void)?
  var afterSelectedRootOpen: (@Sendable (_ root: WorkspaceRoot, _ directory: OwnedDirectory) throws -> Void)?
  var inspectGitPathFile: @Sendable (_ descriptor: Int32, _ information: UnsafeMutablePointer<stat>) -> Int32 = { fstat($0, $1) }
  var capture: @Sendable (_ query: GitDiscoveryQuery) throws -> SubprocessOutput

  public init(runtime: LogbookRuntime) {
    self.capture = { query in
      try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"),
        arguments: ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", "."] + query.arguments, timeout: 20,
        maximumOutputBytes: 2 * 1_024 * 1_024, workingDirectoryDescriptor: query.directory.descriptor,
        environment: GitDiscoveryEnvironment.restricted(inherited: runtime.environment), afterLaunch: nil)
    }
  }

  private struct RepositoryProof {
    let directory: OwnedDirectory
    let administration: OwnedDirectory
    let checkout: MaintenanceCheckoutProof
    let ancestors: [OwnedDirectory]
    let worktrees: [MaintenanceWorktree]
    let branches: [(name: String, head: String)]
    let baseReference: String?
    let baseHead: String?
    func protectsBranch(_ branch: String) -> Bool {
      branch == "main" || branch == "master"
        || baseReference.map {
          $0.utf8.elementsEqual(("refs/heads/" + branch).utf8) || $0.utf8.elementsEqual(("refs/remotes/origin/" + branch).utf8)
        } == true
    }

    var stable: Bool {
      guard (try? checkout.verifyBinding()) != nil, let current = try? directory.information(named: ".git") else { return false }
      return GitCheckoutDiscovery.metadataSnapshot(current) == checkout.marker
    }
  }

  public func associations(items: [WorkItem], workspaces: [WorkspaceRoot]) -> [String: CheckoutAssociation] {
    var proofs: [String: RepositoryProof] = [:]
    var results: [String: CheckoutAssociation] = [:]
    for item in items {
      if Task.isCancelled { break }
      do {
        guard item.hasEligiblePaths else { throw LogbookError.invalid("Ineligible claim paths.") }
        _ = try selectedPath(item.repositoryPath, workspaces: workspaces)
        if let recorded = item.worktreePath {
          let path = try (try? authorizedPath(recorded, workspaces: workspaces)) ?? selectedPath(recorded, workspaces: workspaces)
          do { _ = try openSelected(path, workspaces: workspaces) } catch {
            results[item.id] = isMissing(error) ? .missingWorktree(recorded) : .unknown
            continue
          }
        }
        let proof: RepositoryProof
        if let cached = proofs[item.repositoryPath] {
          proof = cached
        } else {
          proof = try inspectRepository(path: item.repositoryPath, workspaces: workspaces, includeCleanupEvidence: false)
          proofs[item.repositoryPath] = proof
        }
        let matches = proof.worktrees.filter { $0.branch.map { ActivityReconciler.sameIdentity($0, as: item.branch) } == true }
        if let recorded = item.worktreePath {
          let resolved = try authorizedPath(recorded, workspaces: workspaces)
          guard matches.contains(where: { samePath($0.path, resolved) }) else {
            results[item.id] = .unknown
            continue
          }
          try verifyCheckout(path: resolved, branch: item.branch, proof: proof, workspaces: workspaces)
          results[item.id] = samePath(resolved, proof.worktrees[0].path) ? .mainCheckout(recorded) : .worktree([recorded])
        } else if matches.isEmpty {
          results[item.id] = .notCheckedOut
        } else {
          var verified: [String] = []
          for match in matches {
            try verifyCheckout(path: match.path, branch: item.branch, proof: proof, workspaces: workspaces)
            verified.append(match.path)
          }
          results[item.id] =
            verified.count == 1 && samePath(verified[0], proof.worktrees[0].path) ? .mainCheckout(verified[0]) : .worktree(verified)
        }
        if !proof.stable { results[item.id] = .unknown }
      } catch { results[item.id] = .unknown }
    }
    return results
  }

  /// Nil is a positively absent branch. Unknown or dirty checkouts throw and cannot authorize completion.
  package func reviewedLocalHead(item: WorkItem, link: GitHubPullLink, workspaces: [WorkspaceRoot]) throws -> String? {
    guard item.hasEligiblePaths else { throw LogbookError.invalid("Invalid claim paths.") }
    let proof = try inspectRepository(path: item.repositoryPath, workspaces: workspaces, includeCleanupEvidence: false)
    try proof.checkout.verifyBinding()
    guard try matchesEffectiveOrigin(link, in: proof.directory) else {
      throw LogbookError.invalid("Origin differs from the linked repository.")
    }
    let ref = "refs/heads/" + item.branch
    try proof.checkout.verifyBinding()
    _ = try output(["check-ref-format", ref], in: proof.directory)
    try proof.checkout.verifyBinding()
    let branchTip = try output(["for-each-ref", "--format=%(refname)%00%(objectname)", ref], in: proof.directory)
    var head: String?
    for row in branchTip.split(separator: "\n") {
      let fields = row.components(separatedBy: "\0")
      guard fields.count == 2, Self.validHead(fields[1]) else { throw LogbookError.invalid("Invalid branch inventory.") }
      if fields[0].utf8.elementsEqual(ref.utf8) { head = fields[1] }
    }
    let matches = proof.worktrees.filter { $0.branch?.utf8.elementsEqual(item.branch.utf8) == true }
    if let recorded = item.worktreePath {
      let lexical = try (try? authorizedPath(recorded, workspaces: workspaces)) ?? selectedPath(recorded, workspaces: workspaces)
      do {
        let checkout = try openSelected(lexical, workspaces: workspaces)
        guard let path = checkout.last?.url.path, matches.contains(where: { samePath($0.path, path) }) else {
          throw LogbookError.invalid("Recorded checkout has changed.")
        }
      } catch  where isMissing(error) {}
    }
    for record in matches {
      guard !record.isPrunable, !record.isLocked, record.head == head else { throw LogbookError.invalid("Checkout has changed.") }
      let checkout = try verifyCheckout(path: record.path, branch: item.branch, proof: proof, workspaces: workspaces)
      let directory = checkout.directory
      let admin = checkout.administration
      try verifyNoGitOperation(in: checkout)
      guard directory.matchesCurrentPath else { throw LogbookError.invalid("Git directory changed.") }
      try checkout.verifyBinding()
      try verifyIndexFlags(in: directory)
      guard try checkoutLine(["rev-parse", "HEAD"], checkout) == head else { throw LogbookError.invalid("Checkout contains local work.") }
      try checkout.verifyBinding()
      guard try output(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"], in: directory).isEmpty,
        checkout.ancestors.allSatisfy({ $0.matchesCurrentPath })
      else { throw LogbookError.invalid("Checkout contains local work.") }
      guard checkout.administrativeAncestors.allSatisfy({ $0.matchesCurrentPath }), checkout.administration.matchesCurrentPath,
        let marker = try directory.information(named: ".git"), GitCheckoutDiscovery.metadataSnapshot(marker) == checkout.marker,
        try checkoutLine(["symbolic-ref", "--quiet", "HEAD"], checkout).utf8.elementsEqual(ref.utf8),
        try samePath(checkoutLine(["rev-parse", "--path-format=absolute", "--git-common-dir"], checkout), proof.administration.url.path),
        try samePath(checkoutLine(["rev-parse", "--absolute-git-dir"], checkout), admin.url.path),
        checkout.ancestors.allSatisfy({ $0.matchesCurrentPath }), checkout.administrativeAncestors.allSatisfy({ $0.matchesCurrentPath })
      else { throw LogbookError.invalid("Checkout association changed during review.") }
      try checkout.verifyBinding()
    }
    guard proof.stable else { throw LogbookError.invalid("Repository changed during review.") }
    return head
  }

  public func preview(
    targets: [CleanupTarget], items: [WorkItem], workspaces: [WorkspaceRoot], includeIgnoredFiles: Bool = false,
    discardLocalChanges: Bool = false, verifiedMerges: [CleanupMergeEvidence] = []
  ) throws -> [LocalCleanupCandidate] {
    try preview(
      targets: targets, items: items, workspaces: workspaces, includeIgnoredFiles: includeIgnoredFiles,
      discardLocalChanges: discardLocalChanges, verifiedMerges: verifiedMerges, refreshing: nil)
  }

  package func refreshPendingBranch(
    _ candidate: LocalCleanupCandidate, items: [WorkItem], workspaces: [WorkspaceRoot], verifiedMerges: [CleanupMergeEvidence]
  ) throws -> LocalCleanupCandidate? {
    guard let requestedPath = candidate.requestedRepositoryPath else { throw LogbookError.invalid("Missing requested checkout path.") }
    let target = CleanupTarget(repositoryPath: requestedPath, branch: candidate.branch, reviewedHead: candidate.head)
    return try preview(
      targets: [target], items: items, workspaces: workspaces, includeIgnoredFiles: false, discardLocalChanges: false,
      verifiedMerges: verifiedMerges, refreshing: candidate
    ).first
  }

  private func preview(
    targets: [CleanupTarget], items: [WorkItem], workspaces: [WorkspaceRoot], includeIgnoredFiles: Bool, discardLocalChanges: Bool,
    verifiedMerges: [CleanupMergeEvidence], refreshing: LocalCleanupCandidate?, rechecking: LocalCleanupCandidate? = nil
  ) throws -> [LocalCleanupCandidate] {
    var candidates: [String: LocalCleanupCandidate] = [:]
    for target in targets {
      try Task.checkCancellation()
      var inspected: [String: LocalCleanupCandidate] = [:]
      do {
        let requested = try inspectRepository(
          path: target.repositoryPath, workspaces: workspaces,
          retainedCheckout: refreshing?.requestedCheckout ?? rechecking?.repositoryCheckout)
        let proof = try inspectExecutionRepository(
          requested: requested, workspaces: workspaces, retainedCheckout: refreshing?.repositoryCheckout)
        let requestedCheckout = requested.checkout
        if let refreshing {
          guard samePath(proof.worktrees[0].path, refreshing.repositoryPath),
            refreshing.repository.map({ proof.directory.hasSameIdentity(as: $0) }) == true,
            refreshing.administration.map({ proof.administration.hasSameIdentity(as: $0) }) == true
          else { throw LogbookError.invalid("Local paths changed since review; reopen Clean Up to inspect them.") }
        }
        let repositoryPath = proof.worktrees[0].path
        let checkoutPath = try target.worktreePath.map { recorded in
          if case .metadataOnly(_, .unresolved) = pathResolution(recorded, workspaces: workspaces) {
            let lexical = try selectedPath(recorded, workspaces: workspaces)
            // A missing recorded checkout can still have a local branch. Keep its exact path filter.
            do { _ = try openSelected(lexical, workspaces: workspaces) } catch  where isMissing(error) { return lexical }
          }
          return try authorizedPath(recorded, workspaces: workspaces)
        }
        let branches = proof.branches.filter {
          (target.branch != nil || checkoutPath == nil)
            && (target.branch == nil || ActivityReconciler.sameIdentity($0.name, as: target.branch!))
        }
        if let head = target.reviewedHead {
          guard target.branch != nil, branches.isEmpty || (branches.count == 1 && branches[0].head == head) else {
            throw LogbookError.invalid("The reviewed branch tip changed. Check Ready to close again.")
          }
        }
        for branch in branches {
          let checkouts = proof.worktrees.filter { $0.branch.map { ActivityReconciler.sameIdentity($0, as: branch.name) } == true }
          var blockers: [String] = []
          if proof.protectsBranch(branch.name) { blockers.append("Default/base branches cannot be deleted.") }
          if checkouts.contains(where: { samePath($0.path, repositoryPath) }) {
            blockers.append("Checked out in the main working directory.")
          }
          if checkouts.contains(where: { isPositivelyAbsentCheckout($0.path, workspaces: workspaces) }) {
            blockers.append("A missing worktree is still registered to this branch. Resolve its Git registration before deletion.")
          }
          if proof.baseHead == nil { blockers.append("No verified origin default branch or local main/master base.") }
          try proof.checkout.verifyBinding()
          let integrated = try proof.baseHead.map { try isAncestor(branch.head, of: $0, in: proof.directory) } == true
          if !integrated && blockers.isEmpty
            && proof.baseReference.flatMap({ GitOutput.referenceName($0, under: "refs/remotes/origin/") }) == nil
          {
            blockers.append("Origin default-branch information is required before a merged PR can authorize branch deletion.")
          }
          var merged: CleanupMergeEvidence?
          if !integrated && blockers.isEmpty {
            do {
              merged = try verifiedMerges.first { evidence in
                guard evidence.branch.utf8.elementsEqual(branch.name.utf8), evidence.head == branch.head,
                  let path = resolvedRecordedPath(evidence.repositoryPath, proof: proof, workspaces: workspaces),
                  repositoryOwnsRecordedPath(path, proof: proof, workspaces: workspaces), let link = GitHubPullLink(evidence.pullRequestURL)
                else { return false }
                try proof.checkout.verifyBinding()
                return try matchesEffectiveOrigin(link, in: proof.directory)
              }
            } catch is CancellationError { throw CancellationError() } catch { blockers.append(error.localizedDescription) }
          }
          merged?.repositoryPath = repositoryPath
          let needsMergeVerification = !integrated && merged == nil && blockers.isEmpty
          if needsMergeVerification {
            blockers.append("Contains commits not in the base and has no verified merged PR matching this branch tip.")
          }
          let owners = matchingOwners(items, branch: branch.name, proof: proof, workspaces: workspaces)
          let id = identity(kind: "branch", repository: repositoryPath, value: branch.name)
          inspected[id] = LocalCleanupCandidate(
            id: id, kind: .branch, repositoryPath: repositoryPath, branch: branch.name, path: nil, head: branch.head,
            baseReference: proof.baseReference, baseHead: proof.baseHead, blockers: blockers,
            notes: (checkouts.isEmpty ? [] : ["Remove all linked checkouts of this branch first."])
              + (merged.map { ["Merged PR verified: " + $0.pullRequestURL] } ?? []), owners: owners, ancestors: proof.ancestors,
            repositoryCheckout: proof.checkout, requestedCheckout: requestedCheckout, worktreeCheckout: nil, verifiedMerge: merged,
            needsMergeVerification: needsMergeVerification, requestedRepositoryPath: target.repositoryPath)
        }
        for record in proof.worktrees.dropFirst()
        where refreshing == nil && !record.isBare
          && (target.branch == nil || record.branch.map { ActivityReconciler.sameIdentity($0, as: target.branch!) } == true)
          && (checkoutPath == nil || samePath(record.path, checkoutPath!))
        {
          if isPositivelyAbsentCheckout(record.path, workspaces: workspaces) { continue }
          var blockers: [String] = []
          if record.isLocked { blockers.append("Worktree is locked.") }
          if record.isPrunable { blockers.append("Worktree is missing or unavailable; no pruning is performed.") }
          var checkoutAncestry: [OwnedDirectory] = []
          var worktreeCheckout: MaintenanceCheckoutProof?
          var ignoredPaths: [String] = []
          var changedPaths: [String] = []
          var changedStatus = ""
          do {
            let checkout = try openAuthorized(record.path, workspaces: workspaces)
            checkoutAncestry = checkout
            let directory = try requiredDirectory(checkout)
            guard let marker = try directory.information(named: ".git"), [S_IFDIR, S_IFREG].contains(marker.st_mode & S_IFMT) else {
              throw LogbookError.invalid("Expected a real worktree Git marker.")
            }
            let checkoutProof = try checkoutBinding(
              directory, ancestors: checkout, marker: marker, workspaces: workspaces, retaining: rechecking?.worktreeCheckout)
            checkoutAncestry += checkoutProof.administrativeAncestors
            let actualHead = try checkoutLine(["rev-parse", "--verify", "HEAD"], checkoutProof)
            let common = try checkoutLine(["rev-parse", "--path-format=absolute", "--git-common-dir"], checkoutProof)
            let administrativePath = try checkoutLine(["rev-parse", "--absolute-git-dir"], checkoutProof)
            guard actualHead == record.head, samePath(common, proof.administration.url.path),
              samePath(administrativePath, checkoutProof.administration.url.path),
              checkoutProof.commonAncestors.last?.hasSameIdentity(as: proof.administration) == true
            else { throw LogbookError.invalid("Worktree no longer matches repository inventory.") }
            if let branch = record.branch {
              guard
                try ActivityReconciler.sameIdentity(
                  checkoutLine(["symbolic-ref", "--quiet", "HEAD"], checkoutProof), as: "refs/heads/" + branch)
              else { throw LogbookError.invalid("Checkout branch changed.") }
            }
            try checkoutProof.verifyBinding()
            try verifyIndexFlags(in: directory)
            try checkoutProof.verifyBinding()
            let status = try output(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"], in: directory)
            changedStatus = status
            if !status.isEmpty {
              if discardLocalChanges { try verifyNoGitOperation(in: checkoutProof) }
              if discardLocalChanges, let branch = record.branch, proof.protectsBranch(branch) {
                blockers.append("Dirty default/base worktrees cannot be force removed.")
              }
              changedPaths = try changedFiles(in: checkoutProof)
              if !discardLocalChanges {
                blockers.append(
                  "Contains modified or untracked files. Enable Discard modified and untracked files to review force removal.")
              }
            }
            if discardLocalChanges { try verifyNoIndexedSubmodules(in: checkoutProof) }
            try checkoutProof.verifyBinding()
            ignoredPaths = try ignoredFiles(in: directory)
            if !ignoredPaths.isEmpty && !includeIgnoredFiles {
              blockers.append("Contains ignored files. Review the listed paths and enable Include ignored files to remove this worktree.")
            }
            if try directory.information(named: ".gitmodules") != nil { blockers.append("Submodule worktrees require manual cleanup.") }
            if let branch = record.branch {
              if !proof.branches.contains(where: { ActivityReconciler.sameIdentity($0.name, as: branch) && $0.head == record.head }) {
                blockers.append("Branch tip does not preserve this checkout's commits.")
              }
            } else if let head = record.head, let base = proof.baseHead {
              try proof.checkout.verifyBinding()
              if try !isAncestor(head, of: base, in: proof.directory) { blockers.append("Detached commits are not in the base.") }
            } else {
              blockers.append("Detached commit preservation cannot be verified.")
            }
            try checkoutProof.verifyBinding()
            worktreeCheckout = checkoutProof
          } catch is CancellationError { throw CancellationError() } catch { blockers.append(error.localizedDescription) }
          let id = identity(kind: "worktree", repository: repositoryPath, value: record.path)
          inspected[id] = LocalCleanupCandidate(
            id: id, kind: .worktree, repositoryPath: repositoryPath, branch: record.branch, path: record.path, head: record.head ?? "",
            baseReference: proof.baseReference, baseHead: proof.baseHead, blockers: blockers,
            notes: ["The local branch is kept unless separately selected."],
            owners: matchingOwners(items, branch: record.branch, proof: proof, workspaces: workspaces, checkoutPath: record.path),
            ancestors: proof.ancestors + checkoutAncestry, repositoryCheckout: proof.checkout, requestedCheckout: requestedCheckout,
            worktreeCheckout: worktreeCheckout, ignoredPaths: ignoredPaths, includeIgnoredFiles: includeIgnoredFiles,
            discardLocalChanges: discardLocalChanges, changedPaths: changedPaths, changedStatus: changedStatus)
        }
        guard proof.stable, requested.stable else { throw LogbookError.invalid("Repository ancestry changed during inspection.") }
        if refreshing != nil {
          let reopened = try requiredDirectory(openAuthorized(target.repositoryPath, workspaces: workspaces))
          guard reopened.hasSameIdentity(as: requestedCheckout.directory) else {
            throw LogbookError.invalid("Requested checkout changed since review.")
          }
        }
        candidates.merge(inspected) { _, new in new }
      } catch is CancellationError { throw CancellationError() } catch {
        var checkoutPath = target.worktreePath
        if let path = checkoutPath, isPositivelyAbsentCheckout(path, workspaces: workspaces) { checkoutPath = nil }
        let id =
          refreshing?.id ?? identity(kind: "unavailable", repository: target.repositoryPath, value: checkoutPath ?? target.branch ?? "")
        candidates[id] = LocalCleanupCandidate(
          id: id, kind: checkoutPath == nil ? .branch : .worktree, repositoryPath: target.repositoryPath, branch: target.branch,
          path: checkoutPath, head: refreshing?.head ?? "", baseReference: nil, baseHead: nil, blockers: [error.localizedDescription],
          notes: ["Checkout identity is unverified; owners are shown from recorded paths only."],
          owners: refreshing?.owners ?? recordedOwners(items, target: target), ancestors: [], repositoryCheckout: nil,
          requestedCheckout: nil, worktreeCheckout: nil)
      }
    }
    return candidates.values.sorted {
      if $0.repositoryPath != $1.repositoryPath { return $0.repositoryPath < $1.repositoryPath }
      if $0.kind != $1.kind { return $0.kind == .worktree }
      return $0.id < $1.id
    }
  }

  private func ignoredFiles(in directory: OwnedDirectory) throws -> [String] {
    let paths = try output(["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], in: directory).split(separator: "\0").map(
      String.init
    ).sorted()
    guard !paths.contains(where: { $0.utf8.last == 0x2F }) else {
      throw LogbookError.invalid("An ignored directory could not be fully inventoried. Preserve or inspect nested repositories manually.")
    }
    return paths
  }

  private func changedFiles(in checkout: MaintenanceCheckoutProof) throws -> [String] {
    var paths: [Data: String] = [:]
    for arguments in [
      ["diff", "--name-only", "--no-renames", "-z", "--cached", "HEAD", "--"], ["diff", "--name-only", "--no-renames", "-z", "--"],
      ["ls-files", "--others", "--exclude-standard", "-z"],
    ] {
      try checkout.verifyBinding()
      let inventory = try output(arguments, in: checkout.directory)
      guard inventory.isEmpty || inventory.utf8.last == 0 else { throw LogbookError.invalid("Incomplete changed-file inventory.") }
      for bytes in inventory.utf8.split(separator: 0) {
        let path = String(decoding: bytes, as: UTF8.self)
        guard bytes.first != 0x2F, bytes.last != 0x2F, !bytes.split(separator: 0x2F).contains(where: { $0.elementsEqual("..".utf8) }) else {
          throw LogbookError.invalid("Changed files could not be fully inventoried. Inspect nested repositories manually.")
        }
        paths[Data(bytes)] = path
      }
    }
    guard !paths.isEmpty else { throw LogbookError.invalid("Local changes could not be fully inventoried.") }
    return paths.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value)
  }

  private func verifyNoGitOperation(in checkout: MaintenanceCheckoutProof) throws {
    try checkout.verifyBinding()
    for operation in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "sequencer", "BISECT_LOG"] {
      guard try checkout.administration.information(named: operation) == nil else {
        throw LogbookError.invalid("Git operation in progress.")
      }
    }
  }

  private func verifyNoIndexedSubmodules(in checkout: MaintenanceCheckoutProof) throws {
    try checkout.verifyBinding()
    let entries = try output(["ls-files", "--stage", "-z"], in: checkout.directory)
    guard !entries.utf8.split(separator: 0).contains(where: { $0.starts(with: "160000 ".utf8) }) else {
      throw LogbookError.invalid("Submodule worktrees require manual cleanup.")
    }
  }

  private func verifyIndexFlags(in directory: OwnedDirectory) throws {
    let index = try output(["ls-files", "-v", "-z"], in: directory)
    guard
      !index.split(separator: "\0").contains(where: { entry in
        guard let flag = entry.utf8.first else { return true }
        return flag == 83 || (97...122).contains(flag)
      })
    else { throw LogbookError.invalid("Checkout has unverified index entries.") }
  }

  public func execute(selected: [LocalCleanupCandidate], store: LogbookStore) -> [LocalCleanupResult] {
    var results: [LocalCleanupResult] = []
    var verifier = self
    verifier.removedWorktrees = []
    let ordered = selected.sorted { $0.kind == .worktree && $1.kind == .branch }
    for candidate in ordered {
      do {
        try Task.checkCancellation()
        guard candidate.canSelect else { throw LogbookError.invalid("Blocked cleanup selection.") }
        try beforeMutation?(candidate)
        let snapshot = try store.snapshot()
        guard candidate.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
          throw LogbookError.invalid("Local paths changed since review; reopen Clean Up to inspect them.")
        }
        try candidate.repositoryCheckout?.verifyBinding()
        try candidate.worktreeCheckout?.verifyBinding()
        if let requested = candidate.requestedCheckout,
          !verifier.wasRemovedByBatch(
            requested.directory.url.path, administration: candidate.administration, workspaces: snapshot.workspaces)
        {
          guard requested.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
            throw LogbookError.invalid("Requested checkout changed since review.")
          }
          try requested.verifyBinding()
        }
        let target = CleanupTarget(repositoryPath: candidate.repositoryPath, branch: candidate.branch, worktreePath: candidate.path)
        let fresh = try verifier.preview(
          targets: [target], items: snapshot.items, workspaces: snapshot.workspaces, includeIgnoredFiles: candidate.includeIgnoredFiles,
          discardLocalChanges: candidate.discardLocalChanges, verifiedMerges: candidate.verifiedMerge.map { [$0] } ?? [], refreshing: nil,
          rechecking: candidate)
        guard let current = fresh.first(where: { $0.id == candidate.id }), current.canSelect, current.head == candidate.head,
          current.baseReference.map({ Data($0.utf8) }) == candidate.baseReference.map({ Data($0.utf8) }),
          current.baseHead == candidate.baseHead, current.owners == candidate.owners,
          current.changedStatus.utf8.elementsEqual(candidate.changedStatus.utf8),
          current.changedPaths.map({ Data($0.utf8) }) == candidate.changedPaths.map({ Data($0.utf8) }),
          current.ignoredPaths.map({ Data($0.utf8) }) == candidate.ignoredPaths.map({ Data($0.utf8) })
        else { throw LogbookError.invalid("Local state changed or is blocked; reopen Clean Up to review it.") }
        try beforeFinalProof?(candidate)
        try candidate.worktreeCheckout?.verifyBinding()
        let proof = try inspectRepository(
          path: candidate.repositoryPath, workspaces: snapshot.workspaces, retainedCheckout: candidate.repositoryCheckout)
        guard !candidate.ancestors.isEmpty, candidate.ancestors.allSatisfy({ $0.matchesCurrentPath }),
          let reviewedRepository = candidate.repository, let reviewedAdministration = candidate.administration,
          proof.directory.hasSameIdentity(as: reviewedRepository), proof.administration.hasSameIdentity(as: reviewedAdministration)
        else { throw LogbookError.invalid("Local paths changed since review; reopen Clean Up to inspect them.") }
        try verifier.verifyRequestedCheckout(candidate, proof: proof, workspaces: snapshot.workspaces)
        guard proof.stable else { throw LogbookError.invalid("Repository ancestry changed.") }
        try Task.checkCancellation()
        if candidate.kind == .worktree, let path = candidate.path {
          guard let finalTarget = proof.worktrees.first(where: { samePath($0.path, path) }), finalTarget.head == candidate.head,
            finalTarget.branch.map({ Data($0.utf8) }) == candidate.branch.map({ Data($0.utf8) }),
            proof.baseReference.map({ Data($0.utf8) }) == candidate.baseReference.map({ Data($0.utf8) }),
            proof.baseHead == candidate.baseHead
          else { throw LogbookError.invalid("Worktree HEAD, branch, or base changed since review.") }
          if finalTarget.branch == nil {
            guard let head = finalTarget.head, let base = proof.baseHead, try isAncestor(head, of: base, in: proof.directory) else {
              throw LogbookError.invalid("Detached commit preservation cannot be verified at removal.")
            }
          }
          guard let reviewedCheckout = candidate.worktreeCheckout else { throw LogbookError.invalid("Missing worktree checkout proof.") }
          let survivingAncestors = Array(reviewedCheckout.ancestors.dropLast())
          let recordedPaths = try verifier.recordedPaths(
            for: path, items: snapshot.items, workspaces: snapshot.workspaces, survivingAncestors: survivingAncestors)
          let checkoutDirectory = reviewedCheckout.directory
          try reviewedCheckout.verifyBinding()
          try verifyIndexFlags(in: checkoutDirectory)
          if candidate.discardsLocalChanges {
            try reviewedCheckout.verifyBinding()
            let status = try output(
              ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"], in: checkoutDirectory)
            try verifyNoIndexedSubmodules(in: reviewedCheckout)
            let paths = try changedFiles(in: reviewedCheckout)
            guard status.utf8.elementsEqual(candidate.changedStatus.utf8),
              paths.map({ Data($0.utf8) }) == candidate.changedPaths.map({ Data($0.utf8) })
            else { throw LogbookError.invalid("Local changes changed since review; reopen Clean Up to inspect them.") }
          }
          try reviewedCheckout.verifyBinding()
          let finalIgnored = try ignoredFiles(in: checkoutDirectory)
          guard finalIgnored.map({ Data($0.utf8) }) == candidate.ignoredPaths.map({ Data($0.utf8) }) else {
            throw LogbookError.invalid("Ignored files changed since review; reopen Clean Up to inspect them.")
          }
          try proof.checkout.verifyBinding()
          try reviewedCheckout.verifyBinding()
          // A Git operation can start during the read-only queries, so check its markers afterward.
          if candidate.discardsLocalChanges { try verifyNoGitOperation(in: reviewedCheckout) }
          let arguments = ["worktree", "remove"] + (candidate.discardsLocalChanges ? ["--force"] : []) + ["--", path]
          _ = try output(arguments, in: proof.directory)
          verifier.removedWorktrees.append(
            RemovedWorktree(
              path: path, administration: proof.administration, survivingAncestors: survivingAncestors, recordedPaths: recordedPaths))
        } else if let branch = candidate.branch {
          guard !proof.worktrees.contains(where: { $0.branch.map { ActivityReconciler.sameIdentity($0, as: branch) } == true }),
            !proof.protectsBranch(branch), let baseReference = proof.baseReference,
            candidate.baseReference?.utf8.elementsEqual(baseReference.utf8) == true, let baseHead = proof.baseHead,
            baseHead == candidate.baseHead
          else { throw LogbookError.invalid("Branch is checked out or its integration proof changed.") }
          let mergeLink = GitHubPullLink(current.verifiedMerge?.pullRequestURL)
          try proof.checkout.verifyBinding()
          guard
            try isAncestor(candidate.head, of: baseHead, in: proof.directory)
              || mergeLink.map({
                try proof.checkout.verifyBinding()
                return try matchesEffectiveOrigin($0, in: proof.directory)
              }) == true
          else { throw LogbookError.invalid("Branch integration proof changed.") }
          // Compare-and-delete refuses a concurrently changed tip.
          try proof.checkout.verifyBinding()
          _ = try output(["update-ref", "--no-deref", "-d", "refs/heads/" + branch, candidate.head], in: proof.directory)
        } else {
          throw LogbookError.invalid("No cleanup target.")
        }
        results.append(
          LocalCleanupResult(
            id: candidate.id, title: candidate.path ?? candidate.branch ?? "Local work", repositoryPath: candidate.repositoryPath,
            succeeded: true,
            message: candidate.kind == .worktree
              ? "Removed worktree; branch retained unless separately selected." : "Deleted local branch reference."))
      } catch {
        results.append(
          candidate.refusal(
            error is CancellationError
              ? "Cancelled; rescan to verify whether an operation already took effect." : error.localizedDescription))
      }
    }
    return results
  }

  private func inspectExecutionRepository(
    requested: RepositoryProof, workspaces: [WorkspaceRoot], retainedCheckout: MaintenanceCheckoutProof?
  ) throws -> RepositoryProof {
    let mainPath = requested.worktrees[0].path
    if samePath(requested.directory.url.path, mainPath) { return requested }
    let execution = try inspectRepository(path: mainPath, workspaces: workspaces, retainedCheckout: retainedCheckout)
    guard requested.stable, requested.administration.hasSameIdentity(as: execution.administration),
      samePath(execution.worktrees[0].path, mainPath)
    else { throw LogbookError.invalid("Requested checkout no longer matches the main repository.") }
    return execution
  }

  private func verifyRequestedCheckout(_ candidate: LocalCleanupCandidate, proof: RepositoryProof, workspaces: [WorkspaceRoot]) throws {
    guard let requested = candidate.requestedCheckout else { throw LogbookError.invalid("Missing requested checkout proof.") }
    let path = requested.directory.url.path
    if wasRemovedByBatch(path, proof: proof, workspaces: workspaces) {
      guard requested.ancestors.filter({ !samePath($0.url.path, path) }).allSatisfy({ $0.matchesCurrentPath }) else {
        throw LogbookError.invalid("Requested checkout ancestry changed since review.")
      }
      return
    }
    let current = try inspectRepository(path: path, workspaces: workspaces, includeCleanupEvidence: false, retainedCheckout: requested)
    guard current.administration.hasSameIdentity(as: proof.administration) else {
      throw LogbookError.invalid("Requested checkout changed since review.")
    }
  }

  private func inspectRepository(
    path: String, workspaces: [WorkspaceRoot], includeCleanupEvidence: Bool = true, retainedCheckout: MaintenanceCheckoutProof? = nil
  ) throws -> RepositoryProof {
    let ancestry = try openAuthorized(path, workspaces: workspaces)
    let directory = try requiredDirectory(ancestry)
    guard let marker = try directory.information(named: ".git"), [S_IFDIR, S_IFREG].contains(marker.st_mode & S_IFMT) else {
      throw LogbookError.invalid("Expected a real Git checkout, not a symlinked .git marker.")
    }
    let checkout = try checkoutBinding(directory, ancestors: ancestry, marker: marker, workspaces: workspaces, retaining: retainedCheckout)
    let top = try checkoutLine(["rev-parse", "--show-toplevel"], checkout)
    guard samePath(top, directory.url.path) else { throw LogbookError.invalid("The selected path is not a repository checkout root.") }
    let common = try checkoutLine(["rev-parse", "--path-format=absolute", "--git-common-dir"], checkout)
    let administration = try requiredDirectory(checkout.commonAncestors)
    let checkoutAdministrativePath = try checkoutLine(["rev-parse", "--absolute-git-dir"], checkout)
    guard samePath(common, administration.url.path), samePath(checkoutAdministrativePath, checkout.administration.url.path) else {
      throw LogbookError.invalid("Git administration differs from the opened checkout binding.")
    }
    try checkout.verifyBinding()
    let worktrees = try Self.parseWorktrees(output(["worktree", "list", "--porcelain", "-z"], in: directory))
    var branches: [(name: String, head: String)] = []
    var baseReference: String?
    var baseHead: String?
    if includeCleanupEvidence {
      try checkout.verifyBinding()
      let refs = try output(["for-each-ref", "--format=%(refname)%00%(objectname)", "refs/heads/"], in: directory)
      for row in refs.components(separatedBy: "\n") where !row.isEmpty {
        let fields = row.components(separatedBy: "\0")
        guard fields.count == 2, let name = GitOutput.referenceName(String(fields[0]), under: "refs/heads/"),
          Self.validHead(String(fields[1]))
        else { throw LogbookError.invalid("Malformed branch inventory.") }
        branches.append((name, String(fields[1])))
      }
      try checkout.verifyBinding()
      let origin = try capture(GitDiscoveryQuery(directory: directory, arguments: ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]))
      if origin.status == 0 {
        guard let reference = GitOutput.line(from: origin.standardOutput),
          GitOutput.referenceName(reference, under: "refs/remotes/origin/") != nil
        else { throw LogbookError.invalid("Malformed origin default reference proof.") }
        baseReference = reference
      } else if origin.status != 1 {
        throw LogbookError.invalid(
          "Git origin default reference proof failed (status \(origin.status)): \(String(decoding: origin.standardError, as: UTF8.self))")
      }
      if baseReference == nil {
        baseReference = ["main", "master"].first(where: { name in branches.contains { $0.name == name } }).map { "refs/heads/" + $0 }
      }
      baseHead = try baseReference.map { try checkoutLine(["rev-parse", "--verify", $0], checkout) }
    }
    let proof = RepositoryProof(
      directory: directory, administration: administration, checkout: checkout, ancestors: ancestry + checkout.commonAncestors,
      worktrees: worktrees, branches: branches, baseReference: baseReference, baseHead: baseHead)
    guard proof.stable else { throw LogbookError.invalid("Repository ancestry changed.") }
    return proof
  }

  private func checkoutBinding(
    _ directory: OwnedDirectory, ancestors: [OwnedDirectory], marker: stat, workspaces: [WorkspaceRoot],
    retaining retained: MaintenanceCheckoutProof? = nil
  ) throws -> MaintenanceCheckoutProof {
    let markerSnapshot = GitCheckoutDiscovery.metadataSnapshot(marker)
    if let retained {
      try retained.verifyBinding()
      guard directory.hasSameIdentity(as: retained.directory) else {
        throw LogbookError.invalid("Requested checkout changed since review.")
      }
    }
    let administrativeAncestors: [OwnedDirectory]
    if markerSnapshot.kind == S_IFDIR {
      administrativeAncestors = ancestors + [try directory.child(named: ".git")]
    } else {
      let path = try gitPathFile(".git", in: directory, matching: markerSnapshot, prefix: "gitdir: ")
      administrativeAncestors = try openSelected(path, workspaces: workspaces, preservingParentComponents: true)
    }
    let administration = try requiredDirectory(administrativeAncestors)
    let commonMarker = try administration.information(named: "commondir").map({ GitCheckoutDiscovery.metadataSnapshot($0) })
    let commonAncestors: [OwnedDirectory]
    if let commonMarker {
      let path = try gitPathFile("commondir", in: administration, matching: commonMarker)
      commonAncestors = try openSelected(path, workspaces: workspaces, preservingParentComponents: true)
    } else {
      commonAncestors = administrativeAncestors
    }
    let checkout = MaintenanceCheckoutProof(
      directory: directory, ancestors: ancestors, marker: markerSnapshot, administration: administration,
      administrativeAncestors: administrativeAncestors, commonAncestors: commonAncestors, commonMarker: commonMarker)
    if let retained {
      try retained.verifyBinding()
      let retainedCommon = try requiredDirectory(retained.commonAncestors)
      guard administration.hasSameIdentity(as: retained.administration), commonAncestors.last?.hasSameIdentity(as: retainedCommon) == true
      else { throw LogbookError.invalid("Worktree Git commondir binding changed.") }
    }
    try checkout.verifyBinding()
    return checkout
  }

  private func gitPathFile(
    _ name: String, in directory: OwnedDirectory, matching snapshot: GitCheckoutDiscovery.HeadSnapshot, prefix: String = ""
  ) throws -> String {
    let file = try directory.openRegularFile(named: name)
    defer { try? file.close() }
    var opened = stat()
    guard inspectGitPathFile(file.fileDescriptor, &opened) == 0 else {
      let errorNumber = errno
      throw OwnedDirectory.posixError(operation: "Inspect opened Git path file \(name) in \(directory.url.path)", errorNumber: errorNumber)
    }
    guard GitCheckoutDiscovery.metadataSnapshot(opened) == snapshot, let bytes = try file.read(upToCount: 65_537), bytes.count <= 65_536,
      let line = String(bytes: bytes.reversed().drop(while: { $0 == 0x0A || $0 == 0x0D }).reversed(), encoding: .utf8),
      line.utf8.starts(with: prefix.utf8), !line.utf8.contains(0),
      try directory.information(named: name).map({ GitCheckoutDiscovery.metadataSnapshot($0) }) == snapshot
    else { throw LogbookError.invalid("Git path file is unreadable or changed: \(name)") }
    let path = String(decoding: line.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    guard !path.isEmpty else { throw LogbookError.invalid("Empty Git path file: \(name)") }
    return path.utf8.first == 0x2F ? path : directory.url.path + "/" + path
  }

  private func checkoutLine(_ arguments: [String], _ checkout: MaintenanceCheckoutProof) throws -> String {
    try checkout.verifyBinding()
    return try line(arguments, in: checkout.directory)
  }

  static func parseWorktrees(_ output: String) throws -> [MaintenanceWorktree] {
    guard output.hasSuffix("\0\0") else { throw LogbookError.invalid("Incomplete worktree inventory.") }
    var records: [MaintenanceWorktree] = []
    for block in output.components(separatedBy: "\0\0") where !block.isEmpty {
      var path: String?
      var head: String?
      var branch: String?
      var detached = false
      var bare = false
      var locked = false
      var prunable = false
      for field in block.components(separatedBy: "\0") {
        if field.hasPrefix("worktree ") && path == nil {
          path = String(decoding: field.utf8.dropFirst(9), as: UTF8.self)
        } else if field.hasPrefix("HEAD ") && head == nil {
          head = String(decoding: field.utf8.dropFirst(5), as: UTF8.self)
        } else if field.hasPrefix("branch ") && branch == nil {
          branch = GitOutput.referenceName(String(decoding: field.utf8.dropFirst(7), as: UTF8.self), under: "refs/heads/")
          guard branch != nil else { throw LogbookError.invalid("Invalid branch reference in worktree inventory.") }
        } else if field == "detached" && !detached {
          detached = true
        } else if field == "bare" && !bare {
          bare = true
        } else if (field == "locked" || field.hasPrefix("locked ")) && !locked {
          locked = true
        } else if (field == "prunable" || field.hasPrefix("prunable ")) && !prunable {
          prunable = true
        } else {
          throw LogbookError.invalid("Malformed worktree inventory field.")
        }
      }
      guard let path, path.utf8.first == 0x2F, !path.utf8.contains(0),
        bare ? (head == nil && branch == nil && !detached) : (head.map(validHead) == true && ((branch != nil) != detached))
      else { throw LogbookError.invalid("Malformed worktree inventory record.") }
      records.append(MaintenanceWorktree(path: path, head: head, branch: branch, isBare: bare, isLocked: locked, isPrunable: prunable))
    }
    guard !records.isEmpty, !records[0].isBare, Set(records.map { Data($0.path.utf8) }).count == records.count else {
      throw LogbookError.invalid("No unique main checkout in worktree inventory.")
    }
    return records
  }

  private static func validHead(_ value: String) -> Bool {
    [40, 64].contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private func output(_ arguments: [String], in directory: OwnedDirectory) throws -> String {
    try Task.checkCancellation()
    guard directory.matchesCurrentPath else { throw LogbookError.invalid("Git directory changed.") }
    let result = try capture(GitDiscoveryQuery(directory: directory, arguments: arguments))
    guard result.status == 0 else {
      throw LogbookError.invalid("Git \(arguments.first ?? "operation") failed: \(String(decoding: result.standardError, as: UTF8.self))")
    }
    guard let text = String(data: result.standardOutput, encoding: .utf8) else { throw LogbookError.invalid("Invalid UTF-8 Git output.") }
    return text
  }

  private func line(_ arguments: [String], in directory: OwnedDirectory) throws -> String {
    let value = GitOutput.line(from: try output(arguments, in: directory))
    guard !value.isEmpty else { throw LogbookError.invalid("Missing Git value.") }
    return value
  }

  private func matchesEffectiveOrigin(_ link: GitHubPullLink, in directory: OwnedDirectory) throws -> Bool {
    try Task.checkCancellation()
    guard directory.matchesCurrentPath else { throw LogbookError.invalid("Git directory changed.") }
    let result = try capture(GitDiscoveryQuery(directory: directory, arguments: ["remote", "get-url", "--all", "origin"]))
    if result.status == 2 { return false }
    guard result.status == 0, let urls = GitOutput.line(from: result.standardOutput) else {
      throw LogbookError.invalid("Could not verify the effective origin: \(String(decoding: result.standardError, as: UTF8.self))")
    }
    return !urls.utf8.contains(0x0A) && link.matchesOrigin(urls)
  }

  private func isAncestor(_ head: String, of base: String, in directory: OwnedDirectory) throws -> Bool {
    try Task.checkCancellation()
    guard directory.matchesCurrentPath else { throw LogbookError.invalid("Git directory changed.") }
    let result = try capture(GitDiscoveryQuery(directory: directory, arguments: ["merge-base", "--is-ancestor", head, base]))
    guard result.status == 0 || result.status == 1 else {
      throw LogbookError.invalid("Could not prove branch integration: \(String(decoding: result.standardError, as: UTF8.self))")
    }
    return result.status == 0
  }

  private func authorizedPath(_ path: String, workspaces: [WorkspaceRoot]) throws -> String {
    let resolution = pathResolution(path, workspaces: workspaces)
    guard resolution.authorizedRoot != nil else {
      throw LogbookError.invalid("Path is unavailable or outside authorised workspaces: \(path)")
    }
    return resolution.path
  }

  private func pathResolution(_ path: String, workspaces: [WorkspaceRoot]) -> WorkspacePathResolution {
    let grants = workspaces.filter(\.hasStablePath).flatMap { root in
      ([root.path] + root.aliases).map { WorkspacePathGrant(lexicalPath: $0, canonicalRoot: root.path) }
    }
    return workspacePathResolution(path, grants: grants)
  }

  private func openAuthorized(_ path: String, workspaces: [WorkspaceRoot]) throws -> [OwnedDirectory] {
    let resolved = try authorizedPath(path, workspaces: workspaces)
    return try openSelected(resolved, workspaces: workspaces)
  }

  private func selectedPath(_ path: String, workspaces: [WorkspaceRoot]) throws -> String {
    guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { throw LogbookError.invalid("Invalid checkout path.") }
    let normalized = macOSRootAlias(URL(fileURLWithPath: path).standardizedFileURL.path)
    for root in workspaces.filter(\.hasStablePath) {
      for alias in [root.path] + root.aliases {
        let prefix = macOSRootAlias(URL(fileURLWithPath: alias).standardizedFileURL.path)
        if normalized == prefix { return root.path }
        if normalized.utf8.starts(with: (prefix + "/").utf8) {
          return root.path + String(decoding: normalized.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        }
      }
    }
    throw LogbookError.invalid("Checkout path is outside selected workspaces.")
  }

  private func openSelected(_ resolved: String, workspaces: [WorkspaceRoot], preservingParentComponents: Bool = false) throws
    -> [OwnedDirectory]
  {
    let root = workspaces.filter(\.hasStablePath).filter {
      if preservingParentComponents { return OwnedDirectory.componentsAfterRootPrefix(resolved, root: $0.path) != nil }
      return samePath(resolved, $0.path) || macOSRootAlias(resolved).utf8.starts(with: (macOSRootAlias($0.path) + "/").utf8)
    }.min {
      if preservingParentComponents { return macOSRootAlias($0.path).utf8.count < macOSRootAlias($1.path).utf8.count }
      return $0.path.utf8.count < $1.path.utf8.count
    }
    guard let root else { throw LogbookError.invalid("No authorised workspace root.") }
    try beforeSelectedRootOpen?(root)
    let directory: OwnedDirectory
    do { directory = try OwnedDirectory.open(path: root.path) } catch  where isMissing(error) {
      throw LogbookError.invalid("Selected workspace is unavailable: \(root.path)")
    }
    try afterSelectedRootOpen?(root, directory)
    do {
      let ancestry = try directory.descendantAncestry(to: resolved, preservingParentComponents: preservingParentComponents)
      guard ancestry.allSatisfy({ $0.matchesCurrentPath }) else { throw LogbookError.invalid("Authorised ancestry changed.") }
      return ancestry
    } catch  where isMissing(error) && !directory.matchesCurrentPath {
      throw LogbookError.invalid("Selected workspace changed: \(root.path)")
    }
  }

  @discardableResult private func verifyCheckout(path: String, branch: String, proof: RepositoryProof, workspaces: [WorkspaceRoot]) throws
    -> MaintenanceCheckoutProof
  {
    let ancestry = try openAuthorized(path, workspaces: workspaces)
    let directory = try requiredDirectory(ancestry)
    guard let marker = try directory.information(named: ".git"), [S_IFDIR, S_IFREG].contains(marker.st_mode & S_IFMT) else {
      throw LogbookError.invalid("Checkout association could not be verified.")
    }
    let checkout = try checkoutBinding(directory, ancestors: ancestry, marker: marker, workspaces: workspaces)
    let administrativePath = try checkoutLine(["rev-parse", "--absolute-git-dir"], checkout)
    guard samePath(administrativePath, checkout.administration.url.path),
      try ActivityReconciler.sameIdentity(checkoutLine(["symbolic-ref", "--quiet", "HEAD"], checkout), as: "refs/heads/" + branch),
      try samePath(checkoutLine(["rev-parse", "--path-format=absolute", "--git-common-dir"], checkout), proof.administration.url.path),
      checkout.commonAncestors.last?.hasSameIdentity(as: proof.administration) == true,
      let currentMarker = try directory.information(named: ".git"),
      GitCheckoutDiscovery.metadataSnapshot(marker) == GitCheckoutDiscovery.metadataSnapshot(currentMarker),
      try samePath(checkoutLine(["rev-parse", "--absolute-git-dir"], checkout), administrativePath)
    else { throw LogbookError.invalid("Checkout association could not be verified.") }
    try checkout.verifyBinding()
    return checkout
  }

  private func requiredDirectory(_ ancestry: [OwnedDirectory]) throws -> OwnedDirectory {
    guard let directory = ancestry.last else { throw LogbookError.invalid("No opened directory.") }
    return directory
  }

  private func samePath(_ left: String, _ right: String) -> Bool {
    macOSRootAlias(URL(fileURLWithPath: left).standardizedFileURL.path)
      == macOSRootAlias(URL(fileURLWithPath: right).standardizedFileURL.path)
  }

  private func isMissing(_ error: Error) -> Bool {
    (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == Int(ENOENT)
  }

  private func isPositivelyAbsentCheckout(_ path: String, workspaces: [WorkspaceRoot]) -> Bool {
    guard let lexical = try? selectedPath(path, workspaces: workspaces),
      case .metadataOnly(_, .unresolved) = pathResolution(path, workspaces: workspaces)
    else { return false }
    do {
      _ = try openSelected(lexical, workspaces: workspaces)
      return false
    } catch { return isMissing(error) }
  }

  private func identity(kind: String, repository: String, value: String) -> String {
    "\(kind):\(Data(repository.utf8).base64EncodedString()):\(Data(value.utf8).base64EncodedString())"
  }

  private func matchingOwners(
    _ items: [WorkItem], branch: String?, proof: RepositoryProof, workspaces: [WorkspaceRoot], checkoutPath: String? = nil
  ) -> [WorkItem] {
    return items.filter { item in
      guard item.hasEligiblePaths, branch.map({ ActivityReconciler.sameIdentity(item.branch, as: $0) }) ?? (checkoutPath != nil),
        let path = resolvedRecordedPath(item.repositoryPath, proof: proof, workspaces: workspaces),
        repositoryOwnsRecordedPath(path, proof: proof, workspaces: workspaces)
      else { return false }
      if branch == nil, let checkoutPath {
        return resolvedRecordedPath(item.worktreePath ?? item.repositoryPath, proof: proof, workspaces: workspaces).map {
          samePath($0, checkoutPath)
        } == true
      }
      if let checkoutPath, let recorded = item.worktreePath {
        return resolvedRecordedPath(recorded, proof: proof, workspaces: workspaces).map { samePath($0, checkoutPath) } == true
      }
      return true
    }
  }

  private func resolvedRecordedPath(_ path: String, proof: RepositoryProof, workspaces: [WorkspaceRoot]) -> String? {
    let resolution = pathResolution(path, workspaces: workspaces)
    guard let lexical = try? selectedPath(path, workspaces: workspaces) else { return nil }
    for removed in removedWorktrees {
      guard let recorded = removed.recordedPaths.first(where: { samePath($0.path, lexical) }) else { continue }
      guard case .metadataOnly(_, .unresolved) = resolution, wasRemovedByBatch(removed.path, proof: proof, workspaces: workspaces),
        recorded.aliases.allSatisfy({ $0.stable })
      else { return nil }
      return removed.path
    }
    return resolution.authorizedRoot != nil ? resolution.path : nil
  }

  private func recordedPaths(for checkoutPath: String, items: [WorkItem], workspaces: [WorkspaceRoot], survivingAncestors: [OwnedDirectory])
    throws -> [RecordedPath]
  {
    var paths = Set([checkoutPath])
    for item in items where item.hasEligiblePaths {
      paths.insert(item.repositoryPath)
      if let worktree = item.worktreePath { paths.insert(worktree) }
    }
    var recorded: [RecordedPath] = []
    var retainedAncestors =
      survivingAncestors.count
      + removedWorktrees.reduce(0) {
        $0 + $1.survivingAncestors.count + $1.recordedPaths.flatMap(\.aliases).reduce(0) { $0 + $1.ancestors.count }
      }
    guard retainedAncestors <= 256 else { throw LogbookError.invalid("Cleanup ownership proof exceeded its resource limit.") }
    for path in paths.sorted() {
      guard let resolved = try? authorizedPath(path, workspaces: workspaces), samePath(resolved, checkoutPath) else { continue }
      let lexical = try selectedPath(path, workspaces: workspaces)
      var aliases: [RecordedAlias] = []
      if !samePath(lexical, resolved) {
        guard
          let root = workspaces.filter(\.hasStablePath).filter({
            macOSRootAlias(lexical).utf8.starts(with: (macOSRootAlias($0.path) + "/").utf8)
          }).min(by: { $0.path.utf8.count < $1.path.utf8.count })
        else { throw LogbookError.invalid("No authorised alias root.") }
        let suffix = macOSRootAlias(lexical).utf8.dropFirst(macOSRootAlias(root.path).utf8.count)
        var parentPath = root.path
        for component in suffix.split(separator: 0x2F).map({ String(decoding: $0, as: UTF8.self) }) {
          let ancestry = try openAuthorized(parentPath, workspaces: workspaces)
          let parent = try requiredDirectory(ancestry)
          guard let information = try parent.information(named: component) else { throw LogbookError.invalid("Recorded alias changed.") }
          if information.st_mode & S_IFMT == S_IFLNK {
            retainedAncestors += ancestry.count
            guard retainedAncestors <= 256 else { throw LogbookError.invalid("Cleanup ownership proof exceeded its resource limit.") }
            aliases.append(
              RecordedAlias(
                directory: parent, ancestors: ancestry, name: component, marker: GitCheckoutDiscovery.metadataSnapshot(information)))
          }
          parentPath += "/" + component
        }
      }
      guard aliases.allSatisfy({ $0.stable }), samePath(try authorizedPath(path, workspaces: workspaces), checkoutPath) else {
        throw LogbookError.invalid("Recorded alias changed during review.")
      }
      recorded.append(RecordedPath(path: lexical, aliases: aliases))
    }
    return recorded
  }

  private func repositoryOwnsRecordedPath(_ path: String, proof: RepositoryProof, workspaces: [WorkspaceRoot]) -> Bool {
    if proof.worktrees.contains(where: { samePath($0.path, path) }) { return true }
    return wasRemovedByBatch(path, proof: proof, workspaces: workspaces)
  }

  private func wasRemovedByBatch(_ path: String, proof: RepositoryProof, workspaces: [WorkspaceRoot]) -> Bool {
    wasRemovedByBatch(path, administration: proof.administration, workspaces: workspaces)
  }

  private func wasRemovedByBatch(_ path: String, administration: OwnedDirectory?, workspaces: [WorkspaceRoot]) -> Bool {
    guard let administration,
      removedWorktrees.contains(where: {
        samePath($0.path, path) && $0.administration.hasSameIdentity(as: administration)
          && $0.survivingAncestors.allSatisfy({ $0.matchesCurrentPath })
      })
    else { return false }
    do {
      _ = try openSelected(path, workspaces: workspaces)
      return false
    } catch { return isMissing(error) }
  }

  private func recordedOwners(_ items: [WorkItem], target: CleanupTarget) -> [WorkItem] {
    items.filter { item in
      guard item.hasEligiblePaths, samePath(item.repositoryPath, target.repositoryPath),
        target.branch.map({ ActivityReconciler.sameIdentity(item.branch, as: $0) }) ?? true
      else { return false }
      if let path = target.worktreePath, let recorded = item.worktreePath { return samePath(path, recorded) }
      return target.branch != nil || target.worktreePath == nil
        || target.worktreePath.map { samePath(item.worktreePath ?? item.repositoryPath, $0) } == true
    }
  }
}
