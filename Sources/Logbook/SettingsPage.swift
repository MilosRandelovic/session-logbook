import SwiftUI

/// What the tabs of Settings have in common.
package enum SettingsPage {
  /// One size for all of them, so that the window stays as it is when the user changes tabs. A grouped form gets no wider than this, so its
  /// edges are where those of the other tabs are.
  package static let size = CGSize(width: 744, height: 600)
  /// The distance that a grouped form keeps from its edges.
  static let margin: CGFloat = 20
}

extension View {
  /// The look of a section in a grouped form, for what can’t be one.
  func settingsBox() -> some View {
    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    return background(Color.primary.opacity(0.04), in: shape).clipShape(shape)
  }
}
