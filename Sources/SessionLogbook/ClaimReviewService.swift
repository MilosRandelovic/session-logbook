import Foundation
import LogbookCore

package struct GitHubRateLimit: LocalizedError {
  package init() {}
  package var errorDescription: String? { "GitHub’s request limit was reached. Try again after the limit resets." }
}

package struct VerifiedMerge: Sendable, Equatable {
  package let branch: String
  package let head: String
  package let mergedAt: Date

  package init(branch: String, head: String, mergedAt: Date) {
    self.branch = branch
    self.head = head
    self.mergedAt = mergedAt
  }
}

package struct ClaimReviewService: Sendable {
  enum Purpose { case completion, cleanup }
  package var merge: @Sendable (_ link: GitHubPullLink) async throws -> VerifiedMerge?
  package init(merge: @escaping @Sendable (_ link: GitHubPullLink) async throws -> VerifiedMerge?) { self.merge = merge }

  struct Report: Sendable {
    var rows: [String: ReviewedClaim] = [:]
    var issues: [String: String] = [:]
  }

  func check(items: [WorkItem], workspaces: [WorkspaceRoot], maintenance: LocalGitMaintenance, purpose: Purpose = .completion) async throws
    -> Report
  {
    var report = Report()
    var checked: [GitHubPullLink: Result<VerifiedMerge?, Error>] = [:]
    var limitedOwners = Set<String>()
    for item in items {
      try Task.checkCancellation()
      guard purpose == .cleanup || item.status.isOpen, let link = GitHubPullLink(item.pullRequestURL) else { continue }
      let local: String?
      do {
        local = try await ownedBackgroundTask { try maintenance.reviewedLocalHead(item: item, link: link, workspaces: workspaces) }
      } catch is CancellationError { throw CancellationError() } catch {
        report.issues[item.id] = error.localizedDescription
        continue
      }
      if limitedOwners.contains(link.owner) {
        report.issues[item.id] = GitHubRateLimit().localizedDescription
        continue
      }
      if checked[link] == nil {
        do { checked[link] = .success(try await merge(link)) } catch is CancellationError { throw CancellationError() } catch {
          checked[link] = .failure(error)
          if error is GitHubRateLimit { limitedOwners.insert(link.owner) }
        }
      }
      switch checked[link] {
      case .success(let result):
        guard let result, result.branch.utf8.elementsEqual(item.branch.utf8), local == nil || local == result.head,
          purpose == .cleanup || (item.harnessActivityAt.map({ $0 <= result.mergedAt }) ?? true)
        else { continue }
        report.rows[item.id] = ReviewedClaim(item: item, link: link, mergedHead: result.head, localHead: local)
      case .failure(let error): report.issues[item.id] = error.localizedDescription
      case nil: break
      }
    }
    try Task.checkCancellation()
    return report
  }
}
