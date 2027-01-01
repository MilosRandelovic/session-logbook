import Foundation
import LogbookCore
import Observation

/// Runs the checks that the configuration lists, and keeps how they went in each checkout.
@MainActor @Observable final class CheckModel {
  /// What the user has to agree to first.
  struct Confirmation: Equatable {
    let checkout: CheckoutEntry
    let repository: RepositoryEntry
    let commands: [String]
  }

  private(set) var runs: [String: CheckRun] = [:]
  private(set) var failure: String?
  var confirmation: Confirmation?
  /// Those in which checks are being run.
  private(set) var running: Set<String> = []
  @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
  private let store: LogbookStore
  private let runner: CheckRunner
  private let now: @Sendable () -> Date
  private let notify: @Sendable (_ message: SessionMessage) throws -> Void
  nonisolated static let approvalKey = "approvedChecks"

  init(
    store: LogbookStore, runner: CheckRunner, now: @escaping @Sendable () -> Date,
    notify: @escaping @Sendable (_ message: SessionMessage) throws -> Void
  ) {
    self.store = store
    self.runner = runner
    self.now = now
    self.notify = notify
  }

  /// Reads how they went last, unless they are running.
  func load(_ checkout: String) async {
    guard !running.contains(checkout) else { return }
    do {
      var run = try await ownedBackgroundTask(priority: .userInitiated) { [store] in try store.checkRun(in: checkout) }
      guard !running.contains(checkout) else { return }
      // Logbook was quit before they were done.
      for index in run?.results.indices ?? 0..<0 where run?.results[index].outcome == nil { run?.results[index].outcome = .stopped }
      runs[checkout] = run
    } catch is CancellationError {} catch { failure = error.localizedDescription }
  }

  /// Runs them, or asks first when the user hasn’t agreed to exactly these commands in this repository yet.
  @discardableResult func request(
    _ commands: [String], in checkout: CheckoutEntry, of repository: RepositoryEntry, workspaces: [WorkspaceRoot], preferences: UserDefaults
  ) -> Task<Void, Never>? {
    guard !commands.isEmpty, !running.contains(checkout.id) else { return nil }
    guard approved(in: preferences)[repository.id] == commands else {
      confirmation = Confirmation(checkout: checkout, repository: repository, commands: commands)
      return nil
    }
    return start(commands, in: checkout, workspaces: workspaces)
  }

  @discardableResult func approve(_ confirmation: Confirmation, workspaces: [WorkspaceRoot], preferences: UserDefaults) -> Task<
    Void, Never
  >? {
    var approved = approved(in: preferences)
    approved[confirmation.repository.id] = confirmation.commands
    preferences.set(approved, forKey: Self.approvalKey)
    return start(confirmation.commands, in: confirmation.checkout, workspaces: workspaces)
  }

  private func approved(in preferences: UserDefaults) -> [String: [String]] {
    preferences.dictionary(forKey: Self.approvalKey) as? [String: [String]] ?? [:]
  }

  /// One after another, because they often use the same files. All of them run, so that the user sees everything that is wrong at once.
  private func start(_ commands: [String], in checkout: CheckoutEntry, workspaces: [WorkspaceRoot]) -> Task<Void, Never>? {
    let path = checkout.id
    guard running.insert(path).inserted else { return nil }
    failure = nil
    runs[path] = CheckRun(
      checkout: path, head: checkout.status.head, changeCount: checkout.status.changes?.count, startedAt: now(), commands: commands)
    let task = Task {
      await save(path)
      for index in commands.indices { await run(index, in: path, workspaces: workspaces) }
      await save(path)
      running.remove(path)
      tasks[path] = nil
    }
    tasks[path] = task
    return task
  }

