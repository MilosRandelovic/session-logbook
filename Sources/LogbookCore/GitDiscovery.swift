import Darwin
import Foundation

public struct GitDiscovery: Sendable {
  /// Where a scan gets its repositories: the list in the configuration, or a walk through the folders.
  enum RepositorySource: Sendable { case listed, folders }

  public let maximumDepth: Int
  var repositorySource = RepositorySource.listed
  var now: @Sendable () -> Date
  var workspaceWillOpen: (@Sendable (_ workspace: URL) -> Void)?
  var workingTreeWillOpen: (@Sendable (_ workingTree: URL) -> Void)?
  var directoryOpened: (@Sendable (_ directory: URL) -> Void)?
  var childClassified: (@Sendable (_ child: URL) -> Void)?
  var entryWillInspect: (@Sendable (_ entry: URL) -> Void)?
  var branchWillInspect: (@Sendable (_ branch: String) -> Void)?
  var detachedWorktreeWillInspect: (@Sendable (_ path: String) -> Void)?
  var dirtyPathWillInspect: (@Sendable (_ path: String) -> Void)?
  var dirtyDirectoryOpened: (@Sendable (_ directory: OwnedDirectory) -> Void)?
  var dirtyDirectoryOpening = DirectoryChildOpeningOperations()
  var dirtyInformationRead: (@Sendable () -> Void)?
  var dirtyRecordWillInspect: (@Sendable (_ record: String) -> Void)?
  var markerInformation: (@Sendable (_ directory: OwnedDirectory) throws -> stat?)?
  var enumerateDirectory: (@Sendable (_ directory: OwnedDirectory) throws -> [String])?
  var finderMetadata = FinderMetadataOperations()
  var capture: @Sendable (_ query: GitDiscoveryQuery) throws -> SubprocessOutput

