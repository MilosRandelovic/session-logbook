import Darwin
import Foundation

public struct GitDiscovery: Sendable {
  public let maximumDepth: Int
  /// How many repositories a scan reads at the same time.
  let concurrentRepositories: Int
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

  public init(runtime: LogbookRuntime, maximumDepth: Int = 4, concurrentRepositories: Int = 1) {
    self.maximumDepth = maximumDepth
    self.concurrentRepositories = concurrentRepositories
    self.now = runtime.now
    self.capture = { query in
      var environment = GitDiscoveryEnvironment.restricted(inherited: runtime.environment)
      // In a folder whose own .git is broken, Git would otherwise answer for a repository further up.
      environment["GIT_CEILING_DIRECTORIES"] = query.directory.url.deletingLastPathComponent().path
      let settings = try GitDiscoveryEnvironment.startingNothing + GitDiscoveryEnvironment.ignoreSetting(for: query, runtime: runtime)
      return try SubprocessCapture(runtime: runtime).run(
        executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", "."] + settings + query.arguments, timeout: 20,
        workingDirectoryDescriptor: query.directory.descriptor, environment: environment, afterLaunch: nil)
    }
  }

  /// As many repositories as a Mac with this many processors can read at once and still have half of them for everything else. Each one holds a
  /// thread while Git runs, and more than a few at a time no longer make a scan shorter.
  public static func concurrentRepositories(processorCount: Int) -> Int { min(max(processorCount / 2, 1), 8) }

  public func scan(in workspaces: [WorkspaceRoot]) async -> DiscoveryScan<DiscoveredWork> {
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
      let repositories = await concurrently(workspace.repositories, diagnostics: diagnostics) { path, diagnostics in
        visitListed(path, of: workspace, in: root, ancestors: ancestors, diagnostics: diagnostics) { repository in
          let inspected = inspect(
            repository: repository, listedPath: path, workspace: workspace, allWorkspacePaths: workspacePaths,
            workspaceAliases: workspaceAliases, workspaceDirectories: workspaceDirectories, evaluatedAt: evaluatedAt,
            diagnostics: diagnostics)
          guard repository.matchesCurrentPath else {
            diagnostics.record("Repository changed during scan: \(repository.url.path)", scope: .repository(path))
            return nil
          }
          return inspected
        }
      }.compactMap { $0 }
      let isProven = root.matchesCurrentPath && !Task.isCancelled
      if !isProven { diagnostics.record("Workspace changed during scan: \(workspace.path)") }
      // What was read may then be about others, but that they are listed is still true.
      stagedRepositories.append(contentsOf: isProven ? repositories : repositories.map(\.withoutWork))
    }

