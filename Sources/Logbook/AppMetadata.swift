import Foundation

package struct AppMetadata: Equatable {
  let shortVersion: String
  let buildVersion: String?

  package init(infoDictionary: [String: Any]?) {
    shortVersion = Self.nonEmptyString(infoDictionary?["CFBundleShortVersionString"]) ?? "dev"
    buildVersion = Self.nonEmptyString(infoDictionary?["CFBundleVersion"])
  }

  var versionLabel: String {
    guard shortVersion != "dev" else { return "Development Build" }
    return "Version \(shortVersion)"
  }

  private static func nonEmptyString(_ value: Any?) -> String? {
    guard let value = value as? String else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
