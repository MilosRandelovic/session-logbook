import Foundation
import XCTest

@testable import LogbookCore

final class RemoteAddressTests: XCTestCase {
  func testLeavesOutWhatIsSecret() {
    for (address, shown) in [
      ("https://me:token@host/a@b.git", "https://host/a@b.git"), ("HTTP://token@host:80/a", "HTTP://host:80/a"),
      ("ssh://git:secret@host/a", "ssh://git@host/a"), ("ssh://git@host/a", "ssh://git@host/a"), ("git@host:me/a.git", "git@host:me/a.git"),
      ("https://host/a@b", "https://host/a@b"), ("/folder/a@b", "/folder/a@b"),
    ] { XCTAssertEqual(RemoteAddress.withoutCredentials(address), shown) }
  }

  func testKnowsWhenTwoAddressesAreTheSame() {
    XCTAssertTrue(RemoteAddress.areSame("git@host:me/a.git", "git@host:me/a"))
    XCTAssertTrue(RemoteAddress.areSame("https://me:x@host/a/", "https://host/a.git"))
    XCTAssertFalse(RemoteAddress.areSame("git@host:me/a", "git@host-personal:me/a"))
    XCTAssertFalse(RemoteAddress.areSame("git@host:me/a", "git@host:me/A"))
  }

  func testMarksWholeWordsThatDiffer() {
    for (left, right, expected) in [
      ("git@host.com:me/a.git", "git@host.com-personal:me/a.git", ["host.com:", "host.com-personal:"]),
      ("git@host:me/a.git", "https://host/me/a.git", ["git@host:", "https://host/"]),
      ("git@host:me/a.git", "git@host:me/b.git", ["a.git", "b.git"]), ("git@host:me/a", "git@host:me/a", ["", ""]),
      ("h:a", "h:a/b", ["a", "a/b"]), ("h:me/a", "h:you/a", ["me/", "you/"]), ("", "h:a", ["", "h:a"]),
    ] {
      let ranges = RemoteAddress.differences(left, right)
      XCTAssertEqual([String(left[ranges.left]), String(right[ranges.right])], expected, "\(left) \(right)")
    }
  }

  func testReadsTheListOfRemotes() {
    let output = "fork\th:b (fetch)\nfork\th:b (push)\norigin\thttps://x:y@h/a (b) c (fetch) [blob:none]\norigin\th:other (push)\n"
    let remotes = RemoteAddress.remotes(from: output)
    XCTAssertEqual(remotes.map(\.name), ["fork", "origin"])
    XCTAssertEqual(remotes.map(\.address), ["h:b", "https://h/a (b) c"])
    XCTAssertEqual(RemoteAddress.main(of: ["fork", "origin"]), "origin")
    XCTAssertEqual(RemoteAddress.main(of: ["fork", "other"]), "fork")
    XCTAssertNil(RemoteAddress.main(of: []))
  }
}

final class RepositoryRemoteTests: XCTestCase {
  private var fixture: ReaderFixture!
  private var writer: RepositoryWriter { RepositoryWriter(runtime: fixtureRuntime) }
  private var workspaces: [WorkspaceRoot] { [fixture.workspace] }

  override func setUpWithError() throws { fixture = try ReaderFixture() }
  override func tearDown() { fixture.remove() }