    var unproven: Set<Int> = []
    let verified = await concurrently(Array(stagedRepositories.enumerated()), diagnostics: diagnostics) {
      entry, diagnostics -> [StagedOutcome]? in
      let (index, repository) = entry
      diagnostics.scope = repository.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, repository.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Directory changed before scan publication: \(repository.ancestors.last?.url.path ?? "workspace")")
        return nil
      }
      return repository.work.map { work in
        // A hidden clean default still owns a checkout proof that subsequent queries can invalidate.
        let isProven = work.checkout.map { verifyWorktree($0, diagnostics: diagnostics) } ?? true
        let outcome = StagedOutcome(repository: index, work: work, ancestors: repository.ancestors)
        return isProven ? outcome : outcome.withoutCheckout
      }
    }
    for (index, outcomes) in verified.enumerated() where outcomes == nil { unproven.insert(index) }
    let candidates = verified.flatMap { $0 ?? [] }
    let confirmed = await concurrently(candidates, diagnostics: diagnostics) { candidate, diagnostics -> StagedOutcome? in
      diagnostics.scope = candidate.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, candidate.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        diagnostics.record("Directory changed before scan publication: \(candidate.ancestors.last?.url.path ?? "workspace")")
        return nil
      }
      if let proof = candidate.work.checkout, (!verifyWorktree(proof, diagnostics: diagnostics) || !proof.hasStableDirectories) {
        diagnostics.record("Working tree changed before scan publication: \(proof.directory.url.path)")
        return candidate.withoutCheckout
      }
      return candidate
    }
    for (candidate, outcome) in zip(candidates, confirmed) where outcome == nil { unproven.insert(candidate.repository) }
    let outcomes = confirmed.compactMap { $0 }

    // No Git queries occur after this point: later verification cannot invalidate already published siblings.
    var checkouts: [Int: [String: CheckoutStatus]] = [:]
    for outcome in outcomes {
      diagnostics.scope = outcome.ancestors.last.map { .repository($0.url.path) } ?? .general
      guard !Task.isCancelled, outcome.ancestors.allSatisfy({ $0.matchesCurrentPath }) else {
        unproven.insert(outcome.repository)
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
      // The change count is Git’s own for this folder, so it needs the proof of the folder but not the proof of each changed file’s date.
      let isProven = outcome.work.checkout?.hasStableDirectories ?? true
      if let status = isProven ? outcome.status : outcome.status?.withoutChanges {
        checkouts[outcome.repository, default: [:]][status.path] = status
      }
    }

    let items = discovered.values.sorted(by: Self.isOrderedBefore)
    let repositories = stagedRepositories.enumerated().map { index, repository in
      repository.status(checkouts: unproven.contains(index) ? nil : checkouts[index] ?? [:])
    }
    return DiscoveryScan(items: items, repositories: repositories, issues: diagnostics.issues)
  }

  /// What `body` makes of each element, a few at a time, because a scan spends nearly all of its time waiting for Git. The results and the
  /// diagnostics keep the order of the elements, whichever finished first. Each element reports to diagnostics of its own, which start without a
  /// place, so `body` says where its messages belong.
  private func concurrently<Element: Sendable, Result: Sendable>(
    _ elements: [Element], diagnostics: ScanDiagnostics,
    _ body: @escaping @Sendable (_ element: Element, _ diagnostics: ScanDiagnostics) -> Result
  ) async -> [Result] {
    let finished = await withTaskGroup(of: (index: Int, result: Result, issues: [ScanDiagnostic]).self) { group in
      var waiting = elements.enumerated().makeIterator()
      var finished: [(index: Int, result: Result, issues: [ScanDiagnostic])] = []
      func startNext(in group: inout TaskGroup<(index: Int, result: Result, issues: [ScanDiagnostic])>) {
        guard let (index, element) = waiting.next() else { return }
        group.addTask {
          let own = ScanDiagnostics()
          return (index, body(element, own), own.issues)
        }
      }
      for _ in 0..<concurrentRepositories { startNext(in: &group) }
      while let next = await group.next() {
        finished.append(next)
        startNext(in: &group)
      }
      return finished.sorted { $0.index < $1.index }
    }
    diagnostics.issues += finished.flatMap(\.issues)
    return finished.map(\.result)
  }

  static func isOrderedBefore(_ left: DiscoveredWork, _ right: DiscoveredWork) -> Bool {
    let repositoryOrder = left.repositoryName.localizedStandardCompare(right.repositoryName)
    if repositoryOrder != .orderedSame { return repositoryOrder == .orderedAscending }
    let branchOrder = left.branch.localizedStandardCompare(right.branch)
    if branchOrder != .orderedSame { return branchOrder == .orderedAscending }
    return left.id < right.id
  }

  /// The repositories a walk below a folder finds, for offering them when the user adds a workspace or repositories to one. The walk goes
  /// `maximumDepth` folders deep and doesn’t enter hidden folders, links, packages, folders with an ignored name such as `build`, or a repository
  /// it found. What can’t be read is left out.
  public func repositories(below folder: URL) throws -> [String] {
    let root = try OwnedDirectory.open(path: folder.resolvingSymlinksInPath().path)
    let found = repositories(in: root, named: [])
    try Task.checkCancellation()
    return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private func repositories(in directory: OwnedDirectory, named path: [String]) -> [String] {
    guard !Task.isCancelled else { return [] }
    // The chosen folder itself isn’t offered, because the configuration names a repository by its path below the workspace’s root.
    if !path.isEmpty, let marker = try? directory.information(named: ".git") {
      return marker.st_mode & S_IFMT == S_IFLNK ? [] : [path.joined(separator: "/")]
    }
    guard path.count < maximumDepth, let names = try? enumerateDirectory?(directory) ?? directory.entries() else { return [] }
    let ignoredNames: Set<String> = ["node_modules", "DerivedData", ".build", "build", "dist", "Pods", "vendor"]
    let found = names.flatMap { name -> [String] in
      guard !Task.isCancelled, !ignoredNames.contains(name) else { return [] }
      let entry = directory.url.appendingPathComponent(name)
      entryWillInspect?(entry)
      guard let information = try? directory.information(named: name), isScanDirectory(name: name, information: information) else {
        return []
      }
      childClassified?(entry)
      guard let child = try? directory.child(named: name), (try? child.isPackageOrBundle(operations: finderMetadata)) == false else {
        return []
      }
      return repositories(in: child, named: path + [name])
    }
    return directory.matchesCurrentPath ? found : []
  }

  /// Nil when the scan was cancelled before it came to the repository.
  private func visitListed(
    _ path: String, of workspace: WorkspaceRoot, in root: OwnedDirectory, ancestors: [OwnedDirectory], diagnostics: ScanDiagnostics,
    body: (_ repository: OwnedDirectory) -> InspectedRepository?
  ) -> StagedRepository? {
    let unreadable = StagedRepository(workspaceID: workspace.id, path: path, condition: .unreadable)
    guard !Task.isCancelled else { return nil }
    // A listed repository that isn’t on this Mac has no local work, so its absence leaves nothing out of the scan.
    // Anything else that keeps it from being opened does, and is reported below.
    var information = stat()
    if lstat(path, &information) != 0, errno == ENOENT || errno == ENOTDIR {
      return StagedRepository(workspaceID: workspace.id, path: path, condition: .absent)
    }
    do {
      let ancestry = try root.descendantAncestry(to: path)
      guard let repository = ancestry.last else { return unreadable }
      directoryOpened?(repository.url)
      guard let marker = try (markerInformation?(repository) ?? repository.information(named: ".git")) else {
        diagnostics.record("\(path) is listed in the configuration but isn’t a Git repository.", scope: .repository(path))
        return unreadable
      }
      guard marker.st_mode & S_IFMT != S_IFLNK else {
        diagnostics.record("Skipped symlinked Git marker in \(repository.url.path)", scope: .repository(path))
        return unreadable
      }
      guard let inspected = body(repository) else { return unreadable }
      return StagedRepository(workspaceID: workspace.id, path: path, ancestors: ancestors + ancestry, inspected: inspected)
    } catch {
      diagnostics.record("Could not open repository \(path): \(error.localizedDescription)", scope: .repository(path))
      return unreadable
    }
  }

  private func inspect(
    repository: OwnedDirectory, listedPath: String, workspace: WorkspaceRoot, allWorkspacePaths: [String],
    workspaceAliases: [String: String], workspaceDirectories: [OwnedDirectory], evaluatedAt: Date, diagnostics: ScanDiagnostics
  ) -> InspectedRepository? {
    let previousScope = diagnostics.scope
    diagnostics.scope = .repository(repository.url.path)
    defer { diagnostics.scope = previousScope }
    guard
      git(["rev-parse", "--is-inside-work-tree"], at: repository, diagnostics: diagnostics)?.trimmingCharacters(in: .whitespacesAndNewlines)
        == "true"
    else { return nil }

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
    let branches = readBranches(at: repository, diagnostics: diagnostics)
    let branchNames = Set(branches.map { Data($0.name.utf8) })
    let defaultReference = discoverDefaultBranch(at: repository, branchNames: branchNames, diagnostics: diagnostics)
    let defaultBranch = defaultReference?.name
    // A clone of another branch knows the remote’s default branch without having one of its own.
    let localDefault = defaultReference.flatMap { branchNames.contains(Data($0.name.utf8)) ? $0.localReference : nil }
    let mergedBranches = discoverMergedBranches(at: repository, into: localDefault, diagnostics: diagnostics)
    let repositoryAdministration = openCommonDirectory(at: repository, diagnostics: diagnostics)
    // Until the default branch is pulled, a merge on the remote shows only there, so a branch counts as merged into either.
    let hasOtherBranch = branches.contains { Data($0.name.utf8) != defaultBranch.map { Data($0.utf8) } }
    let mergedOnRemote =
      hasOtherBranch ? discoverMergedBranches(at: repository, into: defaultReference?.remoteReference, diagnostics: diagnostics) : []
    let integratedBranches = mergedBranches.union(mergedOnRemote)
    let statusReader = CheckoutStatusReader(
      listedPath: listedPath, defaultBranch: defaultReference, integratedBranches: integratedBranches, canonicalPath: canonicalPath,
      git: { git($0, at: repository, diagnostics: diagnostics) })
    var results: [StagedWork] = []

    for branch in branches {
      guard !Task.isCancelled else { return nil }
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
        let status = worktree.flatMap { worktree in
          authorization.map {
            statusReader.status(
              of: worktree, authorization: $0, branch: branch, changes: workingTreeState?.changes,
              latestChange: workingTreeState?.latestChange)
          }
        }
        let metadata = DiscoveredWork(
          workspaceID: workspace.id, repositoryPath: repositoryPath, repositoryName: repositoryName, branch: branch.name,
          upstream: branch.upstream, lastCommitSubject: branch.subject,
          lastCommitAt: branch.timestamp.map(Date.init(timeIntervalSince1970:)))

        if inventory != nil && isDefault
          && (worktree == nil || (isOutside && authorization != .unresolved) || workingTreeState?.isDirty == false)
        {
          if worktree != nil { results.append(StagedWork(item: nil, checkout: checkout, metadata: metadata, status: status)) }
          continue
        }
        if inventory != nil && worktree == nil && integratedBranches.contains(Data(branch.name.utf8)) { continue }

        results.append(
          StagedWork(
            item: DiscoveredWork(
              workspaceID: workspace.id, repositoryPath: repositoryPath, repositoryName: repositoryName, branch: branch.name,
              worktreePath: isOutside ? worktree?.path : checkout.map { macOSRootAlias($0.directory.url.path) }, upstream: branch.upstream,
              lastCommitSubject: branch.subject, lastCommitAt: branch.timestamp.map(Date.init(timeIntervalSince1970:)),
              workingTreeActivityAt: workingTreeState?.latestChange?.modifiedAt, isDirty: isDirty, isOutsideWorkspace: isOutside),
            checkout: checkout, metadata: metadata, status: status, dirtyObservations: workingTreeState?.observations ?? [],
            hasValidDirtyAncestry: workingTreeState?.hasValidAncestry ?? true, dirtyDirectories: workingTreeState?.directories ?? []))
      }
    }

    // A branch without commits has no reference yet, so the loop above doesn’t reach the checkout that has it.
    for worktree in worktrees where worktree.branch.map({ !branchNames.contains(Data($0.utf8)) }) == true {
      let authorization = worktreeAuthorization(
        worktree.path, workspaces: allWorkspacePaths, aliases: workspaceAliases, diagnostics: diagnostics)
      results.append(
        StagedWork(
          item: nil, checkout: nil, metadata: nil,
          status: statusReader.status(of: worktree, authorization: authorization, branch: nil, changes: nil)))
    }

    for worktree in worktrees where worktree.branch == nil && !worktree.isBare {
      guard !Task.isCancelled else { return nil }
      detachedWorktreeWillInspect?(worktree.path)
      let authorization = worktreeAuthorization(
        worktree.path, workspaces: allWorkspacePaths, aliases: workspaceAliases, diagnostics: diagnostics)
      let isOutside = authorization != .inside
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
            workingTreeActivityAt: workingTreeState?.latestChange?.modifiedAt, isDirty: workingTreeState?.isDirty ?? false,
            isOutsideWorkspace: isOutside, isDetachedCheckout: true), checkout: checkout, metadata: nil,
          status: statusReader.status(
            of: worktree, authorization: authorization, branch: nil, changes: workingTreeState?.changes,
            latestChange: workingTreeState?.latestChange), dirtyObservations: workingTreeState?.observations ?? [],
          hasValidDirtyAncestry: workingTreeState?.hasValidAncestry ?? true, dirtyDirectories: workingTreeState?.directories ?? []))
    }
    let remotes = gitData(RemoteAddress.listingArguments, at: repository, diagnostics: diagnostics).map(RemoteAddress.remotes)
    let main = remotes.flatMap { RemoteAddress.main(of: $0.map(\.name)) }
    return InspectedRepository(
      isComplete: inventory != nil, defaultBranch: defaultBranch, remotes: remotes?.map(\.name),
      remoteAddress: remotes?.first { $0.name == main }?.address, work: results)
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

  private func discoverDefaultBranch(at repositoryURL: OwnedDirectory, branchNames: Set<Data>, diagnostics: ScanDiagnostics)
    -> DefaultBranch?
  {
    let namespace = "refs/remotes/origin/"
    var goneName: String?
    if let output = git(
      ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: repositoryURL, diagnostics: diagnostics, expectedExitStatuses: [1]),
      !GitOutput.line(from: output).isEmpty
    {
      let remote = GitOutput.line(from: output)
      if let name = GitOutput.referenceName(remote, under: namespace) {
        let query = ["show-ref", "--verify", "--quiet", remote]
        if git(query, at: repositoryURL, diagnostics: diagnostics, expectedExitStatuses: [1]) != nil {
          return DefaultBranch(name: name, isOnRemote: true)
        }
        goneName = name
      } else {
        diagnostics.record("Default branch reference has an unexpected namespace in \(repositoryURL.url.path)")
      }
    }
    // After the remote renames its default branch, `origin/HEAD` keeps naming the old one here, and a local branch of that name can be left.
    // So what the remote has comes before what is only here.
    let usual = ["main", "master", "develop", "development"]
    let listed = git(["for-each-ref", "--format=%(refname)"] + usual.map { namespace + $0 }, at: repositoryURL, diagnostics: diagnostics)
    let onRemote = Set((listed ?? "").split(separator: "\n").compactMap { GitOutput.referenceName(String($0), under: namespace) })
    if let name = usual.first(where: onRemote.contains) { return DefaultBranch(name: name, isOnRemote: true) }
    return ([goneName].compactMap { $0 } + usual).first { branchNames.contains(Data($0.utf8)) }.map {
      DefaultBranch(name: $0, isOnRemote: false)
    }
  }

  private func discoverMergedBranches(at repositoryURL: OwnedDirectory, into reference: String?, diagnostics: ScanDiagnostics) -> Set<Data>
  {
    guard let reference,
      let output = git(["branch", "--merged", reference, "--format=%(refname)"], at: repositoryURL, diagnostics: diagnostics)
    else { return [] }
    return Set(output.split(separator: "\n").compactMap { GitOutput.referenceName(String($0), under: "refs/heads/") }.map { Data($0.utf8) })
  }

  private func readBranches(at repository: OwnedDirectory, diagnostics: ScanDiagnostics) -> [BranchRecord] {
    let format = "--format=%(refname)%09%(upstream)%09%(upstream:track,nobracket)%09%(committerdate:unix)%09%(subject)"
    guard let output = gitData(["for-each-ref", format, "refs/heads"], at: repository, diagnostics: diagnostics) else { return [] }
    let lines = output.split(separator: 0x0A).map { $0.split(separator: 0x09, maxSplits: 4, omittingEmptySubsequences: false) }
    // A subject can be in any encoding, and then is shown as far as it can be read. A name has to be exact.
    guard lines.allSatisfy({ $0.prefix(2).allSatisfy { String(data: $0, encoding: .utf8) != nil } }) else {
      diagnostics.record("Git for-each-ref returned unreadable output in \(repository.url.path)")
      return []
    }
    return lines.compactMap { line in
      let values = line.map { String(decoding: $0, as: UTF8.self) }
      guard let reference = values.first, let name = GitOutput.referenceName(reference, under: "refs/heads/") else { return nil }
      return BranchRecord(
        name: name, following: values.count > 1 ? values[1] : "", tracking: values.count > 2 ? values[2] : "",
        timestamp: values.count > 3 ? TimeInterval(values[3]) : nil,
        subject: values.count > 4 && !values[4].isEmpty ? values[4] : "Discovered local branch")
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
    guard let output = git(RepositoryContentsParser.statusArguments, at: directory, diagnostics: diagnostics) else { return nil }
    var records = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    if records.last == "" { records.removeLast() }
    var latestChange: CheckoutStatus.LatestChange?
    var observations: [OwnedModificationObservation] = []
    var directories: [Data: OwnedDirectory] = [:]
    var hasValidAncestry = true
    var unavailableDateCount = 0
    var changeCount = 0
    var conflictCount = 0
    var changedPaths: Set<Data> = []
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
        changeCount += 1
        unavailableDateCount += 1
        index += 1
        continue
      }
      if ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(status) { conflictCount += 1 }
      let path = String(decoding: bytes.dropFirst(3), as: UTF8.self)
      // A file that Git was told to forget and that is still there has two records. It is one change, as `RepositoryReader.changes` has it.
      if changedPaths.insert(Data(path.utf8)).inserted { changeCount += 1 }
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
            if latestChange.map({ $0.modifiedAt < date }) ?? true { latestChange = .init(path: path, modifiedAt: date) }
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
      changes: CheckoutStatus.Changes(count: changeCount, conflictCount: conflictCount), latestChange: latestChange,
      observations: observations, hasValidAncestry: hasValidAncestry, directories: Array(directories.values))
  }

  private func openWorkingTree(at path: String, workspaceDirectories: [OwnedDirectory], diagnostics: ScanDiagnostics) -> [OwnedDirectory]? {
    let resolvedPath = canonicalPath(path)
    guard let root = broadestWorkspace(containing: resolvedPath, directories: workspaceDirectories) else {
      diagnostics.record("Working tree changed or left the configured workspaces: \(path)")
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
      diagnostics.record("Could not inspect working tree \(path): its reported path could not be resolved inside a configured workspace.")
    }
    return authorization
  }

  private func canonicalPath(_ path: String) -> String { canonicalWorkspacePath(path) }

  private func git(
    _ arguments: [String], at directory: OwnedDirectory, diagnostics: ScanDiagnostics? = nil, expectedExitStatuses: Set<Int32> = []
  ) -> String? {
    guard let data = gitData(arguments, at: directory, diagnostics: diagnostics, expectedExitStatuses: expectedExitStatuses) else {
      return nil
    }
    guard let output = String(data: data, encoding: .utf8) else {
      diagnostics?.record("Git \(arguments[0]) returned unreadable output in \(directory.url.path)")
      return nil
    }
    return output
  }

  private func gitData(
    _ arguments: [String], at directory: OwnedDirectory, diagnostics: ScanDiagnostics?, expectedExitStatuses: Set<Int32> = []
  ) -> Data? {
    do {
      try Task.checkCancellation()
      let result = try capture(GitDiscoveryQuery(directory: directory, arguments: arguments))
      guard result.status == 0 else {
        if !expectedExitStatuses.contains(result.status) {
          diagnostics?.record("Git \(arguments[0]) failed in \(directory.url.path) (exit \(result.status))")
        }
        return nil
      }
      return result.standardOutput
    } catch {
      diagnostics?.record("Git \(arguments[0]) failed in \(directory.url.path): \(error.localizedDescription)")
      return nil
    }
  }
}

