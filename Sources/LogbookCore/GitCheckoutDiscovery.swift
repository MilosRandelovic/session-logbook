import Darwin
import Foundation

public struct GitCheckout: Codable, Hashable, Sendable {
  public let path: String
  public let branch: String
  public let headChangedAt: Date?
  public let verifiedAt: Date?

  public init(path: String, branch: String, headChangedAt: Date? = nil, verifiedAt: Date? = nil) {
    self.path = path
    self.branch = branch
    self.headChangedAt = headChangedAt
    self.verifiedAt = verifiedAt
  }
}

struct GitCheckoutQuery: Sendable {
  let ownedDirectory: OwnedDirectory
  let arguments: [String]
  let timeout: TimeInterval
  var directory: URL { ownedDirectory.url }
}

struct GitCheckoutDiscovery: Sendable {
  private let now: @Sendable () -> Date
  var ancestryWillVerify: (@Sendable () throws -> Void)?
  var headInformation: @Sendable (_ directory: OwnedDirectory) throws -> stat? = { try $0.information(named: "HEAD") }
  var openedHeadInformation: @Sendable (_ descriptor: Int32, _ information: UnsafeMutablePointer<stat>) -> Int32 = { Darwin.fstat($0, $1) }
  var markerInformation: @Sendable (_ directory: OwnedDirectory) throws -> stat? = { try $0.information(named: ".git") }
  private struct CheckoutProof {
    let directory: OwnedDirectory
    let workspace: OwnedDirectory
    let ancestors: [OwnedDirectory]
    let branch: String
    let marker: HeadSnapshot

    var hasStableAncestry: Bool { ancestors.allSatisfy { $0.matchesCurrentPath } }
  }
  struct HeadSnapshot: Equatable {
    let kind: mode_t
    let device: Int64
    let inode: UInt64
    let modifiedAt: HeadTime
    let metadataChangedAt: HeadTime
    let reference: Data?

    var changedAt: Date { max(modifiedAt, metadataChangedAt).date }
  }

  struct HeadTime: Equatable, Comparable {
    let seconds: Int64
    let nanoseconds: Int64

    static func < (left: Self, right: Self) -> Bool { (left.seconds, left.nanoseconds) < (right.seconds, right.nanoseconds) }