  public init(runtime: LogbookRuntime, maximumDepth: Int = 4) {
    self.maximumDepth = maximumDepth
    self.now = runtime.now
    self.capture = { query in
      try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", "."] + query.arguments, timeout: 20,
        workingDirectoryDescriptor: query.directory.descriptor,
        environment: GitDiscoveryEnvironment.restricted(inherited: runtime.environment), afterLaunch: nil)
    }
  }

  public func discover(in workspaces: [WorkspaceRoot]) -> [DiscoveredWork] { scan(in: workspaces).items }

  public func scan(in workspaces: [WorkspaceRoot]) -> DiscoveryScan<DiscoveredWork> {
    let evaluatedAt = now()
    var discovered: [DiscoveryIdentity: DiscoveredWork] = [:]
    var stagedRepositories: [StagedRepository] = []
    let diagnostics = ScanDiagnostics()
    let stableWorkspaces = workspaces.filter { workspace in
      guard workspace.hasStablePath else {
        diagnostics.record(
          workspace.path == "/"
            ? "Refusing the filesystem root as a workspace" : "Workspace is unavailable or redirected: \(workspace.path)",
          scope: .workspace(workspace.path))
        return false
      }
      return true
    }
    let workspacePaths = stableWorkspaces.map { macOSRootAlias($0.path) }
    let workspaceAliases = Dictionary(
      stableWorkspaces.flatMap { workspace in
        workspace.aliases.compactMap { alias -> (String, String)? in
          guard alias.utf8.first == 0x2F, !alias.utf8.contains(0) else { return nil }
          return (macOSRootAlias(URL(fileURLWithPath: alias).standardizedFileURL.path), macOSRootAlias(workspace.path))
        }
      }, uniquingKeysWith: { first, _ in first })

    var openedWorkspaces: [(workspace: WorkspaceRoot, directory: OwnedDirectory)] = []
    for workspace in stableWorkspaces {
      diagnostics.scope = .workspace(workspace.path)
      guard !Task.isCancelled else { break }
      do {
        workspaceWillOpen?(URL(fileURLWithPath: workspace.path))
        let root = try OwnedDirectory.open(path: workspace.path)
        openedWorkspaces.append((workspace, root))
      } catch { diagnostics.record("Could not open workspace \(workspace.path): \(error.localizedDescription)") }
    }
    let workspaceDirectories = openedWorkspaces.map(\.directory)
    var workspaceAncestries: [(workspace: WorkspaceRoot, directory: OwnedDirectory, ancestors: [OwnedDirectory])] = []
    for (workspace, root) in openedWorkspaces {
      diagnostics.scope = .workspace(workspace.path)
      do {
        guard let broadest = broadestWorkspace(containing: macOSRootAlias(root.url.path), directories: workspaceDirectories) else {
          continue
        }
        let ancestry = try broadest.descendantAncestry(to: root.url.path)
        guard ancestry.last?.hasSameIdentity(as: root) == true, ancestry.allSatisfy({ $0.matchesCurrentPath }) else {
          diagnostics.record("Workspace ancestry changed during scan: \(workspace.path)")
          continue
        }
        workspaceAncestries.append((workspace, root, Array(ancestry.dropLast())))
      } catch { diagnostics.record("Could not open workspace ancestry \(workspace.path): \(error.localizedDescription)") }
    }
    for (workspace, root, ancestors) in workspaceAncestries {
      diagnostics.scope = .workspace(workspace.path)
      guard !Task.isCancelled else { break }
      let visit: (_ repository: OwnedDirectory) -> [StagedWork] = { repository in
        let items = inspect(
          repository: repository, workspace: workspace, allWorkspacePaths: workspacePaths, workspaceAliases: workspaceAliases,
          workspaceDirectories: workspaceDirectories, evaluatedAt: evaluatedAt, diagnostics: diagnostics)
        guard repository.matchesCurrentPath else {
          diagnostics.record("Repository changed during scan: \(repository.url.path)")
          return []
        }
        return items
      }
      let repositories =
        switch repositorySource {
        case .listed: visitListed(workspace.repositories, in: root, ancestors: ancestors, diagnostics: diagnostics, body: visit)
        case .folders: visitRepositories(in: root, ancestors: ancestors, depth: 0, diagnostics: diagnostics, body: visit)
        }
      guard root.matchesCurrentPath, !Task.isCancelled else {
        diagnostics.record("Workspace changed during scan: \(workspace.path)")
        continue
      }
      stagedRepositories.append(contentsOf: repositories)
    }

    var verified: [(work: StagedWork, item: DiscoveredWork?, ancestors: [OwnedDirectory])] = []
    for repository in stagedRepositories {
      diagnostics.scope = repository.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, repository.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Directory changed before scan publication: \(repository.ancestors.last?.url.path ?? "workspace")")
        continue
      }
      for work in repository.work {
        let item = work.checkout.map { verifyWorktree($0, diagnostics: diagnostics) ? work.item : work.metadata } ?? work.item
        // A hidden clean default still owns a checkout proof that subsequent queries can invalidate.
        verified.append((work, item, repository.ancestors))
      }
    }
    var outcomes: [(work: StagedWork, item: DiscoveredWork?, ancestors: [OwnedDirectory])] = []
    for candidate in verified {
      diagnostics.scope = candidate.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, candidate.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Directory changed before scan publication: \(candidate.ancestors.last?.url.path ?? "workspace")")
        continue
      }
      if let proof = candidate.work.checkout, (!verifyWorktree(proof, diagnostics: diagnostics) || !proof.hasStableDirectories) {
        diagnostics.record("Working tree changed before scan publication: \(proof.directory.url.path)")
        outcomes.append((candidate.work, candidate.work.metadata, candidate.ancestors))
      } else {
        outcomes.append(candidate)
      }
    }

    // No Git queries occur after this point: later verification cannot invalidate already published siblings.
    for outcome in outcomes {
      diagnostics.scope = outcome.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, outcome.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Directory changed before scan publication: \(outcome.ancestors.last?.url.path ?? "workspace")")
        continue
      }
      let item: DiscoveredWork?
      if !outcome.work.hasValidDirtyAncestry {
        diagnostics.record(
          "Dirty path proof unavailable before scan publication: \(outcome.work.checkout?.directory.url.path ?? "checkout")",
          kind: outcome.work.metadata == nil ? .inventory : .activity)
        item = outcome.work.metadata
      } else if !outcome.work.dirtyObservations.allSatisfy({ $0.hasStableAncestry })
        || !outcome.work.dirtyDirectories.allSatisfy({ $0.matchesCurrentPath })
      {
        diagnostics.record(
          "Dirty path ancestry changed before scan publication: \(outcome.work.checkout?.directory.url.path ?? "checkout")",
          kind: outcome.work.metadata == nil ? .inventory : .activity)
        item = outcome.work.metadata
      } else if let proof = outcome.work.checkout, !proof.hasStableDirectories {
        diagnostics.record("Working tree changed before scan publication: \(proof.directory.url.path)")
        item = outcome.work.metadata
      } else {
        item = outcome.item
      }
      if let item { discovered[DiscoveryIdentity(item)] = item }
    }

    let items = discovered.values.sorted(by: Self.isOrderedBefore)
    return DiscoveryScan(items: items, issues: diagnostics.issues)
  }

  static func isOrderedBefore(_ left: DiscoveredWork, _ right: DiscoveredWork) -> Bool {
    let repositoryOrder = left.repositoryName.localizedStandardCompare(right.repositoryName)
    if repositoryOrder != .orderedSame { return repositoryOrder == .orderedAscending }
    let branchOrder = left.branch.localizedStandardCompare(right.branch)
    if branchOrder != .orderedSame { return branchOrder == .orderedAscending }
    return left.id < right.id
  }

  /// Every repository below a folder, for offering them when the user adds a workspace or repositories to one.
  public func repositories(below folder: URL) throws -> [String] {
    let root = try OwnedDirectory.open(path: folder.resolvingSymlinksInPath().path)
    let found = visitRepositories(in: root, ancestors: [], depth: 0, diagnostics: ScanDiagnostics()) { _ in [] }
    try Task.checkCancellation()
    let prefix = root.url.path + "/"
    return found.compactMap { $0.ancestors.last?.url.path }.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private func visitListed(
    _ paths: [String], in root: OwnedDirectory, ancestors: [OwnedDirectory], diagnostics: ScanDiagnostics,
    body: (_ repository: OwnedDirectory) -> [StagedWork]
  ) -> [StagedRepository] {
    paths.flatMap { path -> [StagedRepository] in
      guard !Task.isCancelled else { return [] }
      // A listed repository that isn’t on this Mac has no local work, so its absence leaves nothing out of the scan.
      guard FileManager.default.fileExists(atPath: path) else { return [] }
      do {
        let ancestry = try root.descendantAncestry(to: path)
        guard let repository = ancestry.last else { return [] }
        guard try (markerInformation?(repository) ?? repository.information(named: ".git")) != nil else {
          diagnostics.record("\(path) is listed in the configuration but isn’t a Git repository.", scope: .repository(path))
          return []
        }
        return visitRepositories(
          in: repository, ancestors: ancestors + ancestry.dropLast(), depth: maximumDepth, diagnostics: diagnostics, body: body)
      } catch {
        diagnostics.record("Could not open repository \(path): \(error.localizedDescription)", scope: .repository(path))
        return []
      }
    }
  }

  private func visitRepositories(
    in directory: OwnedDirectory, ancestors: [OwnedDirectory], depth: Int, diagnostics: ScanDiagnostics,
    body: (_ repository: OwnedDirectory) -> [StagedWork]
  ) -> [StagedRepository] {
    let previousScope = diagnostics.scope
    diagnostics.scope = .workspace(directory.url.path)
    defer { diagnostics.scope = previousScope }
    guard !Task.isCancelled else { return [] }
    directoryOpened?(directory.url)
    do {
      if let marker = try (markerInformation?(directory) ?? directory.information(named: ".git")) {
        guard marker.st_mode & S_IFMT != S_IFLNK else {
          diagnostics.record("Skipped symlinked Git marker in \(directory.url.path)")
          return []
        }
        return [StagedRepository(ancestors: ancestors + [directory], work: body(directory))]
      }
    } catch { diagnostics.record("Could not inspect Git marker in \(directory.url.path): \(error.localizedDescription)") }
    guard depth < maximumDepth else { return [] }
    var items: [StagedRepository] = []
    let ignoredNames: Set<String> = ["node_modules", "DerivedData", ".build", "build", "dist", "Pods", "vendor"]
    do {
      for name in try (enumerateDirectory?(directory) ?? directory.entries()) {
        try Task.checkCancellation()
        guard !ignoredNames.contains(name) else { continue }
        let entry = directory.url.appendingPathComponent(name)
        entryWillInspect?(entry)
        do {
          guard let information = try directory.information(named: name) else {
            diagnostics.record("Entry changed during workspace scan: \(entry.path)")
            continue
          }
          guard isScanDirectory(name: name, information: information) else { continue }
          childClassified?(entry)
          let child = try directory.child(named: name)
          guard !(try child.isPackageOrBundle(operations: finderMetadata)) else { continue }
          items.append(
            contentsOf: visitRepositories(
              in: child, ancestors: ancestors + [directory], depth: depth + 1, diagnostics: diagnostics, body: body))
        } catch {
          diagnostics.record("Could not inspect \(directory.url.appendingPathComponent(name).path): \(error.localizedDescription)")
        }
      }
    } catch { diagnostics.record("Could not enumerate workspace directory \(directory.url.path): \(error.localizedDescription)") }
    guard depth == 0 || directory.matchesCurrentPath else {
      diagnostics.record("Directory changed during workspace scan: \(directory.url.path)")
      return []
    }
    return items
  }

  private func inspect(
    repository: OwnedDirectory, workspace: WorkspaceRoot, allWorkspacePaths: [String], workspaceAliases: [String: String],
    workspaceDirectories: [OwnedDirectory], evaluatedAt: Date, diagnostics: ScanDiagnostics
  ) -> [StagedWork] {
    let previousScope = diagnostics.scope
    diagnostics.scope = .repository(repository.url.path)
    defer { diagnostics.scope = previousScope }
    guard
      git(["rev-parse", "--is-inside-work-tree"], at: repository, diagnostics: diagnostics)?.trimmingCharacters(in: .whitespacesAndNewlines)
        == "true"
    else { return [] }

    let worktreeOutput = git(["worktree", "list", "--porcelain"], at: repository, diagnostics: diagnostics)
    let inventory = worktreeOutput.flatMap(parseWorktrees)
    if worktreeOutput != nil && inventory == nil {
      diagnostics.record("Git returned an empty or malformed worktree inventory in \(repository.url.path).")
    }
    let worktrees = inventory ?? []
    let firstWorktreePath = worktrees.first?.path ?? repository.url.path
    let repositoryPath =
      isInsideAnyWorkspace(firstWorktreePath, workspaces: allWorkspacePaths, aliases: workspaceAliases)
      ? canonicalPath(firstWorktreePath) : firstWorktreePath
    let repositoryName = URL(fileURLWithPath: repositoryPath).lastPathComponent
    let branches = parseBranches(
      git(
        ["for-each-ref", "--format=%(refname)%09%(upstream:short)%09%(committerdate:unix)%09%(subject)", "refs/heads"], at: repository,
        diagnostics: diagnostics) ?? "")
    let defaultBranch = discoverDefaultBranch(
      at: repository, branchNames: Set(branches.map { Data($0.name.utf8) }), diagnostics: diagnostics)
    let mergedBranches = discoverMergedBranches(at: repository, defaultBranch: defaultBranch, diagnostics: diagnostics)
    let repositoryAdministration = openCommonDirectory(at: repository, diagnostics: diagnostics)
    var results: [StagedWork] = []

    for branch in branches {
      guard !Task.isCancelled else { return [] }
      branchWillInspect?(branch.name)
      let matchingWorktrees = worktrees.filter { $0.branch.map { ActivityReconciler.sameIdentity($0, as: branch.name) } == true }
      let candidates: [WorktreeRecord?] = matchingWorktrees.isEmpty ? [nil] : matchingWorktrees.map { Optional($0) }
      for worktree in candidates {
        let isDefault = defaultBranch.map { ActivityReconciler.sameIdentity(branch.name, as: $0) } == true
        let authorization = worktree.map {
          worktreeAuthorization($0.path, workspaces: allWorkspacePaths, aliases: workspaceAliases, diagnostics: diagnostics)
        }
        let isOutside = authorization.map { $0 != .inside } ?? false
        let checkout = worktree.flatMap { value -> WorktreeProof? in
          guard !isOutside, let repositoryAdministration else { return nil }
          return openVerifiedWorktree(
            value, repositoryAdministration: repositoryAdministration, workspaceDirectories: workspaceDirectories, diagnostics: diagnostics)
        }
        let workingTreeState = checkout.flatMap { inspectWorkingTree(at: $0.directory, evaluatedAt: evaluatedAt, diagnostics: diagnostics) }
        let isDirty = workingTreeState?.isDirty ?? false
        let metadata = DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: repositoryPath, repositoryName: repositoryName, branch: branch.name,
          upstream: branch.upstream, lastCommitSubject: branch.subject,
          lastCommitAt: branch.timestamp.map(Date.init(timeIntervalSince1970:)))

        if inventory != nil && isDefault
          && (worktree == nil || (isOutside && authorization != .unresolved) || workingTreeState?.isDirty == false)
        {
          if let checkout { results.append(StagedWork(item: nil, checkout: checkout, metadata: metadata)) }
          continue
        }
        if inventory != nil && worktree == nil && mergedBranches.contains(Data(branch.name.utf8)) { continue }

        results.append(
          StagedWork(
            item: DiscoveredWork(
              workspaceID: workspace.id, repositoryPath: repositoryPath, repositoryName: repositoryName, branch: branch.name,
              worktreePath: isOutside ? worktree?.path : checkout.map { macOSRootAlias($0.directory.url.path) }, upstream: branch.upstream,
              lastCommitSubject: branch.subject, lastCommitAt: branch.timestamp.map(Date.init(timeIntervalSince1970:)),
              workingTreeActivityAt: workingTreeState?.latestModificationAt, isDirty: isDirty, isOutsideWorkspace: isOutside),
            checkout: checkout, metadata: metadata, dirtyObservations: workingTreeState?.observations ?? [],
            hasValidDirtyAncestry: workingTreeState?.hasValidAncestry ?? true, dirtyDirectories: workingTreeState?.directories ?? []))
      }
    }

    for worktree in worktrees where worktree.branch == nil && !worktree.isBare {
      guard !Task.isCancelled else { return [] }
      detachedWorktreeWillInspect?(worktree.path)
      let isOutside =
        worktreeAuthorization(worktree.path, workspaces: allWorkspacePaths, aliases: workspaceAliases, diagnostics: diagnostics) != .inside
      let checkout =
        isOutside
        ? nil
        : repositoryAdministration.flatMap {
          openVerifiedWorktree(worktree, repositoryAdministration: $0, workspaceDirectories: workspaceDirectories, diagnostics: diagnostics)
        }
      let worktreeDirectory = checkout?.directory
      let workingTreeState = worktreeDirectory.flatMap { inspectWorkingTree(at: $0, evaluatedAt: evaluatedAt, diagnostics: diagnostics) }
      let commitTimestamp = worktreeDirectory.flatMap {
        git(["show", "-s", "--format=%ct", "HEAD"], at: $0, diagnostics: diagnostics)?.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      results.append(
        StagedWork(
          item: DiscoveredWork(
            workspaceID: workspace.id, repositoryPath: repositoryPath, repositoryName: repositoryName,
            branch: "detached@\(worktree.head.prefix(8))",
            worktreePath: isOutside ? worktree.path : worktreeDirectory.map { macOSRootAlias($0.url.path) },
            lastCommitSubject: "Detached worktree",
            lastCommitAt: commitTimestamp.flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:)),
            workingTreeActivityAt: workingTreeState?.latestModificationAt, isDirty: workingTreeState?.isDirty ?? false,
            isOutsideWorkspace: isOutside, isDetachedCheckout: true), checkout: checkout, metadata: nil,
          dirtyObservations: workingTreeState?.observations ?? [], hasValidDirtyAncestry: workingTreeState?.hasValidAncestry ?? true,
          dirtyDirectories: workingTreeState?.directories ?? []))
    }
    return results
  }

  private func openCommonDirectory(at directory: OwnedDirectory, diagnostics: ScanDiagnostics) -> OwnedDirectory? {
    guard let output = git(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: directory, diagnostics: diagnostics) else {
      return nil
    }
    let path = GitOutput.line(from: output)
    do { return try OwnedDirectory.open(path: path) } catch {
      diagnostics.record("Could not inspect Git administrative directory for \(directory.url.path): \(error.localizedDescription)")
      return nil
    }
  }

  private func openVerifiedWorktree(
    _ record: WorktreeRecord, repositoryAdministration: OwnedDirectory, workspaceDirectories: [OwnedDirectory], diagnostics: ScanDiagnostics
  ) -> WorktreeProof? {
    guard let ancestry = openWorkingTree(at: record.path, workspaceDirectories: workspaceDirectories, diagnostics: diagnostics),
      let directory = ancestry.last, let administration = openCommonDirectory(at: directory, diagnostics: diagnostics)
    else { return nil }
    let proof = WorktreeProof(
      directory: directory, ancestors: ancestry, administration: administration, repositoryAdministration: repositoryAdministration,
      record: record)
    return verifyWorktree(proof, diagnostics: diagnostics) ? proof : nil
  }

  private func verifyWorktree(_ proof: WorktreeProof, diagnostics: ScanDiagnostics) -> Bool {
    let previousScope = diagnostics.scope
    diagnostics.scope = .repository(proof.directory.url.path)
    defer { diagnostics.scope = previousScope }
    do {
      guard let marker = try proof.directory.information(named: ".git"), marker.st_mode & S_IFMT != S_IFLNK, proof.hasStableDirectories,
        proof.administration.hasSameIdentity(as: proof.repositoryAdministration),
        let currentAdministration = openCommonDirectory(at: proof.directory, diagnostics: diagnostics),
        currentAdministration.hasSameIdentity(as: proof.administration),
        let checkoutOutput = git(["rev-parse", "--show-toplevel"], at: proof.directory, diagnostics: diagnostics),
        macOSRootAlias(GitOutput.line(from: checkoutOutput)) == macOSRootAlias(proof.directory.url.path),
        let headOutput = git(["rev-parse", "HEAD"], at: proof.directory, diagnostics: diagnostics),
        GitOutput.line(from: headOutput) == proof.record.head, try branchMatchesInventory(proof), proof.hasStableDirectories
      else {
        diagnostics.record("Worktree no longer matches its repository inventory: \(proof.directory.url.path)")
        return false
      }
      return true
    } catch {
      diagnostics.record("Could not verify worktree \(proof.directory.url.path): \(error.localizedDescription)")
      return false
    }
  }

  private func branchMatchesInventory(_ proof: WorktreeProof) throws -> Bool {
    try Task.checkCancellation()
    let result = try capture(GitDiscoveryQuery(directory: proof.directory, arguments: ["symbolic-ref", "--quiet", "HEAD"]))
    if let branch = proof.record.branch {
      guard result.status == 0, let fullReference = GitOutput.line(from: result.standardOutput),
        let current = GitOutput.referenceName(fullReference, under: "refs/heads/")
      else { return false }
      return ActivityReconciler.sameIdentity(current, as: branch)
    }
    return result.status == 1 && result.standardOutput.isEmpty
  }

  private func discoverDefaultBranch(at repositoryURL: OwnedDirectory, branchNames: Set<Data>, diagnostics: ScanDiagnostics) -> String? {
    if let output = git(
      ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: repositoryURL, diagnostics: diagnostics, expectedExitStatuses: [1]),
      !GitOutput.line(from: output).isEmpty
    {
      let remote = GitOutput.line(from: output)
      if let branch = GitOutput.referenceName(remote, under: "refs/remotes/origin/") { return branch }
      diagnostics.record("Default branch reference has an unexpected namespace in \(repositoryURL.url.path)")
    }
    return ["main", "master", "develop", "development"].first { branchNames.contains(Data($0.utf8)) }
  }

  private func discoverMergedBranches(at repositoryURL: OwnedDirectory, defaultBranch: String?, diagnostics: ScanDiagnostics) -> Set<Data> {
    guard let defaultBranch,
      let output = git(
        ["branch", "--merged", "refs/heads/" + defaultBranch, "--format=%(refname)"], at: repositoryURL, diagnostics: diagnostics)
    else { return [] }
    return Set(output.split(separator: "\n").compactMap { GitOutput.referenceName(String($0), under: "refs/heads/") }.map { Data($0.utf8) })
  }

  private func parseBranches(_ output: String) -> [BranchRecord] {
    output.split(separator: "\n").compactMap { line in
      let values = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
      guard let reference = values.first, let name = GitOutput.referenceName(reference, under: "refs/heads/") else { return nil }
      return BranchRecord(
        name: name, upstream: values.count > 1 && !values[1].isEmpty ? values[1] : nil,
        timestamp: values.count > 2 ? TimeInterval(values[2]) : nil,
        subject: values.count > 3 && !values[3].isEmpty ? values[3] : "Discovered local branch")
    }
  }

  private func parseWorktrees(_ output: String) -> [WorktreeRecord]? {
    var results: [WorktreeRecord] = []
    for block in output.components(separatedBy: "\n\n") where !block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      var path: String?
      var head: String?
      var branch: String?
      var detached = false
      var bare = false
      for line in block.split(separator: "\n").map(String.init) {
        if line.hasPrefix("worktree ") {
          guard path == nil else { return nil }
          path = String(line.dropFirst("worktree ".count))
          guard path?.utf8.first == 0x2F else { return nil }
        } else if line.hasPrefix("HEAD ") {
          guard path != nil, head == nil else { return nil }
          let value = String(line.dropFirst("HEAD ".count))
          guard [40, 64].contains(value.utf8.count),
            value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
          else { return nil }
          head = value
        } else if line.utf8.starts(with: "branch refs/heads/".utf8) {
          guard path != nil, branch == nil else { return nil }
          branch = String(decoding: line.utf8.dropFirst("branch refs/heads/".utf8.count), as: UTF8.self)
          guard branch?.isEmpty == false else { return nil }
        } else if line == "detached" {
          guard path != nil, !detached else { return nil }
          detached = true
        } else if line == "bare" {
          guard path != nil, !bare else { return nil }
          bare = true
        } else if line == "locked" || line.hasPrefix("locked ") || line == "prunable" || line.hasPrefix("prunable ") {
          guard path != nil else { return nil }
        } else {
          return nil
        }
      }
      guard let path else { return nil }
      if bare {
        guard head == nil, branch == nil, !detached else { return nil }
      } else {
        guard head != nil, (branch != nil) != detached else { return nil }
      }
      results.append(
        WorktreeRecord(path: URL(fileURLWithPath: path).standardizedFileURL.path, head: head ?? "unknown", branch: branch, isBare: bare))
    }
    return results.isEmpty ? nil : results
  }

  private func inspectWorkingTree(at directory: OwnedDirectory, evaluatedAt: Date, diagnostics: ScanDiagnostics) -> WorkingTreeState? {
    let previousScope = diagnostics.scope
    let previousKind = diagnostics.kind
    diagnostics.scope = .repository(directory.url.path)
    diagnostics.kind = .activity
    defer {
      diagnostics.scope = previousScope
      diagnostics.kind = previousKind
    }
    guard let output = git(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], at: directory, diagnostics: diagnostics) else {
      return nil
    }
    var records = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    if records.last == "" { records.removeLast() }
    var modificationDates: [Date] = []
    var observations: [OwnedModificationObservation] = []
    var directories: [Data: OwnedDirectory] = [:]
    var hasValidAncestry = true
    var unavailableDateCount = 0
    var index = 0

    while index < records.count {
      guard !Task.isCancelled else { return nil }
      let record = records[index]
      dirtyRecordWillInspect?(record)
      let bytes = Array(record.utf8)
      let status = String(decoding: bytes.prefix(2), as: UTF8.self)
      let validOrdinary =
        (status.first == " " && "MTADRC".contains(status.last ?? "?"))
        || ("MTARC".contains(status.first ?? "?") && " MTD".contains(status.last ?? "?")) || (status.first == "D" && status.last == " ")
      let validStatus = validOrdinary || ["DD", "AU", "UD", "UA", "DU", "AA", "UU", "??", "!!"].contains(status)
      let hasCompanion = status.contains("R") || status.contains("C")
      let companionIsValid = !hasCompanion || (index + 1 < records.count && !records[index + 1].isEmpty)
      guard bytes.count >= 4, bytes[2] == 0x20, validStatus, companionIsValid else {
        unavailableDateCount += 1
        index += 1
        continue
      }
      let path = String(decoding: bytes.dropFirst(3), as: UTF8.self)
      // Porcelain deletions have no live file timestamp. Dirty state remains valid without inventing when the deletion happened.
      if validOrdinary && (status.last == "D" || status == "D ") {
        index += hasCompanion ? 2 : 1
        continue
      }
      dirtyPathWillInspect?(path)
      do {
        if let observation = try directory.modificationObservation(
          relativePath: path, directories: &directories, childOpening: dirtyDirectoryOpening, directoryOpened: dirtyDirectoryOpened,
          informationRead: dirtyInformationRead)
        {
          let date = observation.date
          if date.timeIntervalSince1970.isFinite && date <= evaluatedAt {
            modificationDates.append(date)
            observations.append(observation)
          }
        } else {
          unavailableDateCount += 1
        }
      } catch is CancellationError { return nil } catch {
        unavailableDateCount += 1
        if error is OwnedModificationFailure {
          hasValidAncestry = false
          diagnostics.record(error.localizedDescription)
        }
        if let boundaryError = error as? LogbookError { diagnostics.record(boundaryError.localizedDescription) }
      }
      index += hasCompanion ? 2 : 1
    }

    if unavailableDateCount > 0 {
      diagnostics.record("Could not read modification dates for \(unavailableDateCount) dirty paths in \(directory.url.path)")
    }

    guard directory.matchesCurrentPath else {
      diagnostics.record("Working tree changed during scan: \(directory.url.path)")
      return nil
    }
    return WorkingTreeState(
      isDirty: !records.isEmpty, latestModificationAt: modificationDates.max(), observations: observations,
      hasValidAncestry: hasValidAncestry, directories: Array(directories.values))
  }

  private func openWorkingTree(at path: String, workspaceDirectories: [OwnedDirectory], diagnostics: ScanDiagnostics) -> [OwnedDirectory]? {
    let resolvedPath = canonicalPath(path)
    guard let root = broadestWorkspace(containing: resolvedPath, directories: workspaceDirectories) else {
      diagnostics.record("Working tree changed or left selected workspaces: \(path)")
      return nil
    }
    do {
      workingTreeWillOpen?(URL(fileURLWithPath: resolvedPath))
      let ancestry = try root.descendantAncestry(to: resolvedPath)
      guard ancestry.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Working tree ancestry changed during scan: \(path)")
        return nil
      }
      return ancestry
    } catch {
      diagnostics.record("Could not inspect working tree \(path): \(error.localizedDescription)")
      return nil
    }
  }

  private func broadestWorkspace(containing path: String, directories: [OwnedDirectory]) -> OwnedDirectory? {
    directories.filter {
      let rootPath = macOSRootAlias($0.url.path)
      return path == rootPath || path.utf8.starts(with: (rootPath + "/").utf8)
    }.min { macOSRootAlias($0.url.path).utf8.count < macOSRootAlias($1.url.path).utf8.count }
  }

  func isInsideAnyWorkspace(_ path: String, workspaces: [String], aliases: [String: String] = [:]) -> Bool {
    pathIsInsideWorkspace(path, workspaces: workspaces, aliases: aliases)
  }

  private func worktreeAuthorization(_ path: String, workspaces: [String], aliases: [String: String], diagnostics: ScanDiagnostics)
    -> WorkspacePathAuthorization
  {
    let authorization = workspacePathAuthorization(path, workspaces: workspaces, aliases: aliases)
    if authorization == .unresolved {
      diagnostics.record("Could not inspect working tree \(path): its reported path could not be resolved inside a selected workspace.")
    }
    return authorization
  }

  private func canonicalPath(_ path: String) -> String { canonicalWorkspacePath(path) }

  private func git(
    _ arguments: [String], at directory: OwnedDirectory, diagnostics: ScanDiagnostics? = nil, expectedExitStatuses: Set<Int32> = []
  ) -> String? {
    do {
      try Task.checkCancellation()
      let result = try capture(GitDiscoveryQuery(directory: directory, arguments: arguments))
      guard result.status == 0 else {
        if !expectedExitStatuses.contains(result.status) {
          diagnostics?.record("Git \(arguments[0]) failed in \(directory.url.path) (exit \(result.status))")
        }
        return nil
      }
      guard let output = String(data: result.standardOutput, encoding: .utf8) else {
        diagnostics?.record("Git \(arguments[0]) returned unreadable output in \(directory.url.path)")
        return nil
      }
      return output
    } catch {
      diagnostics?.record("Git \(arguments[0]) failed in \(directory.url.path): \(error.localizedDescription)")
      return nil
    }
  }
}

