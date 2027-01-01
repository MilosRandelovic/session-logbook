import LogbookCore
import SwiftUI

/// Asks which remote a repository should have when it is not the one in the configuration.
struct RemoteQuestion: View {
  let repository: RepositoryEntry
  let difference: RepositoryEntry.RemoteDifference
  let workspace: String
  let isBusy: Bool
  let keep: () -> Void
  /// Gives the repository the address that the configuration has.
  let change: (_ address: String) -> Void
  let postpone: () -> Void

  private var address: String? { if case .address(let address) = difference.decision.remote { address } else { nil } }

  var body: some View {
    let (current, configured) = (difference.current, address.map(RemoteAddress.withoutCredentials))
    let marks = current.flatMap { current in configured.map { RemoteAddress.differences(current, $0) } }
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
        Text("Which remote should \(repository.name) use?").fontWeight(.semibold).accessibilityIdentifier("remote-question")
        Spacer()
        Button("Decide Later", action: postpone).buttonStyle(.link).accessibilityIdentifier("remote-later")
      }
      // As tall as each other, whichever address takes more lines.
      HStack(spacing: 12) {
        card(
          "What it uses now", address: current, mark: marks?.left,
          note: current == nil ? "Saves that this repository has none." : "Saves it as an exception for this repository.",
          identifier: "remote-current"
        ) { Button("Keep This", action: keep).buttonStyle(.borderedProminent).accessibilityIdentifier("remote-keep") }
        card(
          difference.decision.isForWorkspace ? "What \(workspace) repositories use" : "What config.yml says", address: configured,
          mark: marks?.right,
          note: configured == nil
            ? "To take the remote away, use Git."
            : current == nil ? "Adds the remote to this repository." : "Changes the remote in this repository.",
          identifier: "remote-configured"
        ) { if let address { Button(current == nil ? "Add" : "Switch") { change(address) }.accessibilityIdentifier("remote-switch") } }
      }.fixedSize(horizontal: false, vertical: true).disabled(isBusy)
    }.padding(.horizontal, 16).padding(.vertical, 12)
  }

  private func card<Action: View>(
    _ title: String, address: String?, mark: Range<String.Index>?, note: String, identifier: String, @ViewBuilder action: () -> Action
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).fontWeight(.medium)
      Text(address.map { marked($0, mark) } ?? AttributedString("No remote")).font(.callout.monospaced()).textSelection(.enabled)
        .accessibilityIdentifier(identifier)
      Spacer(minLength: 0)
      HStack {
        Text(note).font(.callout).foregroundStyle(.secondary)
        Spacer(minLength: 8)
        action().fixedSize()
      }
    }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(
      Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9)
    ).overlay { RoundedRectangle(cornerRadius: 9).stroke(Color(nsColor: .separatorColor)) }
  }

  private func marked(_ address: String, _ mark: Range<String.Index>?) -> AttributedString {
    var text = AttributedString(address)
    guard let mark, let range = Range(mark, in: text) else { return text }
    text[range].backgroundColor = .orange.opacity(0.22)
    text[range].font = .callout.monospaced().weight(.semibold)
    return text
  }
}

/// A listed repository that isn’t on this Mac, and the ways to change that.
struct MissingRepositoryView: View {
  let model: LogbookModel
  let editor: CheckoutEditor
  let repository: RepositoryEntry
  let workspace: WorkspaceRoot

  var body: some View {
    let state = editor[repository.path]
    VStack(spacing: 14) {
      Image(systemName: "icloud.and.arrow.down").font(.system(size: 28)).foregroundStyle(Color.accentColor).frame(width: 64, height: 64)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 16)).accessibilityHidden(true)
      Text("\(repository.name) isn’t on this Mac").font(.title2.weight(.semibold)).accessibilityIdentifier("missing-repository")
      Text(explanation).foregroundStyle(.secondary).multilineTextAlignment(.center)
      if let address = repository.cloneAddress {
        Text(RemoteAddress.withoutCredentials(address)).font(.callout.monospaced()).textSelection(.enabled)
      }
      if state.isWorking {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small)
          Text("Cloning…").accessibilityIdentifier("cloning")
          Button("Cancel") { editor.cancelClone(to: repository.path) }.accessibilityIdentifier("cancel-clone")
        }
      } else if state.announcement != nil, model.isDiscovering {
        // It is there by now, and this scan finds it.
        ProgressView("Reading it…").controlSize(.small)
      } else {
        HStack(spacing: 10) {
          if let address = repository.cloneAddress {
            Button("Clone") { editor.clone(address, to: repository.path, of: model.workspaces) }.buttonStyle(.borderedProminent)
              .accessibilityIdentifier("clone")
          }
          Button("Find It on This Mac…", action: find).accessibilityIdentifier("find-repository")
          Button("Remove from \(workspace.name)") { model.removeRepository(repository) }.accessibilityIdentifier("remove-repository")
        }
      }
      if let failure = state.failure { FailureNote(text: failure) { editor.dismissFailure(in: repository.path) }.frame(maxWidth: 520) }
    }.padding(24).frame(maxWidth: 560).frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var explanation: String {
    let place = "It belongs to your \(workspace.name) workspace"
    return repository.cloneAddress == nil
      ? "\(place), but config.yml doesn’t say where it can be cloned from."
      : "\(place), so it can be cloned to \(repository.path.abbreviatedPath)."
  }

  private func find() {
    let folders = chooseFolders(
      title: "Find \(repository.name)", message: "Choose the folder of \(repository.name) inside \(workspace.path.abbreviatedPath).",
      prompt: "Choose", allowsSeveral: false)
    if let folder = folders?.first { model.relocate(repository, to: folder) }
  }
}
