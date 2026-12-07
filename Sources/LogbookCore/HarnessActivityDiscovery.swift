import Darwin
import Foundation

public struct DetectedHarnessActivity: Identifiable, Codable, Hashable, Sendable {
  public var id: String { "\(harness):\(sessionID)" }
  public let sessionID: String
  public let harness: String
  public let workingDirectory: String
  public let branch: String?
  public let activityAt: Date
  public let sessionTitle: String?
  public let verifiedCheckout: GitCheckout?

  public init(
    sessionID: String, harness: String, workingDirectory: String, branch: String? = nil, activityAt: Date,
    verifiedCheckout: GitCheckout? = nil, sessionTitle: String? = nil
  ) {
    self.sessionID = sessionID
    self.harness = harness
    self.workingDirectory = workingDirectory
    self.branch = branch
    self.activityAt = activityAt
    self.sessionTitle = sessionTitle
    self.verifiedCheckout = verifiedCheckout
  }
}

public struct HarnessActivityDiscovery: Sendable {
  public let codexSessionsURL: URL
  public let claudeProjectsURL: URL
  public let grokSessionsURL: URL?
  var modificationDate: (@Sendable (_ file: URL) throws -> Date?)?
  var directoryOpened: (@Sendable (_ directory: URL) -> Void)?
  var childClassified: (@Sendable (_ child: URL) -> Void)?
  var entryWillInspect: (@Sendable (_ entry: URL) -> Void)?
  var workspaceWillOpen: (@Sendable (_ workspace: URL) -> Void)?
  var storeWillOpen: (@Sendable (_ store: URL) -> Void)?
  var sessionFileOpened: (@Sendable (_ file: URL) -> Void)?
  var enumerateDirectory: (@Sendable (_ directory: OwnedDirectory) throws -> [String])?
  var finderMetadata = FinderMetadataOperations()
  private let runtime: LogbookRuntime
  var checkoutDiscovery: GitCheckoutDiscovery
  var activityCheckout: (@Sendable (_ path: String, _ root: String, _ budget: ObservationBudget) throws -> GitCheckout?)?

  private struct CheckoutLocation: Hashable {
    let workingDirectory: String
    let workspaceRoot: String
  }

  private struct TranscriptIdentity: Hashable {
    let harness: String
    let sessionID: Data

    init(_ activity: DetectedHarnessActivity) {
      harness = activity.harness
      sessionID = Data(activity.sessionID.utf8)
    }
  }

  private enum CheckoutLookup {
    case verified(GitCheckout)
    case unavailable(String)
  }

  public init(runtime: LogbookRuntime, codexSessionsURL: URL, claudeProjectsURL: URL, grokSessionsURL: URL? = nil) {
    self.runtime = runtime
    self.checkoutDiscovery = GitCheckoutDiscovery(runtime: runtime)
    self.codexSessionsURL = codexSessionsURL
    self.claudeProjectsURL = claudeProjectsURL
    self.grokSessionsURL = grokSessionsURL
  }

  public func discover(in workspaces: [WorkspaceRoot], since: Date) -> [DetectedHarnessActivity] {
    scan(in: workspaces, since: since).items
  }

