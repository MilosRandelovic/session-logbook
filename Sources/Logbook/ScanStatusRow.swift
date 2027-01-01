import LogbookCore
import SwiftUI

/// How the last scan went, at the foot of a sidebar. What went wrong in it is one click away, also while the next one runs.
struct ScanStatusRow<Trailing: View>: View {
  let model: LogbookModel
  let status: SidebarScanStatus
  @ViewBuilder let trailing: Trailing
  @State private var showsDetails = false

  private var hasDetails: Bool { model.lastScanStatus.hasDetails }

  var body: some View {
    if hasDetails {
      Button {
        showsDetails = true
      } label: {
        label
      }.buttonStyle(.plain).pointingHandCursor().help(status.help).accessibilityIdentifier("sidebar-scan-status").accessibilityHint(
        "Show scan details. \(status.help)"
      ).popover(isPresented: $showsDetails, arrowEdge: .top) {
        ScanDiagnosticsView(issues: model.currentScanIssues, workspaces: model.workspaces, isScanning: model.isDiscovering) {
          showsDetails = false
          model.reloadScan()
        }
      }
    } else {
      label.help(status.help).accessibilityIdentifier("sidebar-scan-status")
    }
  }

  private var label: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Circle().fill(status.color).frame(width: 7, height: 7)
        Text(status.title).font(.caption).foregroundStyle(.secondary)
        if hasDetails { Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary) }
        Spacer()
        trailing
      }
      if let error = status.error { Text(error).font(.caption).lineLimit(4).fixedSize(horizontal: false, vertical: true) }
    }.padding(.horizontal, 14).padding(.vertical, 10).contentShape(Rectangle()).accessibilityElement(children: .combine)
  }
}

/// The status at the foot of a sidebar that only has one while something is wrong with what the window shows.
struct ScanProblemRow: View {
  let model: LogbookModel

  var body: some View {
    let status = model.lastScanStatus
    if status.isProblem {
      Divider()
      ScanStatusRow(model: model, status: status) {}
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

  /// What is wrong, when there are no details to open.
  fileprivate var error: String? {
    switch self {
    case .storageError(let message), .configurationError(let message): message
    case .unconfigured, .ready, .scanning, .incomplete, .activityLimited: nil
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
