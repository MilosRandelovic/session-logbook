import Darwin
import Foundation
import UniformTypeIdentifiers

private let maximumRetainedDirtyDirectories = 256
private let maximumRetainedAdministrativeDirectories = 256

// FinderInfo's big-endian folder flags use the SDK's kHasBundle bit for package display.
private enum FinderPackageMetadata {
  static let byteCount = 32
  static let flagsOffset = 8
  static let packageFlag: UInt16 = 0x2000
}

struct FinderMetadataOperations: Sendable {
  var read: @Sendable (_ descriptor: Int32, _ buffer: UnsafeMutableRawBufferPointer) -> (length: Int, errorNumber: Int32) = {
    descriptor, buffer in
    let length = fgetxattr(descriptor, "com.apple.FinderInfo", buffer.baseAddress, buffer.count, 0, 0)
    let errorNumber = length < 0 ? errno : 0
    return (length, errorNumber)
  }
}

struct DirectoryEntryOperations: Sendable {
  var read: @Sendable (_ stream: UnsafeMutablePointer<DIR>) -> (entry: UnsafeMutablePointer<dirent>?, errorNumber: Int32) = { stream in
    nativeRead(stream)
  }

  static func nativeRead(
    _ stream: UnsafeMutablePointer<DIR>,
    readDirectory: (_ stream: UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { Darwin.readdir($0) }
  ) -> (entry: UnsafeMutablePointer<dirent>?, errorNumber: Int32) {
    errno = 0
    let entry = readDirectory(stream)
    let errorNumber = entry == nil ? errno : 0
    return (entry, errorNumber)
  }
}

struct OwnedModificationObservation: Sendable {
  let date: Date
  let ancestors: [OwnedDirectory]

  var hasStableAncestry: Bool { ancestors.allSatisfy { $0.matchesCurrentPath } }
}

enum OwnedModificationFailure: LocalizedError, CustomNSError {
  case changedAncestry(String)
  case directoryLimit
  case directoryAcquisition(path: String, underlying: NSError)

  static var errorDomain: String { "Logbook.DirtyDirectoryProof" }

  var errorCode: Int {
    switch self {
    case .changedAncestry: 0
    case .directoryLimit: 1
    case .directoryAcquisition: 2
    }
  }

  var errorUserInfo: [String: Any] {
    var information: [String: Any] = [NSLocalizedDescriptionKey: errorDescription ?? "Dirty directory proof failed"]
    if case .directoryAcquisition(_, let underlying) = self { information[NSUnderlyingErrorKey] = underlying }
    return information
  }

  var errorDescription: String? {
    switch self {
    case .changedAncestry(let path): "Dirty path ancestry changed during inspection: \(path)"
    case .directoryLimit: "Dirty path directory proof exceeded its resource limit"
    case .directoryAcquisition(let path, let underlying):
      "Could not acquire dirty directory proof for \(path): \(underlying.localizedDescription)"
    }
  }
}

struct DirectoryChildOpeningOperations: Sendable {
  var open: @Sendable (_ parentDescriptor: Int32, _ name: String, _ flags: Int32) -> Int32 = { Darwin.openat($0, $1, $2) }
}

// A descriptor owns a directory capability until deinit. Traversal never reopens a discovered pathname.
final class OwnedDirectory: @unchecked Sendable {
  let url: URL
  let descriptor: Int32
  private let device: dev_t
  private let inode: ino_t

  private init(url: URL, descriptor: Int32) throws {
    var information = stat()
    guard fstat(descriptor, &information) == 0 else {
      let errorNumber = errno
      let error = Self.posixError(operation: "Inspect opened directory \(url.path)", errorNumber: errorNumber)
      close(descriptor)
      throw error
    }
    self.url = url
    self.descriptor = descriptor
    self.device = information.st_dev
    self.inode = information.st_ino
  }

  deinit { close(descriptor) }

