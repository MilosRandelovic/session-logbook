import LogbookCore

/// The changed lines that are picked in one hunk of a difference, by their place in it.
struct LineSelection: Equatable {
  enum Extent { case only, through, also }

  private(set) var hunk: Int?
  private(set) var lines: Set<Int> = []
  /// Where a range starts.
  private var anchor: Int?

  func lines(in hunk: Int) -> Set<Int> { self.hunk == hunk ? lines : [] }

  /// Picks a line that was clicked: only this one, every one through to it, or this one as well. A line that hasn’t changed can’t be picked.
  mutating func pick(_ index: Int, in hunk: Int, of all: [FileDifference.Line], _ extent: Extent) {
    guard all.indices.contains(index), all[index].kind != .context else {
      if extent == .only { self = LineSelection() }
      return
    }
    if self.hunk != hunk { self = LineSelection() }
    switch extent {
    case .only: lines = lines == [index] ? [] : [index]
    case .also: lines.formSymmetricDifference([index])
    case .through:
      let start = anchor ?? index
      lines = Set((min(start, index)...max(start, index)).filter { all[$0].kind != .context })
    }
    if extent != .through || anchor == nil { anchor = index }
    self.hunk = lines.isEmpty ? nil : hunk
    if lines.isEmpty { anchor = nil }
  }
}