struct GitDiscoveryQuery: Sendable {
  let directory: OwnedDirectory
  let arguments: [String]
}

private struct BranchRecord {
  let name: String
  let upstream: String?
  let timestamp: TimeInterval?
  let subject: String
}

// Paths retain the established normalization policy; opaque Git branch bytes do not use String's canonical equality.
private struct DiscoveryIdentity: Hashable {
  let repositoryPath: String
  let branch: Data
  let worktreePath: String?
  let isDetachedCheckout: Bool

  init(_ item: DiscoveredWork) {
    repositoryPath = item.repositoryPath
    branch = Data(item.branch.utf8)
    worktreePath = item.worktreePath
    isDetachedCheckout = item.isDetachedCheckout
  }
}

private struct WorktreeRecord {
  let path: String
  let head: String
  let branch: String?
  let isBare: Bool
}

private struct StagedRepository {
  let ancestors: [OwnedDirectory]
  let work: [StagedWork]
}

private struct StagedWork {
  let item: DiscoveredWork?
  let checkout: WorktreeProof?
  let metadata: DiscoveredWork?
  let dirtyObservations: [OwnedModificationObservation]
  let hasValidDirtyAncestry: Bool
  let dirtyDirectories: [OwnedDirectory]

  init(
    item: DiscoveredWork?, checkout: WorktreeProof?, metadata: DiscoveredWork?, dirtyObservations: [OwnedModificationObservation] = [],
    hasValidDirtyAncestry: Bool = true, dirtyDirectories: [OwnedDirectory] = []
  ) {
    self.item = item
    self.checkout = checkout
    self.metadata = metadata
    self.dirtyObservations = dirtyObservations
    self.hasValidDirtyAncestry = hasValidDirtyAncestry
    self.dirtyDirectories = dirtyDirectories
  }
}

private struct WorktreeProof {
  let directory: OwnedDirectory
  let ancestors: [OwnedDirectory]
  let administration: OwnedDirectory
  let repositoryAdministration: OwnedDirectory
  let record: WorktreeRecord

  var hasStableDirectories: Bool {
    ancestors.allSatisfy { $0.matchesCurrentPath } && administration.matchesCurrentPath && repositoryAdministration.matchesCurrentPath
  }
}

private struct WorkingTreeState {
  let isDirty: Bool
  let latestModificationAt: Date?
  let observations: [OwnedModificationObservation]
  let hasValidAncestry: Bool
  let directories: [OwnedDirectory]
}
