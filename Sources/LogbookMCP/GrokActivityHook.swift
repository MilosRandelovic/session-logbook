import Foundation
import LogbookCore

package enum GrokActivityHook {
  package static let maximumInputBytes = 64 * 1_024

  package static func readInput(readChunk: (_ maximumCount: Int) throws -> Data?) throws -> Data {
    var input = Data()
    while let chunk = try readChunk(4_096), !chunk.isEmpty {
      input.append(chunk)
      guard input.count <= maximumInputBytes else { throw LogbookError.invalid("Grok hook input exceeded the read limit") }
    }
    return input
  }

  private struct Event: Decodable {
    let sessionId: String?
    let cwd: String?
  }

  package static func observe(input: Data, environment: [String: String], store: LogbookStore, configuration: ConfigurationStore) throws
    -> [WorkItem]
  {
    guard input.count <= maximumInputBytes else { throw LogbookError.invalid("Grok hook input exceeded the read limit") }
    let event = try JSONDecoder().decode(Event.self, from: input)
    guard let sessionID = environment["GROK_SESSION_ID"] ?? event.sessionId, !sessionID.isEmpty,
      let directory = event.cwd ?? environment["GROK_WORKSPACE_ROOT"], directory.hasPrefix("/"), !directory.utf8.contains(0)
    else { throw LogbookError.invalid("Grok hook requires a session ID and absolute working directory") }
    return try store.observeActivity(sessionID: sessionID, harness: "grok", workingDirectory: directory, loading: configuration)
  }
}