struct GitDiscoveryQuery: Sendable {
  let directory: OwnedDirectory
  let arguments: [String]
  /// Where Git keeps what it has to store for the answer, in place of the repository.
  var storage: ObjectStorage?
}

struct ObjectStorage: Sendable {
  let folder: URL
  /// The objects of the repository.
  let existing: String

  var environment: [String: String] {
    // Git takes several folders here, with a colon between them, unless the path is in quotes.
    let quoted = existing.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
    return ["GIT_OBJECT_DIRECTORY": folder.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": "\"\(quoted)\""]
  }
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

private struct InspectedRepository: Sendable {
  /// False when Git’s list of worktrees couldn’t be read, so which checkouts there are is unknown.
  let isComplete: Bool
  let defaultBranch: String?
  let remotes: [String]?
  let remoteAddress: String?
  let work: [StagedWork]
}

private struct StagedRepository: Sendable {
  let workspaceID: String
  let path: String
  let ancestors: [OwnedDirectory]
  let condition: RepositoryStatus.Condition
  let inspected: InspectedRepository?

  var work: [StagedWork] { inspected?.work ?? [] }

  init(workspaceID: String, path: String, condition: RepositoryStatus.Condition) {
    self.workspaceID = workspaceID
    self.path = path
    self.ancestors = []
    self.condition = condition
    self.inspected = nil
  }

