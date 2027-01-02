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
  /// Checkouts of which it is known whether the checks have run there.
  private(set) var known: Set<String> = []
  /// The output of a check is on its way to a session.
  private(set) var isSending = false
  private let store: LogbookStore
  /// Reads how they went last in a checkout.
  @ObservationIgnored var stored: @Sendable (_ checkout: String) throws -> CheckRun?
  private let reader: RepositoryReader
  private let runner: CheckRunner
  private let runtime: LogbookRuntime
  private let notify: @Sendable (_ message: SessionMessage) throws -> Void
  nonisolated static let approvalKey = "approvedChecks"

  init(
    runtime: LogbookRuntime, store: LogbookStore, reader: RepositoryReader, runner: CheckRunner,
    notify: @escaping @Sendable (_ message: SessionMessage) throws -> Void
  ) {
    self.store = store
    stored = { try store.checkRun(in: $0) }
    self.reader = reader
    self.runner = runner
    self.runtime = runtime
    self.notify = notify
  }

  /// Reads how they went last, unless they are running.
  func load(_ checkout: String) async {
    guard !running.contains(checkout) else { return }
    let before = runs[checkout]
    defer { known.insert(checkout) }
    do {
      var run = try await ownedBackgroundTask(priority: .userInitiated) { [stored] in try stored(checkout) }
      // They can have been started since, and be over already.
      guard runs[checkout] == before else { return }
      let unfinished = run?.results.indices.filter { run?.results[$0].outcome == nil } ?? []
      for index in unfinished { run?.results[index].outcome = .stopped }
      runs[checkout] = run
      // Logbook was quit before they were done, which an agent that reads the result has to know too.
      if !unfinished.isEmpty { await save(checkout) }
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
      checkout: path, head: checkout.status.head, changeCount: checkout.status.changes?.count, startedAt: runtime.now(), commands: commands)
    let task = Task {
      if await readSubject(of: path, in: workspaces) {
        await save(path)
        for index in commands.indices { await run(index, in: path, workspaces: workspaces) }
      }
      await save(path)
      running.remove(path)
      tasks[path] = nil
    }
    tasks[path] = task
    return task
  }

  /// What is checked out when they start. The last scan can be from before the newest commit, and the result would be about another one.
  private func readSubject(of path: String, in workspaces: [WorkspaceRoot]) async -> Bool {
    do {
      let (head, changeCount) = try await ownedBackgroundTask(priority: .userInitiated) { [reader] in
        (try reader.head(at: path, in: workspaces), try reader.changes(at: path, in: workspaces).pathCount)
      }
      runs[path]?.head = head ?? ""
      runs[path]?.changeCount = changeCount
      return true
    } catch {
      let outcome: CheckRun.Outcome = error is CancellationError ? .stopped : .failed(error.localizedDescription)
      for index in runs[path]?.results.indices ?? 0..<0 { runs[path]?.results[index].outcome = outcome }
      return false
    }
  }

  private func run(_ index: Int, in path: String, workspaces: [WorkspaceRoot]) async {
    guard !Task.isCancelled, let command = runs[path]?.results[index].command else {
      runs[path]?.results[index].outcome = .stopped
      return
    }
    let (output, started) = (CheckOutput(), runtime.monotonicNow())
    runs[path]?.results[index].startedAt = runtime.now()
    let show = { @MainActor [self] in
      // Long output takes a while to prepare, and this happens several times a second.
      let contents = await Task.detached(priority: .userInitiated) { output.contents }.value
      guard runs[path]?.results[index].output != contents.text else { return }
      runs[path]?.results[index].output = contents.text
      runs[path]?.results[index].isCut = contents.isCut
    }
    let reading = Task {
      while true {
        try await runtime.sleep(.milliseconds(200))
        await show()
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
    // One that was on its way would show less than what follows.
    _ = await reading.result
    await show()
    let duration = started.duration(to: runtime.monotonicNow())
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
  @discardableResult func send(_ result: CheckRun.Result, of run: CheckRun, to claim: WorkItem) -> Task<Void, Never>? {
    guard !isSending else { return nil }
    isSending = true
    return Task {
      defer { isSending = false }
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
    guard hasFailed else { return [] }
    return lines.indices.filter { index in
      let line = lines[index].lowercased()
      return ["error:", "error[", "fatal:", "panicked at"].contains(where: line.contains)
        || ["✗", "✖", "✘", "fail ", "fail:", "--- fail", "not ok "].contains(where: line.drop(while: \.isWhitespace).hasPrefix)
    }
  }
}

extension TimeInterval {
  /// “4 s” or “1 min 12 s”.
  var briefDuration: String {
    let seconds = Int(rounded())
    return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
  }
}