  private func run(_ index: Int, in path: String, workspaces: [WorkspaceRoot]) async {
    guard !Task.isCancelled, let command = runs[path]?.results[index].command else {
      runs[path]?.results[index].outcome = .stopped
      return
    }
    let (output, clock) = (CheckOutput(), ContinuousClock())
    let started = clock.now
    runs[path]?.results[index].startedAt = now()
    let show = { @MainActor [self] in
      let contents = output.contents
      guard runs[path]?.results[index].output != contents.text else { return }
      runs[path]?.results[index].output = contents.text
      runs[path]?.results[index].isCut = contents.isCut
    }
    let reading = Task {
      while true {
        try await Task.sleep(for: .milliseconds(200))
        show()
      }
    }
    let outcome: CheckRun.Outcome
    do {
      outcome = .ended(
        try await ownedBackgroundTask(priority: .userInitiated) { [runner] in
          try runner.run(command, at: path, in: workspaces, output: output)
        })
    } catch is CancellationError { outcome = .stopped } catch { outcome = .failed(error.localizedDescription) }
    reading.cancel()
    show()
    let duration = started.duration(to: clock.now)
    runs[path]?.results[index].seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    runs[path]?.results[index].outcome = outcome
  }

  /// Also when they were stopped, and the task they ran in is cancelled.
  private func save(_ path: String) async {
    guard let run = runs[path] else { return }
    let result = await Task.detached { [store] in Result { try store.save(run) } }.value
    if case .failure(let error) = result { failure = error.localizedDescription }
  }

  func stop(_ checkout: String) { tasks[checkout]?.cancel() }

  /// Gives the session of a claim what a check printed.
  @discardableResult func send(_ result: CheckRun.Result, of run: CheckRun, to claim: WorkItem) -> Task<Void, Never> {
    Task {
      do {
        try await ownedBackgroundTask(priority: .userInitiated) { [store, notify] in
          guard let contact = try store.mailboxContacts().first(where: { $0.workID == claim.id }) else {
            throw LogbookError.notFound("\(claim.harness.displayHarnessName) has closed its inbox.")
          }
          try notify(
            store.sendUserMessage(
              toWorkID: claim.id, recipient: contact.address, text: Self.message(about: result, of: run), requestID: UUID().uuidString))
        }
        failure = nil
      } catch { failure = error.localizedDescription }
    }
  }

  func dismissFailure() { failure = nil }

  nonisolated static func message(about result: CheckRun.Result, of run: CheckRun) -> String {
    let limit = 12 * 1_024
    let isCut = result.isCut || result.output.utf8.count > limit
    let end = isCut ? String(decoding: result.output.utf8.suffix(limit), as: UTF8.self) : result.output
    let changes = run.changeCount.map { $0 == 0 ? "" : " with \($0.counted("uncommitted change"))" } ?? ""
    return """
      I ran `\(result.command)` in \(run.checkout), on \(run.head.prefix(7))\(changes). \(result.summary). \(isCut ? "This is the end of its output" : "This is its output"):

      \(end.trimmingCharacters(in: .newlines))
      """
  }
}

extension CheckRun.Result {
  /// How it went, in a few words.
  var summary: String {
    let time = seconds.map { " after " + $0.briefDuration } ?? ""
    return switch outcome {
    case .ended(0): "Passed" + time
    case .ended(let code): "Ended with code \(code)" + time
    case .stopped: "Stopped" + time
    case .failed(let reason): reason
    case nil: startedAt == nil ? "Waiting" : "Running"
    }
  }

  /// The lines that most likely say what is wrong, by their place in the output.
  func errorLines(in lines: [Substring]) -> [Int] {
    guard !hasPassed else { return [] }
    return lines.indices.filter { index in
      let line = lines[index].lowercased()
      return ["error:", "error[", "fatal:", "panicked at"].contains(where: line.contains)
        || ["✗", "✖", "✘", "fail ", "fail:", "--- fail", "not ok "].contains(where: line.drop(while: \.isWhitespace).hasPrefix)
    }
  }
}

extension CheckRun {
  /// “1 of 2 checks failed”, and the like.
  var summary: String {
    if let index = results.firstIndex(where: \.isRunning) { return "Running check \(index + 1) of \(results.count)" }
    if results.contains(where: { $0.outcome == .stopped }) { return "The checks were stopped" }
    let count = results.count
    if failures.isEmpty { return count == 1 ? "The check passed" : "All \(count) checks passed" }
    return count == 1 ? "The check failed" : "\(failures.count) of \(count) checks failed"
  }
}

extension TimeInterval {
  /// “4 s” or “1 min 12 s”.
  var briefDuration: String {
    let seconds = Int(rounded())
    return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
  }
}
