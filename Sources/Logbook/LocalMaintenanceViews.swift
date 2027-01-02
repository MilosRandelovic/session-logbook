import AppKit
import LogbookCore
import SwiftUI

struct ThemeMaintenanceCommand {
  let title: String
  let action: @MainActor () -> Void
}

struct ThemeMaintenanceMenu: NSViewRepresentable {
  let identifier: String
  let commands: [ThemeMaintenanceCommand]

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSPopUpButton {
    let button = NSPopUpButton(frame: .zero, pullsDown: true)
    button.isBordered = false
    button.cell?.controlSize = .small
    (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
    button.setAccessibilityElement(true)
    button.setAccessibilityRole(.popUpButton)
    button.setAccessibilityLabel("Theme actions")
    button.toolTip = "Theme actions"
    return button
  }

  func updateNSView(_ button: NSPopUpButton, context: Context) {
    button.setAccessibilityIdentifier(identifier)
    let titlesChanged = context.coordinator.commands.map(\.title) != commands.map(\.title)
    context.coordinator.commands = commands
    guard titlesChanged else { return }
    let menu = NSMenu()
    menu.autoenablesItems = false
    let label = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    label.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Theme actions")
    menu.addItem(label)
    for (index, command) in commands.enumerated() {
      if index > 0 { menu.addItem(.separator()) }
      let item = NSMenuItem(title: command.title, action: #selector(Coordinator.performCommand(_:)), keyEquivalent: "")
      item.target = context.coordinator
      item.tag = index
      menu.addItem(item)
    }
    button.menu = menu
  }

  @MainActor final class Coordinator: NSObject {
    var commands: [ThemeMaintenanceCommand] = []

    @objc func performCommand(_ sender: NSMenuItem) {
      guard commands.indices.contains(sender.tag) else { return }
      commands[sender.tag].action()
    }
  }
}

struct MaintenanceActions: Sendable {
  var archivedThemes: Set<String> = []
  var showingReviewedClaims = false
  var reviewedClaim: @MainActor @Sendable (_ item: WorkItem) -> ReviewedClaim? = { _ in nil }
  var cleanup: @MainActor @Sendable (_ scope: CleanupScope) -> Void = { _ in }
  var archive: @MainActor @Sendable (_ theme: String, _ archived: Bool) -> Void = { _, _ in }
  var association: @MainActor @Sendable (_ item: WorkItem) -> CheckoutAssociation = { _ in .unknown }
}

private struct MaintenanceActionsKey: EnvironmentKey { static let defaultValue = MaintenanceActions() }

extension EnvironmentValues {
  var maintenanceActions: MaintenanceActions {
    get { self[MaintenanceActionsKey.self] }
    set { self[MaintenanceActionsKey.self] = newValue }
  }
}

struct CheckoutIndicator: View {
  let association: CheckoutAssociation
  private var symbol: String {
    switch association {
    case .worktree: "square.stack.3d.up"
    case .mainCheckout: "folder"
    case .notCheckedOut: "arrow.triangle.branch"
    case .missingWorktree: "folder.badge.questionmark"
    case .unknown: "questionmark.circle"
    }
  }
  var body: some View {
    Label(association.title, systemImage: symbol).font(.caption).foregroundStyle(.secondary).help(
      association.paths.isEmpty ? association.title : association.paths.joined(separator: "\n")
    ).accessibilityLabel(([association.title] + association.paths).joined(separator: ", "))
  }
}

private struct CleanupConfirmation {
  let presentationID: UUID
  let candidates: [LocalCleanupCandidate]
}

struct CleanupSheet: View {
  @Bindable var model: LogbookModel
  let presentation: CleanupPresentation
  @State private var selection: [String: LocalCleanupCandidate] = [:]
  @State private var expandedIgnoredIDs: Set<String> = []
  @State private var confirmation: CleanupConfirmation?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let confirmation {
        confirmationContent(confirmation)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          Text("Clean Up — \(presentation.scope.title)").font(.title2.weight(.semibold))
          Text(
            "Review local resources and their recorded owners. Nothing is selected automatically. This does not change sessions, remote branches, or PRs."
          ).font(.callout).foregroundStyle(.secondary)
        }
        Toggle(
          "Include ignored files",
          isOn: Binding(
            get: { presentation.includeIgnoredFiles },
            set: { model.cleanup.show(presentation.scope, includeIgnoredFiles: $0, discardLocalChanges: presentation.discardLocalChanges) })
        ).disabled(model.cleanup.isPreparing || model.cleanup.isExecuting || !model.cleanup.results.isEmpty).accessibilityIdentifier(
          "cleanup-include-ignored")
        Toggle(
          "Discard modified and untracked files",
          isOn: Binding(
            get: { presentation.discardLocalChanges },
            set: { model.cleanup.show(presentation.scope, includeIgnoredFiles: presentation.includeIgnoredFiles, discardLocalChanges: $0) })
        ).disabled(model.cleanup.isPreparing || model.cleanup.isExecuting || !model.cleanup.results.isEmpty).accessibilityIdentifier(
          "cleanup-discard-changes")
        if model.cleanup.isCheckingMerges { ProgressView("Checking merged PRs… Local resources remain available.").controlSize(.small) }
        if model.cleanup.isPreparing {
          ProgressView("Checking local Git state…").frame(maxWidth: .infinity, minHeight: 180)
        } else if let error = model.cleanup.error {
          Text(error).foregroundStyle(.red)
        } else if !model.cleanup.results.isEmpty {
          ScrollView {
            VStack(alignment: .leading, spacing: 14) {
              ForEach(model.cleanup.results) { result in
                VStack(alignment: .leading, spacing: 4) {
                  Label(result.title, systemImage: result.succeeded ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(
                    result.succeeded ? Color.green : Color.orange)
                  Text(result.repositoryPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                  Text(result.message).font(.caption).foregroundStyle(.secondary)
                }
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        } else if model.cleanup.candidates.isEmpty {
          ContentUnavailableView(
            "No Local Resources", systemImage: "checkmark.circle", description: Text("No matching branches or linked worktrees were found.")
          )
        } else {
          List(model.cleanup.candidates) { candidate in
            HStack(alignment: .top, spacing: 12) {
              Toggle(
                "Select \(candidate.path ?? candidate.branch ?? candidate.repositoryPath)",
                isOn: Binding(
                  get: { selection[candidate.id] != nil },
                  set: { if $0 { selection[candidate.id] = candidate } else { selection.removeValue(forKey: candidate.id) } })
              ).labelsHidden().disabled(!candidate.canSelect || model.cleanup.isExecuting).accessibilityIdentifier(
                "cleanup-select-\(candidate.id)")
              VStack(alignment: .leading, spacing: 5) {
                Label(
                  candidate.kind == .worktree ? "Remove worktree" : "Delete local branch",
                  systemImage: candidate.kind == .worktree ? "square.stack.3d.up" : "arrow.triangle.branch"
                ).font(.headline)
                Text(candidate.path ?? candidate.branch ?? candidate.repositoryPath).font(.callout.monospaced()).textSelection(.enabled)
                Text(candidate.repositoryPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let reference = candidate.baseReference { Text("Base: \(reference)").font(.caption).foregroundStyle(.secondary) }
                if candidate.owners.isEmpty {
                  Text(candidate.ownershipIsVerified ? "Unclaimed — no matching recorded owner" : "Owner association unverified").font(
                    .caption
                  ).foregroundStyle(.secondary)
                } else {
                  ForEach(candidate.owners) { owner in
                    Text("\(owner.harness.displayHarnessName) · \(owner.sessionID) · \(owner.status.displayName)").font(.caption)
                      .textSelection(.enabled)
                    HStack {
                      Text(owner.summary).lineLimit(2)
                      Text("Last activity:")
                      CalmRelativeTime(date: owner.lastActivityAt)
                    }.font(.caption).foregroundStyle(.secondary)
                  }
                }
                if !candidate.changedPaths.isEmpty {
                  Text(candidate.discardsLocalChanges ? "Local changes will be permanently discarded" : "Modified and untracked files")
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                  ScrollView {
                    LazyVStack(alignment: .leading) {
                      ForEach(Array(candidate.changedPaths.enumerated()), id: \.offset) { _, path in
                        Text(String(reflecting: path)).font(.caption.monospaced()).textSelection(.enabled)
                      }
                    }
                  }.frame(maxHeight: 120)
                }
                if !candidate.ignoredPaths.isEmpty {
                  let expanded = expandedIgnoredIDs.contains(candidate.id)
                  Button {
                    if expandedIgnoredIDs.remove(candidate.id) == nil { expandedIgnoredIDs.insert(candidate.id) }
                  } label: {
                    Label("Ignored files in this worktree", systemImage: expanded ? "chevron.down" : "chevron.right")
                  }.buttonStyle(.plain).accessibilityIdentifier("cleanup-ignored-\(candidate.id)").accessibilityValue(
                    expanded ? "Expanded" : "Collapsed")
                  if expanded {
                    ScrollView {
                      LazyVStack(alignment: .leading) {
                        ForEach(Array(candidate.ignoredPaths.enumerated()), id: \.offset) { _, path in
                          Text(String(reflecting: path)).font(.caption.monospaced()).textSelection(.enabled)
                        }
                      }
                    }.frame(maxHeight: 160)
                  }
                }
                ForEach(candidate.blockers, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                if let issue = model.cleanup.verificationIssues[candidate.id] { Text(issue).font(.caption).foregroundStyle(.orange) }
                ForEach(candidate.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
              }
            }.padding(.vertical, 5)
          }.listStyle(.inset).accessibilityIdentifier("cleanup-candidates")
        }
        Divider()
        HStack {
          Text("Local Git state is rechecked before every operation. Stop sessions using the selected resources first.").font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          if model.cleanup.isExecuting { ProgressView().controlSize(.small) }
          Button(model.cleanup.results.isEmpty ? "Cancel" : "Done") { model.cleanup.dismiss() }.keyboardShortcut(.cancelAction).disabled(
            model.cleanup.isExecuting
          ).accessibilityIdentifier("cleanup-dismiss")
          Button("Clean Up Selected…", role: .destructive) {
            confirmation = CleanupConfirmation(
              presentationID: presentation.id, candidates: model.cleanup.candidates.compactMap { selection[$0.id] })
          }.disabled(selection.isEmpty || model.cleanup.isPreparing || model.cleanup.isExecuting || !model.cleanup.results.isEmpty)
            .accessibilityIdentifier("cleanup-confirm")
        }
      }
    }.padding(24).frame(width: 760, height: 560).interactiveDismissDisabled().accessibilityElement(children: .contain)
      .accessibilityIdentifier("cleanup-sheet-\(presentation.id)").onChange(of: presentation.id) { _, _ in
        selection.removeAll()
        confirmation = nil
      }
  }

  private func confirmationContent(_ reviewed: CleanupConfirmation) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Confirm Local Cleanup").font(.title2.weight(.semibold))
      Text("Remove these selected local resources? This does not change remote branches, PRs, or session records.").font(.callout)
      if reviewed.candidates.contains(where: \.discardsLocalChanges) {
        Text(
          "Force removal permanently discards modified and untracked files in the selected worktrees, including any further edits to the listed files. This cannot be undone."
        ).foregroundStyle(.red).accessibilityIdentifier("cleanup-discard-warning")
      }
      if reviewed.candidates.contains(where: { !$0.ignoredPaths.isEmpty }) {
        Text("The listed ignored files will also be removed.").foregroundStyle(.orange).accessibilityIdentifier("cleanup-ignored-warning")
      }
      List {
        ForEach(reviewed.candidates) { candidate in
          Section {
            Label(
              candidate.kind == .worktree
                ? (candidate.discardsLocalChanges ? "Force remove worktree" : "Remove worktree") : "Delete local branch",
              systemImage: candidate.kind == .worktree ? "square.stack.3d.up" : "arrow.triangle.branch")
            if candidate.kind == .branch { Text(candidate.repositoryPath).font(.caption.monospaced()).textSelection(.enabled) }
            ForEach(Array((candidate.changedPaths + candidate.ignoredPaths).enumerated()), id: \.offset) { offset, path in
              HStack {
                Text(String(reflecting: path)).font(.caption.monospaced()).textSelection(.enabled)
                if offset >= candidate.changedPaths.count { Text("Ignored").font(.caption).foregroundStyle(.secondary) }
              }
            }
          } header: {
            Text(candidate.path ?? candidate.branch ?? candidate.repositoryPath).textSelection(.enabled)
          }
        }
      }.listStyle(.inset).accessibilityIdentifier("cleanup-confirmation-resources")
      HStack {
        Spacer()
        Button("Back") { confirmation = nil }.keyboardShortcut(.cancelAction).accessibilityIdentifier("cleanup-confirmation-back")
        Button(
          reviewed.candidates.contains(where: \.discardsLocalChanges) ? "Force Remove Selected Resources" : "Remove Selected Resources",
          role: .destructive
        ) {
          model.cleanup.execute(selected: reviewed.candidates, presentationID: reviewed.presentationID)
          confirmation = nil
        }.accessibilityIdentifier("cleanup-confirmation-remove")
      }.disabled(model.cleanup.isExecuting)
    }.accessibilityElement(children: .contain).accessibilityIdentifier("cleanup-confirmation")
  }
}