  init(workspaceID: String, path: String, ancestors: [OwnedDirectory], inspected: InspectedRepository) {
    self.workspaceID = workspaceID
    self.path = path
    self.ancestors = ancestors
    self.condition = inspected.isComplete ? .read : .unreadable
    self.inspected = inspected
  }

  var withoutWork: Self { Self(workspaceID: workspaceID, path: path, condition: .unreadable) }

  /// Nil checkouts mean that the repository moved or was replaced during the scan, so what was read may be about another one.
  func status(checkouts: [String: CheckoutStatus]?) -> RepositoryStatus {
    guard let inspected, let checkouts else {
      return RepositoryStatus(workspaceID: workspaceID, path: path, condition: inspected == nil ? condition : .unreadable)
    }
    return RepositoryStatus(
      workspaceID: workspaceID, path: path, condition: condition, defaultBranch: inspected.defaultBranch, remotes: inspected.remotes,
      remoteAddress: inspected.remoteAddress,
      checkouts: checkouts.values.sorted { ($0.path == path ? 0 : 1, $0.path) < ($1.path == path ? 0 : 1, $1.path) })
  }
}

private struct StagedOutcome: Sendable {
  /// The index of the staged repository it belongs to.
  let repository: Int
  let work: StagedWork
  let item: DiscoveredWork?
  let status: CheckoutStatus?
  let ancestors: [OwnedDirectory]