  @discardableResult private func git(_ arguments: String...) throws -> String {
    String(decoding: try fixtureGit(arguments, at: fixture.repository), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
  private func set(_ address: String) throws -> UndoableChange {
    try writer.setRemote(address, at: fixture.repository.path, in: workspaces)
  }
  private func undo(_ change: UndoableChange) throws { try writer.undo(change, at: fixture.repository.path, in: workspaces) }

  func testChangesTheRemoteAndBack() throws {
    try git("remote", "add", "fork", "h:fork")
    try git("remote", "add", "origin", "https://me:secret@h/old")
    let change = try set("h:new")
    XCTAssertEqual(try git("config", "remote.origin.url"), "h:new")
    XCTAssertEqual(try git("config", "remote.fork.url"), "h:fork")
    try undo(change)
    XCTAssertEqual(try git("config", "remote.origin.url"), "https://me:secret@h/old", "With everything that was in it")
  }

  func testChangesTheOnlyRemoteWhateverItsName() throws {
    try git("remote", "add", "fork", "h:fork")
    _ = try set("h:new")
    XCTAssertEqual(try git("remote", "--verbose"), "fork\th:new (fetch)\nfork\th:new (push)")
  }

  func testAddsARemoteWhereThereIsNone() throws {
    let change = try set("h:new")
    XCTAssertEqual(try git("config", "remote.origin.url"), "h:new")
    try undo(change)
    XCTAssertEqual(try git("remote"), "")
  }

  func testRefusesWhatItCouldNotPutBack() throws {
    try git("remote", "add", "origin", "h:old")
    let change = try set("h:new")
    try git("remote", "set-url", "origin", "h:newer")
    XCTAssertThrowsError(try undo(change)) {
      XCTAssertEqual($0.localizedDescription, "origin was changed again by now, so this can’t be undone.")
    }
    try git("remote", "set-url", "--add", "origin", "h:second")
    XCTAssertThrowsError(try set("h:new")) {
      XCTAssertEqual($0.localizedDescription, "origin has several addresses. Change them in the terminal.")
    }
    try git("remote", "set-url", "--delete", "origin", "h:second")
    try git("remote", "set-url", "--push", "origin", "h:elsewhere")
    XCTAssertThrowsError(try set("h:new"), "Commits would still be pushed to the other address")
  }

  func testComparesWhatIsWrittenDownAndNotWhatGitMakesOfIt() throws {
    try git("remote", "add", "origin", "short:old")
    try git("config", "url.h:long/.insteadOf", "short:")
    let change = try set("short:new")
    try undo(change)
    XCTAssertEqual(try git("config", "remote.origin.url"), "short:old")
  }

  func testClonesIntoAFolderThatIsNotThereYet() throws {
    let path = fixture.workspace.path + "/group/copy"
    try writer.clone(fixture.repository.path, to: path, in: workspaces)
    XCTAssertEqual(try fixture.reader.changes(at: path, in: workspaces), [])
    let status = try runGitOutput(["rev-parse", "HEAD"], at: path)
    XCTAssertEqual(status, try git("rev-parse", "HEAD"))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.workspace.path + "/group"), ["copy"])
  }

  private func runGitOutput(_ arguments: [String], at path: String) throws -> String {
    String(decoding: try fixtureGit(arguments, at: URL(fileURLWithPath: path)), as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  func testACloneThatFailsLeavesNothing() throws {
    let before = try FileManager.default.contentsOfDirectory(atPath: fixture.workspace.path).sorted()
    XCTAssertThrowsError(try writer.clone(fixture.root.path + "/none", to: fixture.workspace.path + "/copy", in: workspaces)) {
      XCTAssertTrue($0.localizedDescription.contains("does not exist"), "\($0)")
    }
    XCTAssertThrowsError(try writer.clone(fixture.repository.path, to: fixture.repository.path, in: workspaces)) {
      XCTAssertEqual($0.localizedDescription, "There is something else at \(fixture.repository.path) already.")
    }
    XCTAssertThrowsError(try writer.clone(fixture.repository.path, to: fixture.root.path + "-elsewhere/copy", in: workspaces)) {
      XCTAssertTrue($0.localizedDescription.hasSuffix("isn’t in a configured workspace."), "\($0)")
    }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.workspace.path).sorted(), before)
    let group = fixture.workspace.path + "/group"
    try FileManager.default.createDirectory(atPath: group, withIntermediateDirectories: false)
    XCTAssertThrowsError(try writer.clone(fixture.root.path + "/none", to: group + "/deeper/still/copy", in: workspaces))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: group), [], "Only what it made is gone")
  }

  func testSomethingThatAppearsMeanwhileStays() throws {
    var writer = writer
    let capture = writer.capture
    let path = fixture.workspace.path + "/copy"
    writer.capture = { command in
      let result = try capture(command)
      // Nothing else keeps a folder from taking the place of an empty one.
      if command.arguments.first == "clone" { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false) }
      return result
    }
    XCTAssertThrowsError(try writer.clone(fixture.repository.path, to: path, in: workspaces))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path), [])
    XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.workspace.path).contains { $0.hasPrefix(".logbook") })
  }

  func testStoppingACloneLeavesNothing() async throws {
    var writer = writer
    let capture = writer.capture
    let started = expectation(description: "It clones")
    writer.capture = { command in
      guard command.arguments.first == "clone" else { return try capture(command) }
      try FileManager.default.createDirectory(
        at: command.directory.url.appendingPathComponent(command.arguments.last ?? ""), withIntermediateDirectories: false)
      started.fulfill()
      while true {
        try Task.checkCancellation()
        usleep(1_000)
      }
    }
    let (source, path, workspaces) = (fixture.repository.path, fixture.workspace.path + "/new/copy", workspaces)
    let clone = Task.detached { [writer] in try writer.clone(source, to: path, in: workspaces) }
    await fulfillment(of: [started], timeout: 10)
    clone.cancel()
    do {
      try await clone.value
      XCTFail("It went on")
    } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspace.path + "/new"))
  }
}
