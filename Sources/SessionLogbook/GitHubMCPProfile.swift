import Foundation
import LogbookCore

/// Owner mappings are local preferences. A claim cannot supply an executable or select an account.
package enum GitHubMCPProfile: String, CaseIterable, Sendable {
  case work, personal

  package static let preferencesKey = "gitHubMCPProfiles"
  package var title: String { self == .work ? "Work MCP" : "Personal MCP" }
  var helperName: String { "github-" + rawValue + "-mcp-headers" }

  package static func mappings(in preferences: UserDefaults) throws -> [String: String] {
    guard let value = preferences.object(forKey: preferencesKey) else { return [:] }
    guard let mappings = value as? [String: String] else { throw LogbookError.invalid("Invalid GitHub MCP account settings.") }
    return mappings
  }

  package static func token(
    owner: String, profiles: [String: String], saved: (_ owner: String) throws -> String?, headers: (_ profile: Self) throws -> Data
  ) throws -> String? {
    let owner = owner.lowercased()
    guard let value = profiles[owner] else { return try saved(owner) }
    guard let profile = Self(rawValue: value) else { throw LogbookError.invalid("Choose a GitHub account in Settings → GitHub.") }
    let message =
      "Couldn’t read credentials from \(profile.title). Check ~/.local/bin/\(profile.helperName) using the README’s GitHub setup guidance."
    let data: Data
    do { data = try headers(profile) } catch is CancellationError { throw CancellationError() } catch {
      throw LogbookError.invalid(message)
    }
    guard let fields = try? JSONDecoder().decode([String: String].self, from: data), let header = fields["Authorization"],
      header.hasPrefix("Bearer ")
    else { throw LogbookError.invalid(message) }
    let token = header.dropFirst(7)
    guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw LogbookError.invalid(message) }
    return String(token)
  }

  package func readHeaders(home: URL, capture: SubprocessCapture) throws -> Data {
    let executable = home.appendingPathComponent(".local/bin", isDirectory: true).appendingPathComponent(helperName)
    let result = try capture.run(executable: executable, arguments: [], timeout: 10, maximumOutputBytes: 16_384)
    guard result.status == 0 else { throw LogbookError.invalid("GitHub MCP header helper failed.") }
    return result.standardOutput
  }
}