  public func scan(in workspaces: [WorkspaceRoot], since: Date) -> DiscoveryScan<DetectedHarnessActivity> {
    let diagnostics = ScanDiagnostics(kind: .activity)
    var roots: [OwnedDirectory] = []
    let workspacePaths = workspaces.flatMap { workspace in
      guard workspace.hasStablePath else {
        diagnostics.record("Workspace is unavailable or redirected: \(workspace.path)", scope: .workspace(workspace.path))
        return [WorkspacePathGrant]()
      }
      workspaceWillOpen?(URL(fileURLWithPath: workspace.path))
      do {
        roots.append(try OwnedDirectory.open(path: workspace.path))
        return ([workspace.path] + workspace.aliases).compactMap { rawPath -> WorkspacePathGrant? in
          guard rawPath.utf8.first == 0x2F, !rawPath.utf8.contains(0) else { return nil }
          return WorkspacePathGrant(lexicalPath: lexicalPath(rawPath), canonicalRoot: workspace.path)
        }
      } catch {
        diagnostics.record(
          "Could not open workspace for harness scan \(workspace.path): \(error.localizedDescription)", scope: .workspace(workspace.path))
        return [WorkspacePathGrant]()
      }
    }
    guard !workspacePaths.isEmpty else { return DiscoveryScan(items: [], issues: diagnostics.issues) }
    var checkouts: [CheckoutLocation: CheckoutLookup] = [:]
    let codex = scanStore(
      in: codexSessionsURL, since: since, harness: "codex", workspacePaths: workspacePaths, checkouts: &checkouts, diagnostics: diagnostics)
    let claude = scanStore(
      in: claudeProjectsURL, since: since, harness: "claude-code", workspacePaths: workspacePaths, checkouts: &checkouts,
      diagnostics: diagnostics)
    let grok =
      grokSessionsURL.map {
        scanStore(in: $0, since: since, harness: "grok", workspacePaths: workspacePaths, checkouts: &checkouts, diagnostics: diagnostics)
      } ?? []
    guard roots.allSatisfy(\.matchesCurrentPath), !Task.isCancelled else {
      diagnostics.record("Workspace changed during harness scan")
      return DiscoveryScan(items: [], issues: diagnostics.issues)
    }

    let items = Dictionary(grouping: codex + claude + grok, by: TranscriptIdentity.init).compactMap { _, activities in
      activities.max { $0.activityAt < $1.activityAt }
    }.sorted { $0.activityAt > $1.activityAt }
    return DiscoveryScan(items: items, issues: diagnostics.issues)
  }

