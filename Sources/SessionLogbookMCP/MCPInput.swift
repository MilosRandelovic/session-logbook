import Darwin
import Foundation
import LogbookCore

package enum MCPInput {
  package static func read(
    descriptor: Int32, maximumCount: Int,
    operation: (_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int = { Darwin.read($0, $1, $2) }
  ) throws -> Data? {
    guard maximumCount > 0, maximumCount <= 16 * 1_024 else { throw LogbookError.invalid("Invalid MCP input read capacity") }
    var bytes = [UInt8](repeating: 0, count: maximumCount)
    while true {
      let count = bytes.withUnsafeMutableBytes { operation(descriptor, $0.baseAddress, $0.count) }
      let errorNumber = count < 0 ? errno : 0
      if count < 0, errorNumber == EINTR { continue }
      guard count >= 0 else {
        throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Read MCP stdin")
      }
      return count == 0 ? nil : Data(bytes.prefix(count))
    }
  }
}

package enum MCPInputEvent {
  case data(Data)
  case idle
  case end
}

extension MCPInput {
  package static func readEvent(
    descriptor: Int32, maximumCount: Int,
    poll: (_ descriptors: UnsafeMutablePointer<pollfd>?, _ count: nfds_t, _ timeout: Int32) -> Int32 = { Darwin.poll($0, $1, $2) }
  ) throws -> MCPInputEvent {
    var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let result = poll(&descriptorState, 1, 1_000)
    let errorNumber = result < 0 ? errno : 0
    if result == 0 || (result < 0 && errorNumber == EINTR) { return .idle }
    guard result > 0 else {
      throw contextualError(NSError(domain: NSPOSIXErrorDomain, code: Int(errorNumber)), operation: "Poll MCP stdin")
    }
    guard descriptorState.revents & Int16(POLLNVAL) == 0 else { throw LogbookError.invalid("MCP input descriptor is closed") }
    guard let data = try read(descriptor: descriptor, maximumCount: maximumCount) else { return .end }
    return .data(data)
  }
}
