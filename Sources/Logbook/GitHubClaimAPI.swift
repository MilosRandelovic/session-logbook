import Foundation
import LogbookCore

private struct GitHubPull: Decodable {
  struct Ref: Decodable {
    struct Repo: Decodable { let fullName: String }
    let ref: String
    let sha: String
    let repo: Repo?
  }
  let number: Int
  let mergedAt: Date?
  let head: Ref
  let base: Ref
}

package enum GitHubClaimAPI {
  package static func verifiedMerge(_ link: GitHubPullLink, read: @Sendable (_ url: URL) async throws -> Data) async throws
    -> VerifiedMerge?
  {
    let api = URL(string: "https://api.github.com/repos/\(link.slug)/pulls")!
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    let pr = try decoder.decode(GitHubPull.self, from: await read(api.appendingPathComponent(String(link.number))))
    guard pr.number == link.number, let mergedAt = pr.mergedAt, pr.base.repo?.fullName.lowercased() == link.slug,
      pr.head.repo?.fullName.lowercased() == link.slug, pr.head.sha.utf8.count == 40,
      pr.head.sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    var query = URLComponents(url: api, resolvingAgainstBaseURL: false)!
    query.queryItems = [
      URLQueryItem(name: "state", value: "open"), URLQueryItem(name: "per_page", value: "1"),
      URLQueryItem(name: "head", value: link.owner + ":" + pr.head.ref),
    ]
    query.percentEncodedQuery = query.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    guard try decoder.decode([GitHubPull].self, from: await read(query.url!)).isEmpty else { return nil }
    return VerifiedMerge(branch: pr.head.ref, head: pr.head.sha, mergedAt: mergedAt)
  }
}