  private func scanStore(
    in rootURL: URL, since: Date, harness: String, workspacePaths: [WorkspacePathGrant],
    checkouts: inout [CheckoutLocation: CheckoutLookup], diagnostics: ScanDiagnostics
  ) -> [DetectedHarnessActivity] {
    let previousScope = diagnostics.scope
    diagnostics.scope = .harnessStore(rootURL.path)
    defer { diagnostics.scope = previousScope }
    var information = stat()
    let storeExisted = lstat(rootURL.path, &information) == 0
    if storeExisted,
      information.st_mode & S_IFMT == S_IFLNK || macOSRootAlias(lexicalPath(rootURL.path)) != macOSRootAlias(canonicalPath(rootURL.path))
    {
      diagnostics.record("Refusing redirected harness session store at \(rootURL.path)")
      return []
    }
    do {
      storeWillOpen?(rootURL)
      let root = try OwnedDirectory.open(path: rootURL.path)
      let activities = scanDirectory(
        root, since: since, harness: harness, workspacePaths: workspacePaths, checkouts: &checkouts, diagnostics: diagnostics)
      guard root.matchesCurrentPath, !Task.isCancelled else {
        diagnostics.record("Harness session store changed during scan at \(rootURL.path)")
        return []
      }
      return activities
    } catch let error as NSError where !storeExisted && error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return [] } catch
    {
      diagnostics.record("Could not inspect or refusing redirected harness sessions at \(rootURL.path): \(error.localizedDescription)")
      return []
    }
  }

  private func scanDirectory(
    _ directory: OwnedDirectory, since: Date, harness: String, workspacePaths: [WorkspacePathGrant],
    checkouts: inout [CheckoutLocation: CheckoutLookup], diagnostics: ScanDiagnostics, depth: Int = 0
  ) -> [DetectedHarnessActivity] {
    guard !Task.isCancelled else { return [] }
    directoryOpened?(directory.url)
    var activities: [DetectedHarnessActivity] = []
    do {
      for name in try (enumerateDirectory?(directory) ?? directory.entries()) {
        try Task.checkCancellation()
        guard name.utf8.first != 0x2E else { continue }
        let entry = directory.url.appendingPathComponent(name)
        entryWillInspect?(entry)
        let information: stat
        do {
          guard let inspected = try directory.information(named: name) else {
            diagnostics.record("Entry changed during harness scan: \(entry.path)")
            continue
          }
          information = inspected
        } catch {
          diagnostics.record("Could not inspect harness entry \(entry.path): \(error.localizedDescription)")
          continue
        }
        guard information.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
        if isScanDirectory(name: name, information: information) {
          guard name != "subagents" else { continue }
          if harness == "grok", depth >= 2 { continue }
          childClassified?(directory.url.appendingPathComponent(name))
          do {
            let child = try directory.child(named: name)
            guard !(try child.isPackageOrBundle(operations: finderMetadata)) else { continue }
            let detected = scanDirectory(
              child, since: since, harness: harness, workspacePaths: workspacePaths, checkouts: &checkouts, diagnostics: diagnostics,
              depth: depth + 1)
            if child.matchesCurrentPath {
              activities.append(contentsOf: detected)
            } else {
              diagnostics.record("Harness session directory changed during scan: \(child.url.path)")
            }
          } catch { diagnostics.record("Could not inspect harness sessions at \(name): \(error.localizedDescription)") }
          continue
        }
        guard information.st_mode & S_IFMT == S_IFREG else { continue }
        if harness == "grok" {
          guard depth == 2, name == "summary.json" else { continue }
        } else {
          guard URL(fileURLWithPath: name).pathExtension == "jsonl" else { continue }
        }
        let file = directory.url.appendingPathComponent(name)
        do {
          let handle = try directory.openRegularFile(named: name)
          defer { try? handle.close() }
          sessionFileOpened?(file)
          guard let date = try sessionDate(file: file, handle: handle) else {
            diagnostics.record("Missing harness session date for \(name)")
            continue
          }
          guard date >= since else { continue }
          if let detected = activity(
            from: file, handle: handle, harness: harness, since: since, workspacePaths: workspacePaths, checkouts: &checkouts,
            diagnostics: diagnostics)
          {
            activities.append(detected)
          }
        } catch { diagnostics.record("Could not read harness session date for \(name): \(error.localizedDescription)") }
      }
    } catch { diagnostics.record("Could not enumerate harness sessions at \(directory.url.path): \(error.localizedDescription)") }
    return activities
  }

  private func sessionDate(file: URL, handle: FileHandle) throws -> Date? {
    if let modificationDate { return try modificationDate(file) }
    var information = stat()
    guard fstat(handle.fileDescriptor, &information) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    return OwnedDirectory.modificationDate(information)
  }

  private func activity(
    from file: URL, handle: FileHandle, harness: String, since: Date, workspacePaths: [WorkspacePathGrant],
    checkouts: inout [CheckoutLocation: CheckoutLookup], diagnostics: ScanDiagnostics
  ) -> DetectedHarnessActivity? {
    guard !Task.isCancelled, let metadata = sessionMetadata(in: file, handle: handle, harness: harness, diagnostics: diagnostics) else {
      return nil
    }
    guard metadata.workingDirectory.utf8.first == 0x2F else {
      diagnostics.record("Unusable harness session working directory in \(file.lastPathComponent)")
      return nil
    }
    let previousScope = diagnostics.scope
    diagnostics.scope = .repository(metadata.workingDirectory)
    defer { diagnostics.scope = previousScope }
    let authorization = workspacePathResolution(metadata.workingDirectory, grants: workspacePaths)
    if case .metadataOnly(let path, .unresolved) = authorization {
      diagnostics.record("Could not resolve working directory \(path) for harness session \(file.lastPathComponent)")
    }
    guard case .authorized(let workingDirectory, let workspaceRoot) = authorization else { return nil }
    let activityAt: Date?
    do { activityAt = try metadata.activityAt ?? sessionDate(file: file, handle: handle) } catch {
      diagnostics.record("Could not read harness session date for \(file.lastPathComponent): \(error.localizedDescription)")
      return nil
    }
    guard let activityAt else {
      diagnostics.record("Missing harness session date for \(file.lastPathComponent)")
      return nil
    }
    guard activityAt >= since else { return nil }
    let location = CheckoutLocation(workingDirectory: workingDirectory, workspaceRoot: workspaceRoot)
    let lookup: CheckoutLookup
    if let cached = checkouts[location], !needsNewerProof(cached, for: activityAt) {
      lookup = cached
    } else {
      do {
        let checkout =
          try activityCheckout?(
            workingDirectory, workspaceRoot, ObservationBudget(timeSource: runtime.monotonicNow, busyWait: runtime.wait))
          ?? checkoutDiscovery.activityCheckout(
            at: workingDirectory, inside: workspaceRoot, budget: ObservationBudget(timeSource: runtime.monotonicNow, busyWait: runtime.wait)
          )
        if let checkout { lookup = .verified(checkout) } else { lookup = .unavailable("No verifiable Git checkout") }
      } catch { lookup = .unavailable("Could not verify Git checkout: \(error.localizedDescription)") }
      checkouts[location] = lookup
    }
    guard case .verified(let checkout) = lookup else {
      if case .unavailable(let message) = lookup { diagnostics.record("\(message) for harness session \(file.lastPathComponent)") }
      return nil
    }
    guard let headChangedAt = checkout.headChangedAt, let verifiedAt = checkout.verifiedAt, activityAt >= headChangedAt,
      activityAt <= verifiedAt
    else { return nil }
    return DetectedHarnessActivity(
      sessionID: metadata.sessionID, harness: harness, workingDirectory: workingDirectory, branch: metadata.branch, activityAt: activityAt,
      verifiedCheckout: checkout,
      sessionTitle: harness == "claude-code" ? claudeTitle(in: handle, sessionID: metadata.sessionID) : metadata.title)
  }

  private func claudeTitle(in file: FileHandle, sessionID: String) -> String? {
    let limit = 64 * 1024
    guard let end = try? file.seekToEnd() else { return nil }
    let offset = end > UInt64(limit) ? end - UInt64(limit) : 0
    let start = offset > 0 ? offset - 1 : 0
    guard (try? file.seek(toOffset: start)) != nil, let bytes = try? file.read(upToCount: limit + (offset > 0 ? 1 : 0)) else { return nil }
    var generated: String?
    for line in bytes.split(separator: 10, omittingEmptySubsequences: false).dropFirst(offset == 0 ? 0 : 1).reversed() {
      guard !Task.isCancelled else { return nil }
      guard let record = try? JSONDecoder().decode(ClaudeTitleRecord.self, from: line),
        ActivityReconciler.sameIdentity(record.sessionId, as: sessionID), record.isSidechain != true
      else { continue }
      if record.type == "custom-title", let title = record.customTitle.flatMap(SessionTitles.normalized) { return title }
      if record.type == "ai-title", generated == nil { generated = record.aiTitle.flatMap(SessionTitles.normalized) }
    }
    return generated
  }

  private func needsNewerProof(_ lookup: CheckoutLookup, for activityAt: Date) -> Bool {
    guard case .verified(let checkout) = lookup, let verifiedAt = checkout.verifiedAt else { return false }
    return activityAt > verifiedAt
  }

  private func sessionMetadata(in file: URL, handle: FileHandle, harness: String, diagnostics: ScanDiagnostics) -> SessionMetadata? {
    if harness == "grok" { return grokMetadata(in: file, handle: handle, diagnostics: diagnostics) }
    var pending = Data()
    var bytesRead = 0
    var sawMalformedRecord = false
    let maximumBytes = 2 * 1_024 * 1_024
    let decoder = JSONDecoder()

    while bytesRead < maximumBytes {
      guard !Task.isCancelled else { return nil }
      let remaining = maximumBytes - bytesRead
      let chunk: Data
      do { chunk = try handle.read(upToCount: min(64 * 1_024, remaining)) ?? Data() } catch {
        diagnostics.record("Could not read harness session \(file.lastPathComponent): \(error.localizedDescription)")
        return nil
      }
      if chunk.isEmpty { break }
      bytesRead += chunk.count
      pending.append(chunk)

      while let newline = pending.firstIndex(of: 0x0A) {
        let line = pending[..<newline]
        pending.removeSubrange(...newline)
        guard !line.isEmpty else { continue }
        guard let record = try? decoder.decode(SessionRecord.self, from: line) else {
          sawMalformedRecord = true
          continue
        }
        if let metadata = record.metadata(for: harness) {
          if sawMalformedRecord { diagnostics.record("Malformed harness session metadata in \(file.lastPathComponent)") }
          return metadata
        }
      }
    }

    if bytesRead == maximumBytes {
      diagnostics.record("Harness session metadata exceeded the read limit: \(file.lastPathComponent)")
      return nil
    }
    if !pending.isEmpty {
      if let record = try? decoder.decode(SessionRecord.self, from: pending) {
        if let metadata = record.metadata(for: harness) {
          if sawMalformedRecord { diagnostics.record("Malformed harness session metadata in \(file.lastPathComponent)") }
          return metadata
        }
      } else {
        sawMalformedRecord = true
      }
    }
    if sawMalformedRecord {
      diagnostics.record("Malformed harness session metadata in \(file.lastPathComponent)")
    } else {
      diagnostics.record("No recognizable harness session metadata in \(file.lastPathComponent)")
    }
    return nil
  }

  private func grokMetadata(in file: URL, handle: FileHandle, diagnostics: ScanDiagnostics) -> SessionMetadata? {
    do {
      let limit = 2 * 1_024 * 1_024
      let data = try handle.read(upToCount: limit + 1) ?? Data()
      guard data.count <= limit else {
        diagnostics.record("Harness session metadata exceeded the read limit: \(file.lastPathComponent)")
        return nil
      }
      let summary = try JSONDecoder().decode(GrokSessionSummary.self, from: data)
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      let date = formatter.date(from: summary.lastActiveAt) ?? ISO8601DateFormatter().date(from: summary.lastActiveAt)
      guard !summary.info.id.isEmpty, !summary.info.cwd.isEmpty, let date else {
        diagnostics.record("Unusable Grok session metadata in \(file.lastPathComponent)")
        return nil
      }
      let title = summary.title.flatMap(SessionTitles.normalized)
      return SessionMetadata(sessionID: summary.info.id, workingDirectory: summary.info.cwd, branch: nil, activityAt: date, title: title)
    } catch {
      diagnostics.record("Could not read Grok session metadata in \(file.lastPathComponent): \(error.localizedDescription)")
      return nil
    }
  }

  private func lexicalPath(_ path: String) -> String {
    URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL.path
  }

  private func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
  }
}

