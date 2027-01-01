import Observation

/// What a pane shows of something that is read off the main thread.
///
/// Reading the same subject again keeps the old value on screen until the new one is there, so a pane that follows a repository doesn’t
/// flicker. A different subject starts empty, so that nothing is shown under the wrong name.
@MainActor @Observable final class Loader<Subject: Equatable & Sendable, Value: Equatable & Sendable> {
  private(set) var subject: Subject?
  private var value: Value?
  private var failure: String?

  /// The value of this subject. A pane asks for another one a moment before it is read, and must not show the last one under its name, so
  /// there is no way to ask without a subject.
  func value(for subject: Subject?) -> Value? { self.subject == subject ? value : nil }
  func failure(for subject: Subject?) -> String? { self.subject == subject ? failure : nil }

  func load(_ subject: Subject, _ read: @escaping @Sendable () throws -> Value) async {
    if self.subject != subject {
      self.subject = subject
      value = nil
      failure = nil
    }
    do {
      let loaded = try await ownedBackgroundTask(priority: .userInitiated, read)
      // A later subject owns the pane now, even if this read was never cancelled.
      guard self.subject == subject else { return }
      if value != loaded { value = loaded }
      failure = nil
    } catch is CancellationError {} catch {
      guard self.subject == subject else { return }
      value = nil
      failure = error.localizedDescription
    }
  }

  func clear() {
    subject = nil
    value = nil
    failure = nil
  }
}
