import Foundation
import Security
import XCTest

@testable import LogbookCore
@testable import SessionLogbook

final class GitHubReviewTransportTests: XCTestCase {
  func testProductionTransportKeepsOwnerSpecificCredentialsAndAcceptHeader() async throws {
    for owner in ["org", "another"] {
      let link = try XCTUnwrap(GitHubPullLink("https://github.com/\(owner)/repo/pull/12"))
      let service = GitHubReviewTransport.service(
        token: { requested in
          XCTAssertEqual(requested, owner)
          return requested + "-fixture-token"
        },
        read: { request in
          let url = try XCTUnwrap(request.url)
          XCTAssertEqual(url.host, "api.github.com")
          XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(owner)-fixture-token")
          XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
          let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]))
          return (url.query == nil ? reviewPayload(base: owner + "/repo", headOwner: owner + "/repo") : Data("[]".utf8), response)
        })
      let result = try await service.merge(link)
      XCTAssertNotNil(result)
    }
    let publicRead = GitHubReviewTransport.service(
      token: { _ in nil },
      read: { request in
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let url = try XCTUnwrap(request.url)
        return (
          url.query == nil ? reviewPayload() : Data("[]".utf8),
          try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        )
      })
    let publicResult = try await publicRead.merge(XCTUnwrap(GitHubPullLink("https://github.com/org/repo/pull/12")))
    XCTAssertNotNil(publicResult)
  }

  func testProductionStatusPolicyRejectsFailuresAndIdentifiesRateLimits() async throws {
    let link = try XCTUnwrap(GitHubPullLink("https://github.com/org/repo/pull/12"))
    for (code, headers, limited) in [
      (302, [:], false), (401, [:], false), (404, [:], false), (403, [:], false), (429, [:], true),
      (403, ["X-RateLimit-Remaining": "0"], true), (403, ["Retry-After": "60"], true),
    ] {
      let service = GitHubReviewTransport.service(
        token: { _ in nil },
        read: { request in
          (
            reviewPayload(),
            try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: code, httpVersion: nil, headerFields: headers))
          )
        })
      do {
        _ = try await service.merge(link);
        XCTFail("Must reject \(code)")
      } catch {
        XCTAssertEqual(error is GitHubRateLimit, limited)
        XCTAssertTrue(error.localizedDescription.contains(limited ? "limit" : String(code)))
      }
    }
  }

  func testProductionCredentialLookupUsesOwnerDerivedKeyWithoutKeychainAccess() throws {
    for owner in ["Org", "Another"] {
      let token = try GitHubReviewCredentials.token(owner: owner) { query in
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "SessionLogbook.GitHub")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, owner.lowercased())
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        return (errSecSuccess, Data((owner + "-fixture-token").utf8))
      }
      XCTAssertEqual(token, owner + "-fixture-token")
    }
    XCTAssertNil(try GitHubReviewCredentials.token(owner: "org", read: { _ in (errSecItemNotFound, nil) }))
    for result in [(errSecAuthFailed, Data("token".utf8)), (errSecSuccess, nil), (errSecSuccess, Data([0xff]))] {
      XCTAssertThrowsError(try GitHubReviewCredentials.token(owner: "org", read: { _ in result })) { error in
        guard case LogbookError.invalid(let message) = error else { return XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(message, "Keychain could not read the GitHub token.")
      }
    }
  }

  func testProductionSessionPolicyDisablesStorageAndRedirects() throws {
    let session = GitHubReviewTransport.session()
    defer { session.invalidateAndCancel() }
    let configuration = session.configuration
    XCTAssertNil(configuration.urlCache)
    XCTAssertNil(configuration.httpCookieStorage)
    XCTAssertNil(configuration.urlCredentialStorage)
    XCTAssertEqual(configuration.timeoutIntervalForResource, 20)
    // No task is resumed: the delegate is exercised with process-local request/response values only.
    let url = try XCTUnwrap(URL(string: "https://api.github.com/repos/org/repo/pulls/12"))
    let task = session.dataTask(with: url)
    let response = try XCTUnwrap(
      HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://example.invalid"]))
    let called = expectation(description: "Redirect rejected")
    let policy = try XCTUnwrap(session.delegate as? GitHubReviewRedirectPolicy)
    policy.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: url)) { redirected in
      XCTAssertNil(redirected)
      called.fulfill()
    }
    wait(for: [called], timeout: 1)
  }
}
