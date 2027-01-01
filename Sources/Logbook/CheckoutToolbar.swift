import LogbookCore
import SwiftUI

/// What the toolbar of a checkout has: first what is done with its commits, then what is done with branches and changes.
struct CheckoutTools: Equatable {
  enum Tool: Hashable {
    case commit
    case pull
    /// How many commits it would send.
    case push(Int)
    case publish(Int)
    case fetch
    /// Gets what is new on the default branch.
    case update
    case branch
    case merge
    case stash
    case cleanUp

    /// Whether this button, or the form that it opens, starts the action.
    func starts(_ action: CheckoutAction) -> Bool {
      switch (self, action) {
      case (.commit, .commit), (.pull, .pull), (.push, .push), (.publish, .push), (.fetch, .fetch), (.update, .update),
        (.branch, .createBranch), (.branch, .checkOut), (.merge, .merge), (.stash, .stash):
        true
      default: false
      }
    }
  }

  let exchange: [Tool]
  let arrangement: [Tool]

  init(of checkout: CheckoutEntry, in repository: RepositoryEntry) {
    let status = checkout.status
    let cleanUp: [Tool] = checkout.id == repository.path ? [] : [.cleanUp]
    guard status.location == .inWorkspace else {
      (exchange, arrangement) = ([], cleanUp)
      return
    }
    let hasRemote = repository.status?.remotes?.isEmpty == false
    exchange =
      if let upstream = status.upstream, !upstream.isGone { [.commit, .pull, .push(upstream.ahead), .fetch] } else if !hasRemote {
        [.commit]
      } else if status.branch == nil || !status.hasCommits { [.commit, .fetch] } else if repository.isDefaultBranch(status.branch) {
        [.commit, .publish(0), .fetch]
      } else { [.commit, .update, .publish(status.aheadOfDefault ?? 0)] }
    guard status.hasCommits else {
      arrangement = cleanUp
      return
    }
    arrangement = (checkout.id == repository.path ? [.branch] : []) + (status.branch == nil ? [] : [.merge]) + [.stash] + cleanUp
  }
}

/// The actions for a checkout, above everything that is shown of it.
struct CheckoutToolbar: View {
  let model: LogbookModel
  let browser: RepositoryBrowser
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let checkout: CheckoutEntry
  @State private var isBranching = false
  @State private var isStashing = false

