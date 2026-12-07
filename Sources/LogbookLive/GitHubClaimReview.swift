import Foundation
import LogbookCore
import Security
import SessionLogbook

extension LiveDependencies {
  package static func setGitHubToken(owner: String, token: String) throws {
    guard GitHubPullLink.validName(owner) else { throw LogbookError.invalid("Enter a GitHub organization or username.") }
    let key = GitHubReviewCredentials.key(owner)
    let status: OSStatus
    if token.isEmpty {
      status = SecItemDelete(key as CFDictionary)
    } else {
      let value = [kSecValueData as String: Data(token.utf8)]
      let update = SecItemUpdate(key as CFDictionary, value as CFDictionary)
      status = update == errSecItemNotFound ? SecItemAdd(key.merging(value) { _, new in new } as CFDictionary, nil) : update
    }
    guard status == errSecSuccess || (token.isEmpty && status == errSecItemNotFound) else {
      throw LogbookError.invalid("Keychain could not save this change (\(status)).")
    }
  }

  private static func gitHubToken(owner: String) throws -> String? {
    try GitHubReviewCredentials.token(owner: owner) { query in
      var data: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &data)
      return (status, data as? Data)
    }
  }

  static var claimReviewService: ClaimReviewService {
    let session = GitHubReviewTransport.session()
    let home = FileManager.default.homeDirectoryForCurrentUser
    let capture = SubprocessCapture(runtime: runtime, environment: ["PATH": "/usr/bin:/bin", "HOME": home.path, "PYTHONNOUSERSITE": "1"])
    return GitHubReviewTransport.service(
      token: { owner in
        let profiles = try GitHubMCPProfile.mappings(in: preferences)
        return try GitHubMCPProfile.token(owner: owner, profiles: profiles, saved: gitHubToken(owner:)) { profile in
          try profile.readHeaders(home: home, capture: capture)
        }
      }, read: { try await session.data(for: $0) })
  }
}
