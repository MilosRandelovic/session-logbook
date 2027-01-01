import Foundation
import LogbookCore

enum ThemeSortCriterion: String, CaseIterable, Identifiable {
  case activity
  case name
  case workItems
  case repositories

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .activity: "Activity"
    case .name: "Name"
    case .workItems: "Work Items"
    case .repositories: "Repositories"
    }
  }

  var defaultDirection: SortDirection {
    switch self {
    case .name: .ascending
    case .activity, .workItems, .repositories: .descending
    }
  }

  func directionLabel(_ direction: SortDirection) -> String {
    switch (self, direction) {
    case (.activity, .ascending): "Oldest First"
    case (.activity, .descending): "Newest First"
    case (.name, .ascending): "A to Z"
    case (.name, .descending): "Z to A"
    case (.workItems, .ascending), (.repositories, .ascending): "Fewest First"
    case (.workItems, .descending), (.repositories, .descending): "Most First"
    }
  }
}

enum SessionSortCriterion: String, CaseIterable, Identifiable {
  case activity
  case harness
  case workItems
  case themes

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .activity: "Activity"
    case .harness: "Harness"
    case .workItems: "Work Items"
    case .themes: "Themes"
    }
  }

  var defaultDirection: SortDirection {
    switch self {
    case .harness: .ascending
    case .activity, .workItems, .themes: .descending
    }
  }

  func directionLabel(_ direction: SortDirection) -> String {
    switch (self, direction) {
    case (.activity, .ascending): "Oldest First"
    case (.activity, .descending): "Newest First"
    case (.harness, .ascending): "A to Z"
    case (.harness, .descending): "Z to A"
    case (.workItems, .ascending), (.themes, .ascending): "Fewest First"
    case (.workItems, .descending), (.themes, .descending): "Most First"
    }
  }
}

enum SortDirection: String, CaseIterable, Identifiable {
  case ascending
  case descending

  var id: String { rawValue }
}

extension Array where Element == ThemeGroup {
  func sorted(by criterion: ThemeSortCriterion, direction: SortDirection, pinned: Set<String> = []) -> [ThemeGroup] {
    sorted { lhs, rhs in
      let lhsPinned = pinned.contains(lhs.id)
      if lhsPinned != pinned.contains(rhs.id) { return lhsPinned }
      let comparison: ComparisonResult =
        switch criterion {
        case .activity: lhs.lastActivityAt.compare(rhs.lastActivityAt)
        case .name: lhs.name.localizedStandardCompare(rhs.name)
        case .workItems:
          lhs.items.count == rhs.items.count ? .orderedSame : lhs.items.count < rhs.items.count ? .orderedAscending : .orderedDescending
        case .repositories:
          lhs.repositories.count == rhs.repositories.count
            ? .orderedSame : lhs.repositories.count < rhs.repositories.count ? .orderedAscending : .orderedDescending
        }

      if comparison == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
      return direction == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
    }
  }
}

extension Array where Element == SessionGroup {
  func sorted(
    by criterion: SessionSortCriterion, direction: SortDirection,
    compareHarnessAndSession: (_ left: String, _ right: String) -> ComparisonResult = { $0.localizedStandardCompare($1) }
  ) -> [SessionGroup] {
    sorted { lhs, rhs in
      let comparison: ComparisonResult =
        switch criterion {
        case .activity: lhs.lastActivityAt.compare(rhs.lastActivityAt)
        case .harness: compareHarnessAndSession(lhs.harness, rhs.harness)
        case .workItems: compareCounts(lhs.items.count, rhs.items.count)
        case .themes: compareCounts(lhs.themes.count, rhs.themes.count)
        }

      if comparison == .orderedSame {
        let harnessComparison = compareHarnessAndSession(lhs.harness, rhs.harness)
        if harnessComparison != .orderedSame { return harnessComparison == .orderedAscending }
        let sessionComparison = compareHarnessAndSession(lhs.sessionID, rhs.sessionID)
        return sessionComparison == .orderedSame ? lhs.id < rhs.id : sessionComparison == .orderedAscending
      }
      return direction == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
    }
  }
}

private func compareCounts(_ lhs: Int, _ rhs: Int) -> ComparisonResult {
  if lhs == rhs { return .orderedSame }
  return lhs < rhs ? .orderedAscending : .orderedDescending
}
