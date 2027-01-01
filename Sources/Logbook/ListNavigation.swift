import SwiftUI

extension MoveCommandDirection {
  /// Nil for a direction that leads nowhere in a list.
  var isDown: Bool? {
    switch self {
    case .down: true
    case .up: false
    default: nil
    }
  }
}

extension View {
  /// Moves through a list with the arrow keys and keeps the picked row in view. The list asks for its rows and for the picked one when a key
  /// is pressed, because a key can come again before the view was updated, and then what it was drawn with is a row behind.
  func movesWithArrowKeys<Row: Hashable>(
    _ isFocused: FocusState<Bool>.Binding, in proxy: ScrollViewProxy, rows: @escaping () -> [Row], picked: @escaping () -> Row?,
    pick: @escaping (_ row: Row) -> Void
  ) -> some View {
    focusable().focusEffectDisabled().focused(isFocused).onMoveCommand { direction in
      guard let isDown = direction.isDown, let next = rows().neighbour(of: picked(), isBelow: isDown) else { return }
      pick(next)
      proxy.scrollTo(next)
    }
  }
}

extension Array where Element: Equatable {
  /// Where an arrow key leads from an element. It stops at either end, and starts at one when nothing in the list is picked.
  func neighbour(of element: Element?, isBelow: Bool) -> Element? {
    guard let element, let index = firstIndex(of: element) else { return isBelow ? first : last }
    return self[Swift.min(Swift.max(0, index + (isBelow ? 1 : -1)), count - 1)]
  }
}
