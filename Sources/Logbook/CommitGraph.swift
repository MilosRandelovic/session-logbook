/// Where each row of a history draws its dot and its lines.
///
/// Every branch keeps one lane from where it starts down to the commit it came from, so the lines never cross to close a gap.
struct CommitGraph: Equatable {
  struct Node: Equatable {
    let id: String
    let parents: [String]
  }

  /// Half a row’s height of line, between the row’s edge and its middle.
  struct Line: Hashable {
    let edgeLane: Int
    let middleLane: Int
    let color: Int
  }

  struct Row: Equatable {
    let lane: Int
    let color: Int
    let above: [Line]
    let below: [Line]
  }

  private struct Lane {
    let awaited: String
    let color: Int
    /// False while the lane is kept free for a commit further down.
    var isDrawn = true
  }

  let rows: [Row]
  let laneCount: Int

  /// `nodes` has each commit before its parents. The branch that ends at `mainline` gets the first lane, wherever it is in the list.
  init(nodes: [Node], mainline: String? = nil) {
    var lanes: [Lane?] = []
    var colorCount = 0
    var laneCount = 0
    let nextColor: () -> Int = {
      defer { colorCount += 1 }
      return colorCount
    }
    let freeLane: () -> Int = {
      if let free = lanes.firstIndex(where: { $0 == nil }) { return free }
      lanes.append(nil)
      return lanes.count - 1
    }
    if let mainline, nodes.contains(where: { $0.id == mainline }) {
      lanes.append(Lane(awaited: mainline, color: nextColor(), isDrawn: false))
    }
    rows = nodes.map { node in
      let arriving = lanes.indices.filter { lanes[$0]?.awaited == node.id }
      let lane = arriving.first ?? freeLane()
      let color = lanes[lane]?.color ?? nextColor()
      let above = lanes.enumerated().compactMap { index, other -> Line? in
        guard let other, other.isDrawn else { return nil }
        return Line(edgeLane: index, middleLane: other.awaited == node.id ? lane : index, color: other.color)
      }
      for index in arriving { lanes[index] = nil }
      var below = lanes.enumerated().compactMap { index, other -> Line? in
        guard let other, other.isDrawn else { return nil }
        return Line(edgeLane: index, middleLane: index, color: other.color)
      }
      for (position, parent) in node.parents.enumerated() {
        if position == 0 {
          lanes[lane] = Lane(awaited: parent, color: color)
          below.append(Line(edgeLane: lane, middleLane: lane, color: color))
        } else if let existing = lanes.indices.first(where: { lanes[$0]?.awaited == parent && lanes[$0]?.isDrawn == true }) {
          below.append(Line(edgeLane: existing, middleLane: lane, color: lanes[existing]?.color ?? color))
        } else {
          let free = freeLane()
          let branchColor = nextColor()
          lanes[free] = Lane(awaited: parent, color: branchColor)
          below.append(Line(edgeLane: free, middleLane: lane, color: branchColor))
        }
      }
      laneCount = max(laneCount, lanes.count)
      return Row(lane: lane, color: color, above: above, below: below)
    }
    self.laneCount = laneCount
  }
}
