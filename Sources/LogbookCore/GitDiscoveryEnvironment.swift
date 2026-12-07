import Foundation

enum GitDiscoveryEnvironment {
  // Ambient repository overrides and user configuration must not redirect an authorized checkout query.
  static func restricted(inherited: [String: String]) -> [String: String] {
    var environment = inherited.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_SYSTEM"] = "/dev/null"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    return environment
  }
}