  init(repository: Int, work: StagedWork, ancestors: [OwnedDirectory]) {
    self.init(repository: repository, work: work, item: work.item, status: work.status, ancestors: ancestors)
  }

  private init(repository: Int, work: StagedWork, item: DiscoveredWork?, status: CheckoutStatus?, ancestors: [OwnedDirectory]) {
    self.repository = repository
    self.work = work
    self.item = item
    self.status = status
    self.ancestors = ancestors
  }

  /// What is left once the checkout can’t be proven: what Git says about its branch, without anything read from the folder.
  var withoutCheckout: Self {
    Self(repository: repository, work: work, item: work.metadata, status: work.status?.withoutChanges, ancestors: ancestors)
  }
}

private struct StagedWork: Sendable {
  let item: DiscoveredWork?
  let checkout: WorktreeProof?
  let metadata: DiscoveredWork?
  let status: CheckoutStatus?
  let dirtyObservations: [OwnedModificationObservation]
  let hasValidDirtyAncestry: Bool
  let dirtyDirectories: [OwnedDirectory]

  init(
    item: DiscoveredWork?, checkout: WorktreeProof?, metadata: DiscoveredWork?, status: CheckoutStatus?,
    dirtyObservations: [OwnedModificationObservation] = [], hasValidDirtyAncestry: Bool = true, dirtyDirectories: [OwnedDirectory] = []
  ) {
    self.item = item
    self.checkout = checkout
    self.metadata = metadata
    self.status = status
    self.dirtyObservations = dirtyObservations
    self.hasValidDirtyAncestry = hasValidDirtyAncestry
    self.dirtyDirectories = dirtyDirectories
  }
}

private struct WorktreeProof: Sendable {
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
  let changes: CheckoutStatus.Changes
  let latestChange: CheckoutStatus.LatestChange?
  let observations: [OwnedModificationObservation]
  let hasValidAncestry: Bool
  let directories: [OwnedDirectory]

  var isDirty: Bool { changes.count > 0 }
}
