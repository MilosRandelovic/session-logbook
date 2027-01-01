import Foundation
import XCTest

@testable import LogbookCore

final class CheckRunnerTests: XCTestCase {
  private var fixture: ReaderFixture!
  private let output = CheckOutput()

  override func setUpWithError() throws { fixture = try ReaderFixture() }
  override func tearDown() { fixture.remove() }

  private func run(_ command: String) throws -> Int32 {
    try CheckRunner(runtime: fixtureRuntime, shell: fixtureShell(besides: fixture.repository)).run(
      command, at: fixture.repository.path, in: [fixture.workspace], output: output)
  }

  func testRunsInTheCheckoutAndKeepsWhatIsPrintedInOrder() throws {
    XCTAssertEqual(try run("echo one; echo two >&2; echo three; pwd; exit 3"), 3)
    let lines = output.contents.text.split(separator: "\n").map(String.init)
    XCTAssertEqual(lines.prefix(3), ["one", "two", "three"])
    XCTAssertEqual(lines.last.map(canonicalWorkspacePath), canonicalWorkspacePath(fixture.repository.path))
    XCTAssertFalse(output.contents.isCut)
    XCTAssertEqual(try run("cat"), 0, "There is nobody to type anything, and the input says so")
  }

  func testStartsTheShellAsALoginShell() throws {
    let shell = fixture.root.appendingPathComponent("shell")
    try Data("#!/bin/sh\nprintf '%s|' \"$@\"\n".utf8).write(to: shell)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
    _ = try CheckRunner(runtime: fixtureRuntime, shell: shell).run(
      "make test", at: fixture.repository.path, in: [fixture.workspace], output: output)
    XCTAssertEqual(output.contents.text, "-l|-c|make test|", "Only then does it read where the user’s programs are")
  }

  func testRefusesAFolderOutsideTheWorkspaces() throws {
    let runner = CheckRunner(runtime: fixtureRuntime, shell: fixtureShell(besides: fixture.repository))
    assertRefuses("isn’t in a configured workspace", try runner.run("true", at: fixture.repository.path, in: [], output: output))
  }

  func testDoesNotWaitForWhatStaysInTheBackground() throws {
    XCTAssertEqual(try run("while :; do sleep 1; done & echo $!"), 0)
    let pid = try XCTUnwrap(pid_t(output.contents.text.trimmingCharacters(in: .newlines)))
    XCTAssertEqual(kill(pid, SIGKILL), 0, "It was still running")
  }

  func testStoppingEndsEverythingItStarted() async throws {
    let (fixture, output) = (try XCTUnwrap(fixture), output)
    let task = Task.detached {
      try CheckRunner(runtime: fixtureRuntime, shell: fixtureShell(besides: fixture.repository)).run(
        "sleep 300 & echo $!; wait; echo late", at: fixture.repository.path, in: [fixture.workspace], output: output)
    }
    try await waitUntil { output.contents.text.hasSuffix("\n") }
    let pid = try XCTUnwrap(pid_t(output.contents.text.trimmingCharacters(in: .newlines)))
    XCTAssertEqual(kill(pid, 0), 0)
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("It was stopped")
    } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    try await waitUntil { kill(pid, 0) != 0 }
    XCTAssertFalse(output.contents.text.contains("late"))
  }

  func testStoppingAlsoEndsWhatIgnoresIt() async throws {
    let (fixture, output) = (try XCTUnwrap(fixture), output)
    let task = Task.detached {
      try CheckRunner(runtime: fixtureRuntime, shell: fixtureShell(besides: fixture.repository)).run(
        "sh -c 'trap \"\" TERM; echo $$; while :; do sleep 1; done' & wait", at: fixture.repository.path, in: [fixture.workspace],
        output: output)
    }
    try await waitUntil { output.contents.text.hasSuffix("\n") }
    let pid = try XCTUnwrap(pid_t(output.contents.text.trimmingCharacters(in: .newlines)))
    defer { kill(pid, SIGKILL) }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("It was stopped")
    } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    try await waitUntil { kill(pid, 0) != 0 }
  }

  func testWhatTakesTooLongCanClearUpBeforeItEnds() throws {
    let output = output
    let runner = CheckRunner(runtime: fixtureRuntime, shell: fixtureShell(besides: fixture.repository), timeLimit: .seconds(1)) {
      // The command says so once it would notice its end.
      let start = ContinuousClock.now
      while !output.contents.text.hasSuffix("\n") {
        guard start.duration(to: .now) < .seconds(60) else { throw LogbookError.invalid("The command said nothing") }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }
    let command = "trap 'echo cleared up; exit' TERM; echo $$; while :; do sleep 0.1; done"
    XCTAssertThrowsError(try runner.run(command, at: fixture.repository.path, in: [fixture.workspace], output: output)) {
      XCTAssertEqual($0.localizedDescription, "It took longer than 1 second, so Logbook ended it")
    }
    let lines = output.contents.text.split(separator: "\n")
    XCTAssertEqual(lines.last, "cleared up")
    XCTAssertEqual(kill(try XCTUnwrap(lines.first.flatMap { pid_t($0) }), 0), -1, "It is gone")
  }

  func testKeepsTheEndOfALongOutput() {
    let line = String(repeating: "x", count: 99) + "\n"
    for _ in 0..<40 { output.append(Data(String(repeating: line, count: 1_000).utf8)) }
    output.append(Data("the end\n".utf8))
    let (text, isCut) = output.contents
    XCTAssertTrue(isCut)
    XCTAssertTrue(text.hasSuffix(line + "the end\n"))
    XCTAssertTrue(text.hasPrefix(line), "It begins with a whole line")
    XCTAssertLessThanOrEqual(text.utf8.count, CheckOutput.limit)
    XCTAssertGreaterThan(text.utf8.count, CheckOutput.limit - 200)
  }

  func testLeavesOutWhatOnlyATerminalUnderstands() {
    let escape = "\u{1B}"
    XCTAssertEqual(
      CheckOutput.plain("\(escape)[1;31merror:\(escape)[0m a\r\n10%\r50%\r100%\n\(escape)]0;title\u{7}b\r\n\n"), "error: a\n100%\nb\n\n")
    XCTAssertEqual(CheckOutput.plain("a [1;31m b"), "a [1;31m b")
    XCTAssertEqual(CheckOutput.plain("a\0b"), "ab", "No message could carry it")
  }
}
