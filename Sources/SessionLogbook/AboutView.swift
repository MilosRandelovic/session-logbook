import AppKit
import SwiftUI

package struct AboutView: View {
  private let metadata: AppMetadata

  package init(metadata: AppMetadata) { self.metadata = metadata }

  package var body: some View {
    VStack(spacing: 12) {
      Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 80, height: 80).accessibilityHidden(true)

      VStack(spacing: 3) {
        Text("Session Logbook").font(.title2.weight(.semibold))
        Text(metadata.versionLabel).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }

      Text("Keep themes, repositories, branches, pull requests, and coding sessions organized in one local logbook.").font(.callout)
        .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)

      Link("github.com/MilosRandelovic/session-logbook", destination: URL(string: "https://github.com/MilosRandelovic/session-logbook")!)
        .font(.caption)

      Divider().padding(.top, 2)

      VStack(spacing: 3) {
        Text("Includes the session-logbook-mcp server").font(.caption).foregroundStyle(.secondary)
        Text("© 2026 Miloš Ranđelović").font(.caption2).foregroundStyle(.tertiary)
      }
    }.padding(28).frame(width: 400)
  }
}
