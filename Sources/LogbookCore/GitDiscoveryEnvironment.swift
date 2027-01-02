import Foundation

enum GitDiscoveryEnvironment {
  /// Settings of the repository with which looking at it would start a program of its own. They go before the command.
  static let startingNothing = ["-c", "core.fsmonitor=false", "-c", "log.showSignature=false"]

  // Ambient repository overrides and user configuration must not redirect an authorized checkout query.
  static func restricted(inherited: [String: String]) -> [String: String] {
    var environment = inherited.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_SYSTEM"] = "/dev/null"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    // In a partial clone, Git would otherwise fetch what is missing and store it in the repository.
    environment["GIT_NO_LAZY_FETCH"] = "1"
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
  /// repository, and would otherwise not know of that list. When the setting can’t be read, nobody knows what Git would leave out.
  static func ignoreSetting(for query: GitDiscoveryQuery, runtime: LogbookRuntime) throws -> [String] {
    guard let command = query.arguments.first, ["status", "ls-files"].contains(command) else { return [] }
    let result = try SubprocessCapture(runtime: runtime).run(
      executable: URL(fileURLWithPath: "/usr/bin/git"),
      arguments: ["-C", ".", "config", "--null", "--type=path", "--get", "core.excludesFile"], timeout: 5, maximumOutputBytes: 16 * 1_024,
      workingDirectoryDescriptor: query.directory.descriptor, environment: withUserConfiguration(inherited: runtime.environment),
      afterLaunch: nil)
    // This is how Git ends when it isn’t set.
    guard result.status != 1 else { return [] }
    guard result.status == 0 else {
      let reason = String(decoding: result.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw LogbookError.invalid("Your Git configuration couldn’t be read: \(reason)")
    }
    guard let path = result.standardOutput.split(separator: 0).first else { return [] }
    return ["-c", "core.excludesFile=" + String(decoding: path, as: UTF8.self)]
  }
}
