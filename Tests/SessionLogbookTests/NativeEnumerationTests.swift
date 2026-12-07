import Darwin
import Foundation
import XCTest

@testable import LogbookCore

// The lock protects native stream observations shared with enumeration callbacks and the joined task.
final class NativeEnumerationProbe: @unchecked Sendable {
  enum Mode { case native, errorAtEOF, cancelAfterFirstEntry }
  private let lock = NSLock()
  private let mode: Mode
  private var descriptor: Int32 = -1
  private var reads = 0
  private var entriesRead = 0
  private var names: [String] = []
  private var reachedEOF = false

  init(_ mode: Mode) { self.mode = mode }

  var operations: DirectoryEntryOperations { DirectoryEntryOperations(read: { self.read($0) }) }

  private func read(_ stream: UnsafeMutablePointer<DIR>) -> (entry: UnsafeMutablePointer<dirent>?, errorNumber: Int32) {
    lock.withLock {
      descriptor = dirfd(stream)
      reads += 1
      let result = DirectoryEntryOperations().read(stream)
      if let entry = result.entry {
        entriesRead += 1
        let name = withUnsafePointer(to: entry.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        if name != "." && name != ".." { names.append(name) }
        if mode == .cancelAfterFirstEntry && reads == 1 { withUnsafeCurrentTask { $0?.cancel() } }
      } else {
        XCTAssertEqual(result.errorNumber, 0, "The native control must reach normal EOF")
        reachedEOF = result.errorNumber == 0
        if mode == .errorAtEOF { return (nil, EIO) }
      }
      if mode == .cancelAfterFirstEntry && reads > 1 { return (nil, EIO) }
      return result
    }
  }

  var readCount: Int { lock.withLock { reads } }
  var nativeEntryCount: Int { lock.withLock { entriesRead } }
  var nativeNames: [String] { lock.withLock { names.sorted() } }
  var nativeEOF: Bool { lock.withLock { reachedEOF } }

  func assertStreamClosed(file: StaticString = #filePath, line: UInt = #line) {
    let retained = lock.withLock { descriptor }
    let result = fcntl(retained, F_GETFD)
    let errorNumber = errno
    XCTAssertGreaterThanOrEqual(retained, 0, file: file, line: line)
    XCTAssertEqual(result, -1, "Enumeration must close its actual native stream before reuse", file: file, line: line)
    XCTAssertEqual(errorNumber, EBADF, file: file, line: line)
  }
}

// The lock owns the descriptor sampled by the Sendable native-read boundary.
private final class NativeEnumerationDescriptor: @unchecked Sendable {
  private let lock = NSLock()
  private var descriptor: Int32 = -1
  func record(_ value: Int32) { lock.withLock { descriptor = value } }
  var value: Int32 { lock.withLock { descriptor } }
}

final class NativeEnumerationTests: XCTestCase {
  func testNativeAdapterCapturesInjectedReadErrnoAndClosesRealStream() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeReadErrno")
    defer { fixture.clean() }
    let control = NativeEnumerationProbe(.native)
    XCTAssertEqual(try fixture.owned.entries(operations: control.operations), [])
    XCTAssertTrue(control.nativeEOF)
    control.assertStreamClosed()
    let streamDescriptor = NativeEnumerationDescriptor()
    let operations = DirectoryEntryOperations(read: { stream in
      DirectoryEntryOperations.nativeRead(
        stream,
        readDirectory: { nativeStream in
          streamDescriptor.record(dirfd(nativeStream))
          errno = EIO
          return nil
        })
    })
    XCTAssertThrowsError(try fixture.owned.entries(operations: operations)) {
      assertNativePOSIXRefusal($0, code: EIO, operation: "Read directory entries in \(fixture.owned.url.path)")
    }
    let descriptor = streamDescriptor.value
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    let result = fcntl(descriptor, F_GETFD)
    let errorNumber = errno
    XCTAssertEqual(result, -1)
    XCTAssertEqual(errorNumber, EBADF, "Adapter failure must close the actual enumeration stream")
  }

  func testNativeEntriesAndNormalEOFDifferFromControlledReadError() throws {
    let fixture = try NativeOwnershipFixture(prefix: "NativeEnumeration")
    defer { fixture.clean() }
    for name in ["z-last", "a-first"] { try Data(name.utf8).write(to: fixture.directory.appendingPathComponent(name)) }
    let control = NativeEnumerationProbe(.native)
    let entries = try fixture.owned.entries(operations: control.operations)
    control.assertStreamClosed()
    XCTAssertEqual(entries, ["a-first", "z-last"])
    XCTAssertEqual(control.nativeNames, entries)
    XCTAssertTrue(control.nativeEOF)
    let failure = NativeEnumerationProbe(.errorAtEOF)
    XCTAssertThrowsError(try fixture.owned.entries(operations: failure.operations), "Native EIO must not become normal EOF") {
      failure.assertStreamClosed()
      assertNativePOSIXRefusal($0, code: EIO, operation: "Read directory entries in \(fixture.owned.url.path)")
    }
    failure.assertStreamClosed()
    XCTAssertEqual(failure.nativeNames, entries)
    XCTAssertTrue(failure.nativeEOF)
    XCTAssertEqual(failure.readCount, control.readCount)
  }

  func testCancellationAfterFirstRealEntryClosesStreamWithoutSecondRead() async throws {
    let fixture = try NativeOwnershipFixture(prefix: "CancelledNativeEnumeration")
    defer { fixture.clean() }
    try Data("entry".utf8).write(to: fixture.directory.appendingPathComponent("entry"))
    let probe = NativeEnumerationProbe(.cancelAfterFirstEntry)
    let directory = fixture.owned
    await Task.detached {
      do {
        _ = try directory.entries(operations: probe.operations)
        probe.assertStreamClosed()
        XCTFail("Cancelled enumeration must remain CancellationError")
      } catch {
        probe.assertStreamClosed()
        XCTAssertTrue(error is CancellationError, "Cancelled enumeration must remain CancellationError")
      }
      XCTAssertEqual(probe.readCount, 1, "Per-iteration cancellation must prevent a second read")
      XCTAssertEqual(probe.nativeEntryCount, 1)
    }.value
  }
}
