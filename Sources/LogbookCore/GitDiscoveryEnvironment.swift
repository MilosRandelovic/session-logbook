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

  /// With the user’s own configuration, but without anything that names another repository than the one Git is started in.
  static func withUserConfiguration(inherited: [String: String]) -> [String: String] {
    let kept: Set = ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM"]
    var environment = inherited.filter { !$0.key.hasPrefix("GIT_") || kept.contains($0.key) }
    environment["GIT_TERMINAL_PROMPT"] = "0"
    return environment
  }

  /// The setting to pass on to a `restricted` query that looks for untracked files. Git leaves out what the user has it ignore in every
  /// repository, and would otherwise not know of that list.
  static func ignoreSetting(for query: GitDiscoveryQuery, runtime: LogbookRuntime) -> [String] {
    guard let command = query.arguments.first, ["status", "ls-files"].contains(command) else { return [] }
    let result = try? SubprocessCapture(runtime: runtime).run(
      executable: URL(fileURLWithPath: "/usr/bin/git"),
      arguments: ["-C", ".", "config", "--null", "--type=path", "--get", "core.excludesFile"], timeout: 5, maximumOutputBytes: 16 * 1_024,
      workingDirectoryDescriptor: query.directory.descriptor, environment: withUserConfiguration(inherited: runtime.environment),
      afterLaunch: nil)
    guard let result, result.status == 0, let path = result.standardOutput.split(separator: 0).first else { return [] }
    return ["-c", "core.excludesFile=" + String(decoding: path, as: UTF8.self)]
  }
}
