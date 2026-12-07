import Foundation

/// The only PR links the app resolves are canonical github.com pull requests.
package struct GitHubPullLink: Hashable, Sendable {
  package let owner: String
  package let repository: String
  package let number: Int

  package init?(_ text: String?) {
    guard let text, let url = URLComponents(string: text), url.scheme == "https", url.host?.lowercased() == "github.com", url.user == nil,
      url.password == nil, url.port == nil
    else { return nil }
    let fields = url.percentEncodedPath.components(separatedBy: "/")
    guard fields.count == 5, fields[0].isEmpty, Self.validName(fields[1]), Self.validName(fields[2]), fields[3] == "pull",
      let number = Int(fields[4]), number > 0, String(number) == fields[4]
    else { return nil }
    owner = fields[1].lowercased()
    repository = fields[2].lowercased()
    self.number = number
  }

  package static func validName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".."
      && name.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
  }

  package var slug: String { owner + "/" + repository }

  func matchesOrigin(_ remote: String) -> Bool {
    var path: String
    if remote.hasPrefix("git@"), let colon = remote.firstIndex(of: ":") {
      let host = String(remote[remote.index(remote.startIndex, offsetBy: 4)..<colon]).lowercased()
      guard host == "github.com" || (host.hasPrefix("github.com-") && Self.validName(host)) else { return false }
      path = String(remote[remote.index(after: colon)...])
    } else {
      guard let url = URLComponents(string: remote), ["https", "ssh"].contains(url.scheme), url.host?.lowercased() == "github.com",
        url.port == nil, url.query == nil, url.fragment == nil
      else { return false }
      path = String(url.percentEncodedPath.dropFirst())
    }
    if path.hasSuffix(".git") { path.removeLast(4) }
    return path.lowercased() == slug
  }
}

package struct ReviewedClaim: Identifiable, Sendable {
  package let item: WorkItem
  package let link: GitHubPullLink
  package let mergedHead: String
  package let localHead: String?
  package var id: String { item.id }
  package init(item: WorkItem, link: GitHubPullLink, mergedHead: String, localHead: String?) {
    self.item = item
    self.link = link
    self.mergedHead = mergedHead
    self.localHead = localHead
  }
}

extension WorkItem {
  package func matchesReviewedClaim(_ other: WorkItem) -> Bool {
    // Display titles can be inferred, and observed activity is never persisted.
    var a = self
    var b = other
    a.sessionTitle = nil
    b.sessionTitle = nil
    a.observedActivityAt = nil
    b.observedActivityAt = nil
    return a == b && sessionID.utf8.elementsEqual(other.sessionID.utf8) && branch.utf8.elementsEqual(other.branch.utf8)
      && harness.utf8.elementsEqual(other.harness.utf8) && repositoryPath.utf8.elementsEqual(other.repositoryPath.utf8)
      && worktreePath.map { Data($0.utf8) } == other.worktreePath.map { Data($0.utf8) }
  }
}