  private var tools: CheckoutTools { CheckoutTools(of: checkout, in: repository) }
  private var state: CheckoutEditor.Checkout { editor[checkout.id] }
  private var settings: LogbookConfiguration.Settings { model.settings(of: repository) }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      row(showsTitles: true)
      row(showsTitles: false)
    }
  }

  private func row(showsTitles: Bool) -> some View {
    HStack(spacing: showsTitles ? 4 : 0) {
      ForEach(tools.exchange, id: \.self) { button($0, showsTitles) }
      if !tools.exchange.isEmpty, !tools.arrangement.isEmpty { Divider().frame(height: 28).padding(.horizontal, 6) }
      ForEach(tools.arrangement, id: \.self) { button($0, showsTitles) }
    }
  }

  @ViewBuilder private func button(_ tool: CheckoutTools.Tool, _ showsTitle: Bool) -> some View {
    switch tool {
    case .commit:
      self.button(tool, "Commit", "smallcircle.filled.circle", "Look at what is changed, and commit it", showsTitle) {
        browser.section = .changes
      }
    case .pull: self.button(tool, "Pull", "arrow.down", "Get the newer commits of \(upstreamName)", showsTitle) { perform(.pull) }
    case .push(let count):
      self.button(tool, "Push", "arrow.up", "Send the commits to \(upstreamName)", count: count, showsTitle) {
        request(.push(checkout.status.branch ?? "", to: upstreamName))
      }
    case .publish(let count):
      self.button(tool, "Publish", "arrow.up", "Put this branch on the remote", count: count, showsTitle) {
        request(.push(checkout.status.branch ?? "", to: nil))
      }
    case .fetch:
      self.button(tool, "Fetch", "arrow.triangle.2.circlepath", "Find out what is new on the remotes", showsTitle) { perform(.fetch) }
    case .update:
      self.button(tool, "Update", "arrow.triangle.2.circlepath", "Get what is new on \(repository.status?.defaultBranch ?? "")", showsTitle)
      { perform(.update) }
    case .branch:
      self.button(tool, "Branch", "arrow.triangle.branch", "Make a new branch", showsTitle) { isBranching = true }.popover(
        isPresented: $isBranching, arrowEdge: .bottom
      ) {
        NewBranchForm(browser: browser, editor: editor, repository: repository, checkout: checkout, settings: settings, model: model) {
          isBranching = false
        }
      }
    case .merge:
      self.button(tool, "Merge", "arrow.triangle.merge", "Merge another branch into this one", showsTitle) {
        editor[checkout.id].merge = repository.isDefaultBranch(checkout.status.branch) ? .anyBranch : .defaultBranch
      }
    case .stash:
      self.button(tool, "Stash", "tray.and.arrow.down", "Put all changes aside", showsTitle) { isStashing = true }.disabled(
        checkout.status.changes?.count == 0 || isMerging
      ).popover(isPresented: $isStashing, arrowEdge: .bottom) {
        StashForm { message in
          isStashing = false
          if let message { perform(.stash(message)) }
        }
      }
    case .cleanUp:
      self.button(tool, "Clean Up", "trash", "Remove this worktree and its branch", showsTitle) {
        model.showCleanup(of: checkout, in: repository)
      }
    }
  }

  /// Git would forget what is being merged.
  private var isMerging: Bool { browser.uncommitted.contents.value(for: .workingTree(checkout.id))?.isMergedByGit == true }
  private var upstreamName: String { checkout.status.upstream?.name ?? "the remote" }
  private func perform(_ action: CheckoutAction) { editor.perform(action, in: checkout.id, of: model.workspaces) }
  private func request(_ action: CheckoutAction) {
    editor.request(action, onProtected: settings.protectedBranch(of: checkout), in: checkout.id, of: model.workspaces)
  }

  private func button(
    _ tool: CheckoutTools.Tool, _ title: String, _ symbol: String, _ explanation: String, count: Int = 0, _ showsTitle: Bool,
    action: @escaping () -> Void
  ) -> some View {
    let isStarting = if case .action(let action) = state.work { tool.starts(action) } else { false }
    return Button(action: action) {
      VStack(spacing: 3) {
        ZStack { if isStarting { ProgressView().controlSize(.mini) } else { Image(systemName: symbol).font(.system(size: 15)) } }.frame(
          height: 18)
        if showsTitle {
          HStack(spacing: 4) {
            Text(title)
            if count > 0 { Text("\(count)").fontWeight(.semibold).foregroundStyle(.orange) }
          }.font(.caption)
        }
      }.frame(minWidth: showsTitle ? 46 : 30, minHeight: 40).contentShape(Rectangle())
    }.buttonStyle(.borderless).foregroundStyle(.primary).disabled(state.isWorking).help(explanation).accessibilityLabel(title)
      .accessibilityValue(count > 0 ? count.counted("commit") : "").accessibilityIdentifier(
        "tool-" + title.lowercased().replacingOccurrences(of: " ", with: "-"))
  }
}

extension LogbookConfiguration.Settings {
  /// The name of its branch when that is a protected one.
  func protectedBranch(of checkout: CheckoutEntry) -> String? { isProtected(checkout.status.branch) ? checkout.status.branch : nil }
}

private struct StashForm: View {
  /// Called with the message, or with nil to leave everything as it is.
  let finish: (_ message: String?) -> Void
  @State private var message = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Put changes aside").font(.headline)
      TextField("What they are for", text: $message).textFieldStyle(.roundedBorder).onSubmit { finish(message) }.accessibilityIdentifier(
        "stash-message")
      Text("All of them, also new files. They are under Stashes until you apply or delete them.").font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
        Button("Stash") { finish(message) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).accessibilityIdentifier(
          "stash")
      }
    }.padding(18).frame(width: 360)
  }
}
