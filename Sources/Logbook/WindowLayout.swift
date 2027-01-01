import AppKit
import SwiftUI

extension Color {
  /// Behind the sidebars, a shade darker than the details beside them.
  static let sidebarBackground = Color(nsColor: .underPageBackgroundColor)
  static let detailBackground = Color(nsColor: .controlBackgroundColor)
}

/// A sidebar the user can make wider, beside the details of what is selected in it.
struct SidebarLayout<Sidebar: View, Detail: View>: View {
  let preferences: UserDefaults
  @ViewBuilder let sidebar: Sidebar
  @ViewBuilder let detail: Detail

  var body: some View {
    SplitLayout(axis: .horizontal, name: "sidebar", initialLength: 320, range: 300...520, preferences: preferences) {
      sidebar.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.sidebarBackground)
    } second: {
      detail.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

/// Two views with a line between them that can be dragged. Where it was left is kept in the preferences, for every place with that name.
struct SplitLayout<First: View, Second: View>: View {
  private let axis: Axis
  private let range: ClosedRange<CGFloat>
  private let first: First
  private let second: Second
  @AppStorage private var length: Double
  /// The length the first view has now, which in a small window is less than the stored one.
  @State private var shown: CGFloat = 0
  @State private var lengthBeforeDrag: CGFloat?

  init(
    axis: Axis, name: String, initialLength: Double, range: ClosedRange<CGFloat>, preferences: UserDefaults,
    @ViewBuilder first: () -> First, @ViewBuilder second: () -> Second
  ) {
    self.axis = axis
    self.range = range
    self.first = first()
    self.second = second()
    self._length = AppStorage(wrappedValue: initialLength, "split.\(name)", store: preferences)
  }

  var body: some View {
    SplitArrangement(axis: axis, length: length, range: range) {
      first.onGeometryChange(for: CGFloat.self) { [axis] in
        axis == .horizontal ? $0.size.width : $0.size.height
      } action: {
        shown = $0
      }
      // Drawn here, because a `Divider` outside a stack always lies flat.
      Rectangle().fill(Color(nsColor: .separatorColor)).overlay { handle }.zIndex(1)
      second
    }
  }

  /// Wider than the line, so that it is easy to grab.
  private var handle: some View {
    Color.clear.frame(width: axis == .horizontal ? 9 : nil, height: axis == .vertical ? 9 : nil).contentShape(Rectangle()).onHover {
      let cursor = axis == .horizontal ? NSCursor.resizeLeftRight : .resizeUpDown
      if $0 { cursor.push() } else { NSCursor.pop() }
    }.gesture(
      DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
        let start = lengthBeforeDrag ?? shown
        lengthBeforeDrag = start
        move(to: start + (axis == .horizontal ? drag.translation.width : drag.translation.height))
      }.onEnded { _ in lengthBeforeDrag = nil }
    ).accessibilityElement().accessibilityLabel("Divider").accessibilityValue("\(Int(shown))").accessibilityAdjustableAction {
      move(to: shown + ($0 == .increment ? 20 : -20))
    }
  }

  private func move(to length: CGFloat) { self.length = min(max(length, range.lowerBound), range.upperBound) }
}

/// Gives the first view its length, the line one point, and the second view the rest.
struct SplitArrangement: Layout {
  let axis: Axis
  let length: Double
  let range: ClosedRange<CGFloat>
  /// What the second view keeps when the window is too small for both.
  private static let minimumRemainder: CGFloat = 160

  func shownLength(in available: CGFloat) -> CGFloat {
    min(max(length, range.lowerBound), max(range.lowerBound, min(range.upperBound, available - Self.minimumRemainder)))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 800, height: 600))
  }

  func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
    let available = axis == .horizontal ? bounds.width : bounds.height
    let shown = shownLength(in: available)
    var offset: CGFloat = 0
    for (subview, length) in zip(subviews, [shown, 1, max(0, available - shown - 1)]) {
      let (origin, size) =
        axis == .horizontal
        ? (CGPoint(x: bounds.minX + offset, y: bounds.minY), CGSize(width: length, height: bounds.height))
        : (CGPoint(x: bounds.minX, y: bounds.minY + offset), CGSize(width: bounds.width, height: length))
      subview.place(at: origin, proposal: ProposedViewSize(size))
      offset += length
    }
  }
}

/// Marks the selected row of a sidebar list.
struct SelectionBackground: View {
  let isSelected: Bool
  var body: some View {
    RoundedRectangle(cornerRadius: 7).fill(isSelected ? Color.accentColor.opacity(0.16) : .clear).padding(.horizontal, 8)
  }
}

struct SearchField: View {
  let prompt: String
  @Binding var text: String
  let identifier: String

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
      TextField(prompt, text: $text).textFieldStyle(.plain).accessibilityIdentifier(identifier)
      if !text.isEmpty {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }.buttonStyle(.plain).accessibilityLabel("Clear").help("Clear")
      }
    }.padding(.horizontal, 8).frame(height: 28).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
      .overlay { RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor)) }
  }
}

/// What is shown below it, and the controls for it.
struct DetailHeader<Controls: View>: View {
  let title: String
  let subtitle: String
  var symbol: String?
  var harness: String?
  /// Takes the place of the subtitle.
  var branchMenu: BranchMenu?
  @ViewBuilder let controls: Controls

  var body: some View {
    HStack(spacing: 10) {
      if let harness { HarnessMark(harness: harness, size: 28).accessibilityHidden(true) }
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
        if let branchMenu {
          branchMenu
        } else {
          HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(subtitle).lineLimit(1).truncationMode(.middle)
          }.font(.callout).foregroundStyle(.secondary)
        }
      }.frame(minWidth: 130, alignment: .leading).accessibilityElement(children: branchMenu == nil ? .combine : .contain)
      Spacer(minLength: 12)
      // They get their room first, and a toolbar leaves out its titles before the one on the left is cut.
      HStack(spacing: 10) { controls }.layoutPriority(1)
    }.padding(.horizontal, 16).frame(height: 58)
  }
}
