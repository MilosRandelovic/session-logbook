import Foundation
import LogbookCore
import Security

package final class GitHubReviewRedirectPolicy: NSObject, URLSessionTaskDelegate {
  package func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (_ redirectedRequest: URLRequest?) -> Void
  ) { completionHandler(nil) }
}

package enum GitHubReviewTransport {
  package static func session() -> URLSession {
    URLSession(configuration: configuration(), delegate: GitHubReviewRedirectPolicy(), delegateQueue: nil)
  }

  package static func configuration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForResource = 20
    return configuration
  }

  package static func service(
    token: @escaping @Sendable (_ owner: String) throws -> String?,
    read: @escaping @Sendable (_ request: URLRequest) async throws -> (Data, URLResponse)
  ) -> ClaimReviewService {
    ClaimReviewService { link in
      let credential = try token(link.owner)
      return try await GitHubClaimAPI.verifiedMerge(link) { url in
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let credential { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await read(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
          let http = response as? HTTPURLResponse
          let code = http?.statusCode ?? 0
          if code == 429
            || (code == 403
              && (http?.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || http?.value(forHTTPHeaderField: "Retry-After") != nil))
          {
            throw GitHubRateLimit()
          }
          throw LogbookError.invalid("GitHub returned \(code). Check repository access in Settings → GitHub or retry later.")
        }
        return data
      }
    }
  }
}

package enum GitHubReviewCredentials {
  package static func key(_ owner: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SessionLogbook.GitHub",
      kSecAttrAccount as String: owner.lowercased(),
    ]
  }

  package static func token(owner: String, read: (_ query: [String: Any]) -> (OSStatus, Data?)) throws -> String? {
    var query = key(owner)
    query[kSecReturnData as String] = true
    let (status, bytes) = read(query)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes, let value = String(data: bytes, encoding: .utf8) else {
      throw LogbookError.invalid("Keychain could not read the GitHub token.")
    }
    return value
  }
}
