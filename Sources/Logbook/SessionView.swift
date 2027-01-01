import LogbookCore
import SwiftUI

/// What a session does in a repository, and where.
struct SessionView: View {
  let session: RepositorySession
  let repository: RepositoryEntry
  let date: Date
  let showCheckout: (_ path: String) -> Void
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(spacing: 0) {
      DetailHeader(title: session.title, subtitle: session.state(at: date), harness: session.harness) {
        if let checkout = session.claims.lazy.compactMap(\.checkout).first {
          Button(checkout == repository.path ? "Show Its Checkout" : "Show Its Worktree", systemImage: "arrow.triangle.branch") {
            showCheckout(checkout)
          }.accessibilityIdentifier("show-checkout")
        }
        if let item = session.claims.first?.item {
          Button("Message…", systemImage: "bubble.left") { openWindow.composeMessage(toHarness: item.harness, sessionID: item.sessionID) }
            .accessibilityIdentifier("message-session")
        }
      }
      Divider()
      ScrollView { VStack(alignment: .leading, spacing: 14) { ForEach(session.claims) { cards(for: $0) } }.padding(16) }
    }
  }

  @ViewBuilder private func cards(for claim: RepositorySession.Claim) -> some View {
    let item = claim.item
    let checkout = repository.checkouts.first { $0.id == claim.checkout }
    DetailCard(title: "Summary") {
      Text(item.summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(
        maxWidth: .infinity, alignment: .leading
      ).padding(.horizontal, 14).padding(.bottom, 14)
    }
    DetailCard(title: "Where It Works") {
      DetailCardRow(label: "Branch") { Text(item.branch) }
      if let checkout {
        DetailCardRow(label: checkout.id == repository.path ? "Checkout" : "Worktree") {
          Text(checkout.id == repository.path ? "Main checkout" : repository.folder(of: checkout.id))
        }
        DetailCardRow(label: "Changes") { Text(checkout.changeSummary(in: repository)) }
      } else if let path = item.worktreePath {
        DetailCardRow(label: "Worktree") { Text(repository.missingWorktree(path)) }
      }
      DetailCardRow(label: "Pull Request") { pullRequest(of: item) }
      DetailCardRow(label: "Theme") { Text(item.theme) }
    }
    DetailCard(title: "Activity") {
      ForEach(SessionActivity.list(for: item, in: checkout)) { activity in
        let age = activity.date.briefly(at: date)
        DetailCardRow(label: age.prefix(1).uppercased() + age.dropFirst()) { Text(activity.text) }
      }
    }
  }

  @ViewBuilder private func pullRequest(of item: WorkItem) -> some View {
    if let url = item.pullRequestURL.flatMap(URL.init(string:)) {
      HStack(spacing: 8) {
        Link(GitHubPullLink(item.pullRequestURL).map { "#\($0.number)" } ?? url.absoluteString, destination: url)
        if let state = item.pullRequestState { Text(state.rawValue.capitalized).foregroundStyle(.secondary) }
      }
    } else {
      Text("None yet")
    }
  }
}

/// Something that happened in a session, as far as Logbook knows.
struct SessionActivity: Identifiable, Equatable {
  let date: Date
  let text: String
  var id: String { text }

  /// The newest first.
  static func list(for item: WorkItem, in checkout: CheckoutEntry?) -> [Self] {
    var list = [
      Self(date: item.heartbeatAt, text: "Last update from the session"), Self(date: item.createdAt, text: "Registered in Logbook"),
    ]
    if let closedAt = item.closedAt { list.append(Self(date: closedAt, text: item.status == .abandoned ? "Abandoned" : "Finished")) }
    if let change = checkout?.status.latestChange { list.append(Self(date: change.modifiedAt, text: "Last changed file, \(change.path)")) }
    if let subject = checkout?.status.lastCommitSubject, let date = checkout?.status.lastCommitAt {
      list.append(Self(date: date, text: "Last commit, \(subject)"))
    }
    return list.sorted { $0.date > $1.date }
  }
}

extension RepositoryEntry {
  /// A claim’s worktree that isn’t among the checkouts. Only a repository that could be read says what became of it.
  func missingWorktree(_ path: String) -> String {
    status?.condition == .read ? "\(path.abbreviatedPath), which no longer has this branch" : path.abbreviatedPath
  }
}

extension CheckoutEntry {
  /// What is still to be committed and pushed, in words.
  func changeSummary(in repository: RepositoryEntry) -> String {
    var parts: [String] =
      switch status.changes?.count {
      case nil: ["Uncommitted files aren’t known"]
      case 0: []
      case let count?: [count == 1 ? "1 file" : "\(count) files"]
      }
    let commits: (_ count: Int) -> String = { $0 == 1 ? "1 commit" : "\($0) commits" }
    if let upstream = status.upstream, !upstream.isGone {
      if upstream.ahead > 0 { parts.append("\(commits(upstream.ahead)) to push") }
    } else if let ahead = status.aheadOfDefault, ahead > 0, let name = repository.status?.defaultBranch {
      parts.append("\(commits(ahead)) not on \(name)")
    }
    return parts.isEmpty ? "None" : parts.joined(separator: ", ")
  }
}

private struct DetailCard<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title).fontWeight(.semibold).padding(.horizontal, 14).frame(height: 40).accessibilityAddTraits(.isHeader)
      content
    }.frame(maxWidth: .infinity, alignment: .leading).overlay { RoundedRectangle(cornerRadius: 9).stroke(Color(nsColor: .separatorColor)) }
  }
}

private struct DetailCardRow<Content: View>: View {
  let label: String
  @ViewBuilder let content: Content

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(label).foregroundStyle(.secondary).frame(width: 132, alignment: .leading)
        content.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
      }.padding(.horizontal, 14).padding(.vertical, 9)
    }.accessibilityElement(children: .combine)
  }
}