  static func open(path: String, componentOpened: (@Sendable (_ name: String, _ descriptor: Int32) -> Void)? = nil) throws -> OwnedDirectory
  {
    try Task.checkCancellation()
    guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { throw LogbookError.invalid("Expected an absolute directory path") }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let normalized = macOSRootAlias(url.path)
    var descriptor = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else {
      let errorNumber = errno
      throw posixError(operation: "Open directory root for \(path)", errorNumber: errorNumber)
    }
    for component in pathComponents(normalized) {
      do {
        try Task.checkCancellation()
        try validateComponent(component, path: path)
      } catch {
        close(descriptor);
        throw error
      }
      let child = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      let errorNumber = errno
      close(descriptor)
      guard child >= 0 else { throw posixError(operation: "Open directory component \(component) in \(path)", errorNumber: errorNumber) }
      descriptor = child
      componentOpened?(component, descriptor)
    }
    return try OwnedDirectory(url: url, descriptor: descriptor)
  }

  func child(named name: String, operations: DirectoryChildOpeningOperations = DirectoryChildOpeningOperations()) throws -> OwnedDirectory {
    try Task.checkCancellation()
    try Self.validateComponent(name, path: url.path)
    let child = operations.open(descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard child >= 0 else {
      let errorNumber = errno
      throw Self.posixError(operation: "Open child directory \(name) in \(url.path)", errorNumber: errorNumber)
    }
    return try OwnedDirectory(url: url.appendingPathComponent(name), descriptor: child)
  }

  func descendantAncestry(to path: String, preservingParentComponents: Bool = false) throws -> [OwnedDirectory] {
    try Task.checkCancellation()
    guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { throw LogbookError.invalid("Expected an absolute directory path") }
    let descendantPath = preservingParentComponents ? path : URL(fileURLWithPath: path).standardizedFileURL.path
    guard let components = Self.componentsAfterRootPrefix(descendantPath, root: url.path) else {
      throw LogbookError.invalid("Directory is outside the opened root: \(path)")
    }
    var ancestry = [self]
    var currentPath = [self]
    for component in components {
      if component == ".." {
        guard currentPath.count > 1 else { throw LogbookError.invalid("Directory is outside the opened root: \(path)") }
        currentPath.removeLast()
        continue
      }
      guard let parent = currentPath.last else { throw LogbookError.invalid("No opened directory.") }
      if preservingParentComponents && ancestry.count >= maximumRetainedAdministrativeDirectories {
        throw LogbookError.invalid("Git administration directory proof exceeded its resource limit.")
      }
      let directory = try parent.child(named: component)
      currentPath.append(directory)
      ancestry.append(directory)
    }
    // A popped directory still affects how Git traverses the path and must remain in the proof.
    if let destination = currentPath.last, ancestry.last !== destination { ancestry.append(destination) }
    return ancestry
  }

  func information(named name: String) throws -> stat? {
    try Task.checkCancellation()
    try Self.validateComponent(name, path: url.path)
    var information = stat()
    guard fstatat(descriptor, name, &information, AT_SYMLINK_NOFOLLOW) == 0 else {
      let errorNumber = errno
      if errorNumber == ENOENT { return nil }
      throw Self.posixError(operation: "Inspect child \(name) in \(url.path)", errorNumber: errorNumber)
    }
    return information
  }

  func entries(operations: DirectoryEntryOperations = DirectoryEntryOperations()) throws -> [String] {
    try Task.checkCancellation()
    let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard copy >= 0 else {
      let errorNumber = errno
      throw Self.posixError(operation: "Open enumeration descriptor for \(url.path)", errorNumber: errorNumber)
    }
    guard let stream = fdopendir(copy) else {
      let errorNumber = errno
      let error = Self.posixError(operation: "Create directory enumeration stream for \(url.path)", errorNumber: errorNumber)
      close(copy)
      throw error
    }
    defer { closedir(stream) }
    var names: [String] = []
    while true {
      try Task.checkCancellation()
      let result = operations.read(stream)
      guard let entry = result.entry else {
        let errorNumber = result.errorNumber
        guard errorNumber == 0 else { throw Self.posixError(operation: "Read directory entries in \(url.path)", errorNumber: errorNumber) }
        break
      }
      let name = withUnsafePointer(to: entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
      }
      if name != "." && name != ".." { names.append(name) }
    }
    return names.sorted()
  }

  func openRegularFile(named name: String) throws -> FileHandle {
    try Task.checkCancellation()
    try Self.validateComponent(name, path: url.path)
    let file = openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard file >= 0 else {
      let errorNumber = errno
      throw Self.posixError(operation: "Open regular file \(name) in \(url.path)", errorNumber: errorNumber)
    }
    var information = stat()
    guard fstat(file, &information) == 0 else {
      let errorNumber = errno
      let error = Self.posixError(operation: "Inspect opened file \(name) in \(url.path)", errorNumber: errorNumber)
      close(file)
      throw error
    }
    guard information.st_mode & S_IFMT == S_IFREG else {
      close(file)
      throw LogbookError.invalid("Expected a regular file at \(url.appendingPathComponent(name).path)")
    }
    return FileHandle(fileDescriptor: file, closeOnDealloc: true)
  }

  /// The directory that has the last component of a path below this one. No link on the way to it is followed.
  private func parent(of relativePath: String, creating: Bool = false) throws -> (directory: OwnedDirectory, name: String) {
    let components = Self.pathComponents(relativePath)
    guard let name = components.last else { throw LogbookError.invalid("Expected a path below \(url.path)") }
    return (try components.dropLast().reduce(self) { creating ? try $0.makeChild(named: $1) : try $0.child(named: $1) }, name)
  }

  /// Nil when nothing is there. It throws when something on the way to it isn’t a directory.
  func information(at relativePath: String) throws -> stat? {
    do {
      let (parent, name) = try parent(of: relativePath)
      return try parent.information(named: name)
    } catch let error as POSIXError where error.code == .ENOENT { return nil }
  }

  /// Opens a directory in this one, and makes it first when it isn’t there.
  func makeChild(named name: String) throws -> OwnedDirectory {
    try Self.validateComponent(name, path: url.path)
    guard mkdirat(descriptor, name, 0o777) == 0 || errno == EEXIST else {
      throw Self.posixError(operation: "Make directory \(name) in \(url.path)", errorNumber: errno)
    }
    return try child(named: name)
  }

  /// Moves a file, a link or a directory to the same path below another directory, and makes the directories on the way to it there.
  func moveItem(at relativePath: String, to destination: OwnedDirectory, replacing: Bool) throws {
    let (source, name) = try parent(of: relativePath)
    let (target, _) = try destination.parent(of: relativePath, creating: true)
    guard renameatx_np(source.descriptor, name, target.descriptor, name, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
      throw Self.posixError(operation: "Move \(relativePath) from \(url.path) to \(destination.url.path)", errorNumber: errno)
    }
  }

  /// Removes the directories on the way to a path below this one, except the first `count`, as far as nothing is left in them. It does so
  /// after a cancelled task as well.
  func removeEmptyDirectories(above relativePath: String, keeping count: Int = 0) {
    var names = Self.pathComponents(relativePath).dropLast()
    while names.count > count, let name = names.popLast() {
      let parent = openat(descriptor, (["."] + names).joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
      guard parent >= 0 else { return }
      defer { close(parent) }
      guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { return }
    }
  }

  /// The bytes of a regular file, or nil when there is none at that path or it has more than `limit`.
  func contents(at relativePath: String, limit: Int) throws -> Data? {
    let (parent, name) = try parent(of: relativePath)
    guard let information = try parent.information(named: name), information.st_mode & S_IFMT == S_IFREG, information.st_size <= limit
    else { return nil }
    let file = try parent.openRegularFile(named: name)
    defer { try? file.close() }
    return try file.readToEnd() ?? Data()
  }

  /// Puts a file with other contents and the same mode in the place of one that is there.
  func replaceContents(at relativePath: String, with contents: Data) throws {
    let (parent, name) = try parent(of: relativePath)
    guard let information = try parent.information(named: name), information.st_mode & S_IFMT == S_IFREG else {
      throw LogbookError.invalid("\(relativePath) isn’t a file any more.")
    }
    let temporary = ".logbook-\(UUID().uuidString)"
    let descriptor = openat(parent.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw Self.posixError(operation: "Create a file in \(parent.url.path)", errorNumber: errno) }
    do {
      let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      try file.write(contentsOf: contents)
      // By its handle, which closes it as soon as nothing uses that any more.
      guard fchmod(file.fileDescriptor, information.st_mode & 0o7777) == 0,
        renameat(parent.descriptor, temporary, parent.descriptor, name) == 0
      else { throw Self.posixError(operation: "Write \(relativePath) in \(url.path)", errorNumber: errno) }
    } catch {
      unlinkat(parent.descriptor, temporary, 0)
      throw error
    }
  }

  func removeFile(at relativePath: String) throws {
    let (parent, name) = try parent(of: relativePath)
    guard unlinkat(parent.descriptor, name, 0) == 0 else {
      throw Self.posixError(operation: "Remove \(relativePath) in \(url.path)", errorNumber: errno)
    }
  }

  /// Where the link at a path below this directory leads, or nil when there is no link. No link on the way to it is followed.
  func linkTarget(relativePath: String) throws -> String? {
    let (parent, name) = try parent(of: relativePath)
    guard let information = try parent.information(named: name), information.st_mode & S_IFMT == S_IFLNK else { return nil }
    var target = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = readlinkat(parent.descriptor, name, &target, target.count)
    guard length >= 0 else {
      let errorNumber = errno
      throw Self.posixError(operation: "Read link \(name) in \(parent.url.path)", errorNumber: errorNumber)
    }
    return String(decoding: target.prefix(length).map(UInt8.init(bitPattern:)), as: UTF8.self)
  }

  func modificationDate(relativePath: String) throws -> Date? { try modificationObservation(relativePath: relativePath)?.date }

  func modificationObservation(
    relativePath: String, directoryOpened: (@Sendable (_ directory: OwnedDirectory) -> Void)? = nil,
    informationRead: (@Sendable () -> Void)? = nil
  ) throws -> OwnedModificationObservation? {
    var directories: [Data: OwnedDirectory] = [:]
    return try modificationObservation(
      relativePath: relativePath, directories: &directories, directoryOpened: directoryOpened, informationRead: informationRead)
  }

  func modificationObservation(
    relativePath: String, directories: inout [Data: OwnedDirectory],
    childOpening: DirectoryChildOpeningOperations = DirectoryChildOpeningOperations(),
    directoryOpened: (@Sendable (_ directory: OwnedDirectory) -> Void)? = nil, informationRead: (@Sendable () -> Void)? = nil
  ) throws -> OwnedModificationObservation? {
    try Task.checkCancellation()
    guard relativePath.utf8.first != 0x2F else { return nil }
    let components = Self.pathComponents(relativePath)
    guard let name = components.last, !components.contains("..") else { return nil }
    var directory = self
    var ancestors = [self]
    var prefix = Data()
    for component in components.dropLast() where component != "." {
      prefix.append(0x2F)
      prefix.append(contentsOf: component.utf8)
      if let cached = directories[prefix] {
        guard cached.matchesCurrentPath else { throw OwnedModificationFailure.changedAncestry(relativePath) }
        directory = cached
      } else {
        guard directories.count < maximumRetainedDirtyDirectories else { throw OwnedModificationFailure.directoryLimit }
        do { directory = try directory.child(named: component, operations: childOpening) } catch let cancellation as CancellationError {
          throw cancellation
        } catch { throw OwnedModificationFailure.directoryAcquisition(path: relativePath, underlying: error as NSError) }
        directories[prefix] = directory
        directoryOpened?(directory)
      }
      ancestors.append(directory)
    }
    guard ancestors.allSatisfy({ $0.matchesCurrentPath }) else { throw OwnedModificationFailure.changedAncestry(relativePath) }
    guard let information = try directory.information(named: name) else { return nil }
    if information.st_mode & S_IFMT == S_IFLNK {
      throw LogbookError.invalid("Skipped modification date outside the configured workspaces or through a symlink")
    }
    guard information.st_mode & S_IFMT == S_IFREG else { return nil }
    informationRead?()
    let observation = OwnedModificationObservation(date: Self.modificationDate(information), ancestors: ancestors)
    guard observation.hasStableAncestry else { throw OwnedModificationFailure.changedAncestry(relativePath) }
    return observation
  }

  var matchesCurrentPath: Bool {
    guard let current = try? Self.open(path: url.path) else { return false }
    return hasSameIdentity(as: current)
  }

  func hasSameIdentity(as other: OwnedDirectory) -> Bool { device == other.device && inode == other.inode }

  func isPackageOrBundle(operations: FinderMetadataOperations = FinderMetadataOperations()) throws -> Bool {
    try Task.checkCancellation()
    if let type = UTType(filenameExtension: url.pathExtension, conformingTo: .package), !type.isDynamic { return true }
    if let type = UTType(filenameExtension: url.pathExtension, conformingTo: .bundle), !type.isDynamic { return true }
    // Finder's package bit also marks directories without a registered package extension.
    var finderInformation = [UInt8](repeating: 0, count: FinderPackageMetadata.byteCount)
    let result = finderInformation.withUnsafeMutableBytes { operations.read(descriptor, $0) }
    guard result.length >= 0 else {
      let errorNumber = result.errorNumber
      if errorNumber == ENOATTR || errorNumber == ENOTSUP { return false }
      throw Self.posixError(operation: "Inspect package metadata for \(url.path)", errorNumber: errorNumber)
    }
    guard result.length == finderInformation.count else { throw LogbookError.invalid("Unreadable Finder metadata for \(url.path)") }
    let offset = FinderPackageMetadata.flagsOffset
    let flags = UInt16(finderInformation[offset]) << 8 | UInt16(finderInformation[offset + 1])
    return flags & FinderPackageMetadata.packageFlag != 0
  }

  static func modificationDate(_ information: stat) -> Date {
    Date(
      timeIntervalSince1970: TimeInterval(information.st_mtimespec.tv_sec) + TimeInterval(information.st_mtimespec.tv_nsec) / 1_000_000_000)
  }

  static func componentsAfterRootPrefix(_ path: String, root: String) -> ArraySlice<String>? {
    let components = pathComponents(macOSRootAlias("/" + pathComponents(path).filter { $0 != "." }.joined(separator: "/")))
    let rootComponents = pathComponents(macOSRootAlias(root))
    guard components.starts(with: rootComponents, by: { $0.utf8.elementsEqual($1.utf8) }) else { return nil }
    return components.dropFirst(rootComponents.count)
  }

  private static func pathComponents(_ path: String) -> [String] {
    // POSIX separators are bytes, even when a following combining mark shares their Swift Character.
    path.utf8.split(separator: 0x2F).map { String(decoding: $0, as: UTF8.self) }
  }

  private static func validateComponent(_ name: String, path: String) throws {
    guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0x2F), !name.utf8.contains(0) else {
      throw LogbookError.invalid("Expected one child path component in \(path)")
    }
  }

  /// Describing the operation can call the system as well, so that is left until after `errno` was read.
  static func posixError(operation: @autoclosure () -> String, errorNumber: Int32) -> NSError {
    contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: operation())
  }
}

func isScanDirectory(name: String, information: stat) -> Bool {
  return name.utf8.first != 0x2E && information.st_flags & UInt32(UF_HIDDEN) == 0 && information.st_mode & S_IFMT == S_IFDIR
}
