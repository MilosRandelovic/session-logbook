import Foundation
import XCTest

@testable import LogbookCore

final class GitOutputTests: XCTestCase {
  func testBothLineOverloadsPreserveLiteralBytesAndRemoveOnlyOneTerminalLF() throws {
    let cases: [(input: String, expected: String)] = [
      ("", ""), ("\n", ""), ("\n\n", "\n"), ("record", "record"), ("record\n\n", "record\n"),
      ("\u{0085}\u{2028}\rrecord\r\u{0085}\u{2028}", "\u{0085}\u{2028}\rrecord\r\u{0085}\u{2028}"),
      ("\u{0085}\u{2028}\rrecord\r\u{0085}\u{2028}\n", "\u{0085}\u{2028}\rrecord\r\u{0085}\u{2028}"), ("café🍎\r\n", "café🍎\r"),
      ("café🍎", "café🍎"), ("record\nnext", "record\nnext"), ("record\nnext\n", "record\nnext"),
    ]
    for sample in cases {
      XCTAssertEqual(
        Data(GitOutput.line(from: sample.input).utf8), Data(sample.expected.utf8), "String framing: \(sample.input.debugDescription)")
      let decoded = try XCTUnwrap(GitOutput.line(from: Data(sample.input.utf8)))
      XCTAssertEqual(Data(decoded.utf8), Data(sample.expected.utf8), "Data framing: \(sample.input.debugDescription)")
    }
  }

  func testDataLineRefusesMalformedUTF8WithAndWithoutTerminalLF() {
    for bytes: [UInt8] in [[0xff], [0xc3], [0xc3, 0x28], [0xff, 0x0a], [0xc3, 0x0a]] {
      XCTAssertNil(GitOutput.line(from: Data(bytes)), "Malformed UTF8 must be refused: \(bytes)")
    }
  }
}