    var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000) }
  }

  var capture: @Sendable (_ query: GitCheckoutQuery) throws -> SubprocessOutput

  init(
    runtime: LogbookRuntime, ancestryWillVerify: (@Sendable () throws -> Void)? = nil,
    headInformation: (@Sendable (_ directory: OwnedDirectory) throws -> stat?)? = nil,
    openedHeadInformation: (@Sendable (_ descriptor: Int32, _ information: UnsafeMutablePointer<stat>) -> Int32)? = nil,
    markerInformation: (@Sendable (_ directory: OwnedDirectory) throws -> stat?)? = nil,
    capture: (@Sendable (_ query: GitCheckoutQuery) throws -> SubprocessOutput)? = nil
  ) {
    self.now = runtime.now
    self.ancestryWillVerify = ancestryWillVerify
    if let headInformation { self.headInformation = headInformation }
    if let openedHeadInformation { self.openedHeadInformation = openedHeadInformation }
    if let markerInformation { self.markerInformation = markerInformation }
    self.capture =
      capture ?? { query in
        try SubprocessCapture(runtime: runtime).run(
          executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", "."] + query.arguments, timeout: query.timeout,
          maximumOutputBytes: 16 * 1_024, workingDirectoryDescriptor: query.ownedDirectory.descriptor,
          environment: GitDiscoveryEnvironment.restricted(inherited: runtime.environment), afterLaunch: nil)
      }
  }

  func checkout(at workingDirectory: String, inside workspaceRoot: String, budget: ObservationBudget) throws -> GitCheckout? {
    guard let proof = try checkoutProof(at: workingDirectory, inside: workspaceRoot, budget: budget), proof.directory.matchesCurrentPath,
      proof.workspace.matchesCurrentPath, proof.hasStableAncestry
    else { return nil }
    return GitCheckout(path: proof.directory.url.path, branch: proof.branch)
  }

  private func checkoutProof(at workingDirectory: String, inside workspaceRoot: String, budget: ObservationBudget) throws -> CheckoutProof?
  {
    try Task.checkCancellation()
    let rootPath = macOSRootAlias(URL(fileURLWithPath: workspaceRoot).standardizedFileURL.path)
    let workingPath = macOSRootAlias(URL(fileURLWithPath: workingDirectory).standardizedFileURL.path)
    guard rootPath != "/", workingDirectory.utf8.first == 0x2F, !workingDirectory.utf8.contains(0),
      workingPath == rootPath || workingPath.utf8.starts(with: (rootPath + "/").utf8),
      let workspace = try? OwnedDirectory.open(path: workspaceRoot), let ancestors = try? workspace.descendantAncestry(to: workingDirectory)
    else { return nil }
    var repository: OwnedDirectory?
    var markerSnapshot: HeadSnapshot?
    for directory in ancestors.reversed() {
      try Task.checkCancellation()
      try budget.check()
      if let marker = try markerInformation(directory) {
        let kind = marker.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        repository = directory
        markerSnapshot = Self.metadataSnapshot(marker)
        break
      }
    }
    try ancestryWillVerify?()
    guard let directory = repository, let marker = markerSnapshot, workspace.matchesCurrentPath, directory.matchesCurrentPath,
      ancestors.allSatisfy({ $0.matchesCurrentPath })
    else { return nil }
    let root = try capture(
      GitCheckoutQuery(
        ownedDirectory: directory, arguments: ["rev-parse", "--show-toplevel"],
        timeout: budget.timeout(maximum: 0.5, reserving: SubprocessCapture.readerCleanupReserve)))
    guard root.status == 0, let path = GitOutput.line(from: root.standardOutput), macOSRootAlias(path) == macOSRootAlias(directory.url.path)
    else { return nil }
    let reference = try capture(
      GitCheckoutQuery(
        ownedDirectory: directory, arguments: ["symbolic-ref", "--quiet", "HEAD"],
        timeout: budget.timeout(maximum: 0.5, reserving: SubprocessCapture.readerCleanupReserve)))
    guard reference.status == 0, let fullReference = GitOutput.line(from: reference.standardOutput),
      let branch = GitOutput.referenceName(fullReference, under: "refs/heads/")
    else { return nil }
    try budget.check()
    return CheckoutProof(directory: directory, workspace: workspace, ancestors: ancestors, branch: branch, marker: marker)
  }

  func activityCheckout(at workingDirectory: String, inside workspaceRoot: String, budget: ObservationBudget) throws -> GitCheckout? {
    let verifiedAt = now()
    guard let proof = try checkoutProof(at: workingDirectory, inside: workspaceRoot, budget: budget) else { return nil }
    let directory = proof.directory
    guard let administrationDirectory = try administrationDirectory(at: directory, budget: budget),
      let before = try headSnapshot(in: administrationDirectory, budget: budget)
    else { return nil }
    let reference = try capture(
      GitCheckoutQuery(
        ownedDirectory: directory, arguments: ["symbolic-ref", "--quiet", "HEAD"],
        timeout: budget.timeout(maximum: 0.5, reserving: SubprocessCapture.readerCleanupReserve)))
    guard reference.status == 0, let fullReference = GitOutput.line(from: reference.standardOutput),
      let currentBranch = GitOutput.referenceName(fullReference, under: "refs/heads/"),
      ActivityReconciler.sameIdentity(currentBranch, as: proof.branch),
      let currentAdministration = try self.administrationDirectory(at: directory, budget: budget),
      currentAdministration.hasSameIdentity(as: administrationDirectory),
      let after = try headSnapshot(in: administrationDirectory, budget: budget), before == after, directory.matchesCurrentPath,
      proof.workspace.matchesCurrentPath, proof.hasStableAncestry, administrationDirectory.matchesCurrentPath,
      after.reference == Data(("ref: refs/heads/" + proof.branch + "\n").utf8), let markerAfter = try markerInformation(directory),
      Self.metadataSnapshot(markerAfter) == proof.marker
    else { return nil }
    try budget.check()
    return GitCheckout(
      path: directory.url.path, branch: proof.branch, headChangedAt: max(after.changedAt, proof.marker.changedAt), verifiedAt: verifiedAt)
  }

  private func administrationDirectory(at directory: OwnedDirectory, budget: ObservationBudget) throws -> OwnedDirectory? {
    let result = try capture(
      GitCheckoutQuery(
        ownedDirectory: directory, arguments: ["rev-parse", "--absolute-git-dir"],
        timeout: budget.timeout(maximum: 0.5, reserving: SubprocessCapture.readerCleanupReserve)))
    guard result.status == 0, let path = GitOutput.line(from: result.standardOutput) else { return nil }
    return try? OwnedDirectory.open(path: path)
  }

  private func headSnapshot(in directory: OwnedDirectory, budget: ObservationBudget) throws -> HeadSnapshot? {
    try Task.checkCancellation()
    try budget.check()
    guard let info = try headInformation(directory), info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= 16 * 1_024 else {
      return nil
    }
    let file = try directory.openRegularFile(named: "HEAD")
    defer { try? file.close() }
    var opened = stat()
    guard openedHeadInformation(file.fileDescriptor, &opened) == 0 else {
      let errorNumber = errno
      throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Inspect opened Git HEAD")
    }
    guard opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, opened.st_size == info.st_size else { return nil }
    let reference = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
    guard reference.count == Int(info.st_size) else { return nil }
    try budget.check()
    return Self.metadataSnapshot(info, reference: reference)
  }

  static func metadataSnapshot(_ info: stat, reference: Data? = nil) -> HeadSnapshot {
    HeadSnapshot(
      kind: info.st_mode & S_IFMT, device: Int64(info.st_dev), inode: UInt64(info.st_ino),
      modifiedAt: HeadTime(seconds: Int64(info.st_mtimespec.tv_sec), nanoseconds: Int64(info.st_mtimespec.tv_nsec)),
      metadataChangedAt: HeadTime(seconds: Int64(info.st_ctimespec.tv_sec), nanoseconds: Int64(info.st_ctimespec.tv_nsec)),
      reference: reference)
  }
}

struct ActivityObservationOptions: Sendable {
  var timeSource: @Sendable () -> ContinuousClock.Instant
  var checkoutDiscovery: GitCheckoutDiscovery
  var checkout: (@Sendable (_ workingDirectory: String, _ workspaceRoot: String, _ budget: ObservationBudget) throws -> GitCheckout?)?
  var busyHandlerEntered: (@Sendable () -> Void)?
  var busyWait: @Sendable (_ milliseconds: Int32) -> Void

  init(
    runtime: LogbookRuntime, timeSource: @escaping @Sendable () -> ContinuousClock.Instant, checkoutDiscovery: GitCheckoutDiscovery? = nil,
    checkout: (@Sendable (_ workingDirectory: String, _ workspaceRoot: String, _ budget: ObservationBudget) throws -> GitCheckout?)? = nil,
    busyHandlerEntered: (@Sendable () -> Void)? = nil, busyWait: @escaping @Sendable (_ milliseconds: Int32) -> Void
  ) {
    self.timeSource = timeSource
    self.checkoutDiscovery = checkoutDiscovery ?? GitCheckoutDiscovery(runtime: runtime)
    self.checkout = checkout
    self.busyHandlerEntered = busyHandlerEntered
    self.busyWait = busyWait
  }
}
