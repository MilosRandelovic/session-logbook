import Foundation
import XCTest

@testable import LogbookCore
@testable import SessionLogbookMCP

final class CodexQueuePolicyTests: XCTestCase {
  func testExecutableSelectionArgumentsBudgetsAndExitClassification() throws {
    for available in ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "missing"] {
      for status: Int32 in [0, 1, -1] {
        var lookedUp: [String] = []
        var runs = 0
        let accepted = try CodexQueuePolicy.enqueue(
          sessionID: "thread", notice: "notice",
          isExecutable: { path in
            lookedUp.append(path)
            return path == available
          },
          run: { executable, arguments, timeout, maximumOutputBytes in
            runs += 1
            XCTAssertEqual(executable.path, available)
            XCTAssertEqual(arguments, ["queue", "--thread", "thread", "--message", "notice", "--resume"])
            XCTAssertEqual(timeout, 10)
            XCTAssertEqual(maximumOutputBytes, 16_384)
            return status
          })
        XCTAssertEqual(
          lookedUp, available == "/opt/homebrew/bin/codex" ? [available] : ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"])
        XCTAssertEqual(runs, available == "missing" ? 0 : 1)
        XCTAssertEqual(accepted, available != "missing" && status == 0)
      }
    }
    XCTAssertThrowsError(
      try CodexQueuePolicy.enqueue(
        sessionID: "thread", notice: "notice", isExecutable: { _ in true }, run: { _, _, _, _ in throw SubprocessError.timedOut("fixture") }
      )
    ) { error in guard case SubprocessError.timedOut("fixture") = error else { return XCTFail("Wrong error: \(error)") } }
  }
}

extension CodexQueuePolicyTests {
  func testDeliveryStatePreservesEveryPersistedWireValue() throws {
    let values = ["queued", "attempted", "notified", "queue-accepted", "unavailable", "uncertain"]
    XCTAssertEqual(Set(MessageDeliveryState.allCases.map(\.rawValue)), Set(values))
    for value in values {
      let data = Data("\"\(value)\"".utf8)
      let state = try JSONDecoder().decode(MessageDeliveryState.self, from: data)
      XCTAssertEqual(try JSONEncoder().encode(state), data)
    }
  }
}
