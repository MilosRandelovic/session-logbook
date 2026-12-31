import Foundation

package enum CodexQueuePolicy {
  package static func executable(isExecutable: (_ path: String) -> Bool) -> URL? {
    ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"].first(where: isExecutable).map { URL(fileURLWithPath: $0) }
  }

  package static func enqueue(
    sessionID: String, notice: String, isExecutable: (_ path: String) -> Bool,
    run: (_ executable: URL, _ arguments: [String], _ timeout: TimeInterval, _ maximumOutputBytes: Int) throws -> Int32
  ) throws -> Bool {
    guard let executable = executable(isExecutable: isExecutable) else { return false }
    return try run(executable, ["queue", "--thread", sessionID, "--message", notice, "--resume"], 10, 16 * 1_024) == 0
  }
}
