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

extension Array where Element: Equatable {
  /// Where an arrow key leads from an element. It stops at either end, and starts at one when nothing in the list is picked.
  func neighbour(of element: Element?, isBelow: Bool) -> Element? {
    guard let element, let index = firstIndex(of: element) else { return isBelow ? first : last }
    return self[Swift.min(Swift.max(0, index + (isBelow ? 1 : -1)), count - 1)]
  }
}
