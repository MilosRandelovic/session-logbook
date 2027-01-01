import Darwin
import Foundation

/// How the checks of a checkout went, which are the commands that the configuration lists for its repository. `LogbookStore` keeps the last
/// one of each checkout beside the reviews.
public struct CheckRun: Codable, Equatable, Sendable {
  public enum Outcome: Codable, Equatable, Sendable {
    case ended(Int32)
    case stopped
    /// It couldn’t be started, or went on for too long.
    case failed(String)
  }

  /// How a check went, or all of them. Agents get these names.
  public enum State: String, Sendable {
    case passed, failed
    /// The user ended it, which says nothing about the code.
    case stopped
    /// It waits for its turn or runs.
    case unfinished
  }

  public struct Result: Codable, Equatable, Sendable {
    public let command: String
    /// Nil while it waits for its turn or runs.
    public var outcome: Outcome?
    public var startedAt: Date?
    public var seconds: TimeInterval?
    /// What it has printed, or the end of that.
    public var output = ""
    public var isCut = false

    public init(command: String) { self.command = command }

    public var state: State {
      switch outcome {
      case nil: .unfinished
      case .stopped: .stopped
      case .ended(0): .passed
      case .ended, .failed: .failed
      }
    }
    public var hasPassed: Bool { state == .passed }
    public var hasFailed: Bool { state == .failed }
    public var isRunning: Bool { startedAt != nil && outcome == nil }
  }

  public let checkout: String
  /// The commit that was checked out.
  public var head: String
  /// How many files had uncommitted changes. Nil when that wasn’t known.
  public var changeCount: Int?
  public let startedAt: Date
  public var results: [Result]

  public init(checkout: String, head: String, changeCount: Int? = nil, startedAt: Date, commands: [String]) {
    self.checkout = checkout
    self.head = head
    self.changeCount = changeCount
    self.startedAt = startedAt
    results = commands.map(Result.init)
  }

  /// Not those that the user stopped, which says nothing about the code.
  public var failures: [Result] { results.filter(\.hasFailed) }

  /// “1 of 2 checks failed”, and the like.
  public var summary: String {
    let count = results.count
    if let index = results.firstIndex(where: \.isRunning) { return "Running check \(index + 1) of \(count)" }
    if results.contains(where: { $0.outcome == nil }) { return "The checks have not finished" }
    let failed = failures.isEmpty ? "" : count == 1 ? "The check failed" : "\(failures.count) of \(count) checks failed"
    if results.contains(where: { $0.outcome == .stopped }) {
      return failed.isEmpty ? "The checks were stopped" : failed + " before they were stopped"
    }
    return !failed.isEmpty ? failed : count == 1 ? "The check passed" : "All \(count) checks passed"
  }
}

/// Collects what a command prints, and keeps the end of it.
///
/// Unchecked, because the compiler can’t see that `data` and `isCut` are only used inside the lock. A new member has to keep to that.
public final class CheckOutput: @unchecked Sendable {
  public static let limit = 256 * 1_024
  private let lock = NSLock()
  private var data = Data()
  private var isCut = false

  public init() {}

  func append(_ chunk: Data) {
    lock.withLock {
      data.append(chunk)
      // Cutting only now and then keeps a long output from being copied for every line.
      guard data.count > 2 * Self.limit else { return }
      cut()
    }
  }

  private func cut() {
    let end = data.suffix(Self.limit)
    data = Data(end[(end.firstIndex(of: UInt8(ascii: "\n")).map { end.index(after: $0) } ?? end.startIndex)...])
    isCut = true
  }

  /// As text, without what would color it in a terminal, and with only the last state of a line that was written over.
  public var contents: (text: String, isCut: Bool) {
    lock.withLock {
      if data.count > Self.limit { cut() }
      return (Self.plain(String(decoding: data, as: UTF8.self)), isCut)
    }
  }

  static func plain(_ text: String) -> String {
    // Most output has none of them. A message can’t carry a NUL.
    guard text.unicodeScalars.contains(where: { $0 == "\u{1B}" || $0 == "\r" || $0 == "\0" }) else { return text }
    // Colors and movements of the cursor, and then titles of the window.
    let sequences = #/\x{1B}(?:\[[0-?]*[ -\/]*[@-~]|\][^\x{07}\x{1B}]*(?:\x{07}|\x{1B}\\)|[@-Z\\^_])/#
    return text.replacing("\r\n", with: "\n").replacing("\0", with: "").replacing(sequences, with: "").split(
      separator: "\n", omittingEmptySubsequences: false
    ).map { line in line.split(separator: "\r").last ?? line }.joined(separator: "\n")
  }
}

/// Runs a command of the user’s in a checkout, the way their terminal would.
public struct CheckRunner: Sendable {
  var run: @Sendable (_ command: String, _ directory: OwnedDirectory, _ output: CheckOutput) throws -> Int32

  /// Longer than any check should take, so that one that hangs comes to an end.
  public static let timeLimit: Duration = .seconds(60 * 60)

  /// `shell` is the user’s own, which knows where their programs are.
  public init(runtime: LogbookRuntime, shell: URL) { self.init(runtime: runtime, shell: shell, timeLimit: Self.timeLimit) }

  /// The time begins after `afterLaunch`, in which a test can wait until the command is ready for its end.
  init(runtime: LogbookRuntime, shell: URL, timeLimit: Duration, afterLaunch: (@Sendable () throws -> Void)? = nil) {
    run = { command, directory, output in
      do {
        return try SubprocessCapture(runtime: runtime).follow(
          executable: shell, arguments: ["-l", "-c", command], timeout: timeLimit / .seconds(1),
          workingDirectoryDescriptor: directory.descriptor, afterLaunch: afterLaunch
        ) { output.append($0) }
      } catch SubprocessError.timedOut {
        let limit = timeLimit.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(Locale(identifier: "en_US")))
        throw LogbookError.invalid("It took longer than \(limit), so Logbook ended it")
      }
    }
  }

  /// Returns the code the command ended with. Cancelling the task stops it, with everything it started.
  public func run(_ command: String, at path: String, in workspaces: [WorkspaceRoot], output: CheckOutput) throws -> Int32 {
    try run(command, RepositoryReader.open(path, in: workspaces).checkout, output)
  }

  /// The one the user logs in with.
  public static var userShell: URL {
    let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? ""
    return URL(fileURLWithPath: shell.hasPrefix("/") ? shell : "/bin/zsh")
  }
}
