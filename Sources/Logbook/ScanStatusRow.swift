import LogbookCore
import SwiftUI

/// How the last scan went, at the foot of a sidebar. What went wrong in it is one click away.
struct ScanStatusRow<Trailing: View>: View {
  let model: LogbookModel
  @ViewBuilder let trailing: Trailing
  @State private var showsDetails = false

  var body: some View {
    let status = model.sidebarScanStatus
    if status.hasDetails {
      Button {
        showsDetails = true
      } label: {
        label(status)
      }.buttonStyle(.plain).pointingHandCursor().help(status.help).accessibilityIdentifier("sidebar-scan-status").accessibilityHint(
        "Show scan details. \(status.help)"
      ).popover(isPresented: $showsDetails, arrowEdge: .top) {
        ScanDiagnosticsView(issues: model.currentScanIssues, workspaces: model.workspaces) {
          showsDetails = false
          model.reloadScan()
        }
      }
    } else {
      label(status).help(status.help).accessibilityIdentifier("sidebar-scan-status")
    }
  }

  private func label(_ status: SidebarScanStatus) -> some View {
    HStack(spacing: 8) {
      Circle().fill(status.color).frame(width: 7, height: 7)
      Text(status.title).font(.caption).foregroundStyle(.secondary)
      if status.hasDetails { Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary) }
      Spacer()
      trailing
    }.padding(.horizontal, 14).padding(.vertical, 10).contentShape(Rectangle()).accessibilityElement(children: .combine)
  }
}

/// The status at the foot of a sidebar that only has one while something is wrong with what the window shows.
struct ScanProblemRow: View {
  let model: LogbookModel

  var body: some View {
    if model.sidebarScanStatus.isProblem {
      Divider()
      ScanStatusRow(model: model) {}
    }
  }
}

extension SidebarScanStatus {
  /// What a repository shows can be old or incomplete. Limited activity only concerns what sessions did.
  var isProblem: Bool {
    switch self {
    case .incomplete, .storageError, .configurationError: true
    case .unconfigured, .ready, .scanning, .activityLimited: false
    }
  }

  fileprivate var hasDetails: Bool {
    switch self {
    case .incomplete, .activityLimited: true
    case .unconfigured, .ready, .scanning, .storageError, .configurationError: false
    }
  }

  fileprivate var color: Color {
    switch self {
    case .unconfigured: .secondary
    case .ready: .green
    case .scanning: .blue
    case .incomplete, .activityLimited: .orange
    case .storageError, .configurationError: .red
    }
  }
}