private struct SessionMetadata {
  let sessionID: String
  let workingDirectory: String
  let branch: String?
  var activityAt: Date? = nil
  var title: String? = nil
}

private struct ClaudeTitleRecord: Decodable {
  let type: String
  let sessionId: String
  let isSidechain: Bool?
  let customTitle: String?
  let aiTitle: String?
}

private struct GrokSessionSummary: Decodable {
  struct Info: Decodable {
    let id: String
    let cwd: String
  }
  let info: Info
  let lastActiveAt: String
  let title: String?

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    info = try fields.decode(Info.self, forKey: .info)
    lastActiveAt = try fields.decode(String.self, forKey: .lastActiveAt)
    title = try? fields.decode(String.self, forKey: .title)
  }

  enum CodingKeys: String, CodingKey {
    case info
    case title = "generated_title"
    case lastActiveAt = "last_active_at"
  }
}

private struct SessionRecord: Decodable {
  let sessionID: String?
  let workingDirectory: String?
  let branch: String?
  let isSidechain: Bool?
  let payload: CodexSessionMetadata?

  enum CodingKeys: String, CodingKey {
    case sessionID = "sessionId"
    case workingDirectory = "cwd"
    case branch = "gitBranch"
    case isSidechain
    case payload
  }

  func metadata(for harness: String) -> SessionMetadata? {
    if harness == "codex", let payload, let sessionID = payload.sessionID ?? payload.id, let cwd = payload.workingDirectory,
      !sessionID.isEmpty, !cwd.isEmpty
    {
      return SessionMetadata(sessionID: sessionID, workingDirectory: cwd, branch: nil)
    }
    guard isSidechain != true, let sessionID, let workingDirectory, !sessionID.isEmpty, !workingDirectory.isEmpty else { return nil }
    return SessionMetadata(sessionID: sessionID, workingDirectory: workingDirectory, branch: branch?.nilIfEmpty)
  }
}

private struct CodexSessionMetadata: Decodable {
  let id: String?
  let sessionID: String?
  let workingDirectory: String?

  enum CodingKeys: String, CodingKey {
    case id
    case sessionID = "session_id"
    case workingDirectory = "cwd"
  }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
