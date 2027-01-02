import AppKit
import LogbookCore
import SwiftUI

/// How the checks of a repository went in one of its checkouts, with what each of them printed.
struct ChecksView: View {
  let model: CheckModel
  let checkout: CheckoutEntry
  let isMainCheckout: Bool
  /// Those that the configuration lists.
  let commands: [String]
  /// The session that can be told about a failure.
  let recipient: WorkItem?
  let date: Date
  let preferences: UserDefaults
  let run: () -> Void
  @State private var picked: Int?
  @FocusState private var isListFocused: Bool

  private var last: CheckRun? { model.runs[checkout.id] }
  private var isRunning: Bool { model.running.contains(checkout.id) }
  /// Other checks are listed by now than those that ran.
  private var isOutdated: Bool { last.map { $0.results.map(\.command) != commands } ?? false }
  private var results: [CheckRun.Result] {
    isOutdated && !isRunning ? commands.map(CheckRun.Result.init) : last?.results ?? commands.map(CheckRun.Result.init)
  }

  /// The one that is picked, or else the one to look at: what runs now, or what failed first.
  private var shown: Int? {
    let results = results
    if let picked, results.indices.contains(picked) { return picked }
    return results.firstIndex(where: \.isRunning) ?? results.firstIndex(where: \.hasFailed) ?? results.indices.first
  }

  var body: some View {
    VStack(spacing: 0) {
      bar
      Divider()
      if let failure = model.failure {
        FailureNote(text: failure) { model.dismissFailure() }.padding(12)
        Divider()
      }
      SplitLayout(axis: .horizontal, name: "files", initialLength: 300, range: 220...640, preferences: preferences) {
        list.frame(maxWidth: .infinity, maxHeight: .infinity)
      } second: {
        output.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.background(Color.detailBackground).task(id: checkout.id) {
      picked = nil
      await model.load(checkout.id)
    }
  }

  private var bar: some View {
    HStack(spacing: 10) {
      if let last, !isOutdated || isRunning {
        if isRunning { ProgressView().controlSize(.small) } else { CheckMark(state: last.state, size: 20) }
        Text("\(Text(last.summary).fontWeight(.semibold))\(isRunning ? "" : ", \(last.startedAt.briefly(at: date)) \(subject(of: last))")")
          .lineLimit(1).truncationMode(.tail).accessibilityIdentifier("checks-summary")
      } else if last != nil || model.known.contains(checkout.id) {
        Text(isOutdated ? "config.yml lists other checks since they last ran here." : "The checks haven’t run here yet.")
          .accessibilityIdentifier("checks-summary")
      }
      Spacer(minLength: 8)
      if let last, let shown, !isOutdated, let recipient, last.failures.contains(last.results[shown]) {
        Button("Send Output to \(recipient.harness.displayHarnessName)", systemImage: "bubble.left") {
          model.send(last.results[shown], of: last, to: recipient)
        }.fixedSize().disabled(model.isSending).accessibilityIdentifier("send-output")
      }
      if isRunning {
        Button("Stop", systemImage: "stop.fill") { model.stop(checkout.id) }.fixedSize().accessibilityIdentifier("stop-checks")
      } else {
        Button(
          last == nil || isOutdated ? "Run Checks" : "Run Again", systemImage: last == nil || isOutdated ? "play.fill" : "arrow.clockwise"
        ) {
          picked = nil
          run()
        }.fixedSize().accessibilityIdentifier("run-checks")
      }
    }.padding(.horizontal, 16).frame(height: 48)
  }

  /// What the result is about, which can be something else than what is there now.
  private func subject(of run: CheckRun) -> String {
    if run.head != checkout.status.head { return "on an older commit, \(run.head.prefix(7))" }
    return run.changeCount.map { $0 == 0 ? "on \(run.head.prefix(7))" : "on \($0.counted("uncommitted change"))" }
      ?? "on \(run.head.prefix(7))"
  }

  private var list: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 1) {
          HStack {
            Text("Checks in config.yml").fontWeight(.semibold)
            Spacer()
            Text("\(results.count)").foregroundStyle(.secondary)
          }.font(.callout).padding(6)
          ForEach(Array(results.enumerated()), id: \.offset) { index, result in
            row(result, isSelected: shown == index, identifier: "check-\(index)") {
              isListFocused = true
              picked = index
            }.id(index)
          }
          Text(
            "They run in \(isMainCheckout ? "the main checkout" : "this worktree") with your login shell, and only when you press the button. An agent can read the result."
          ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(6).padding(.top, 8)
        }.padding(8)
      }.movesWithArrowKeys($isListFocused, in: proxy) {
        Array(results.indices)
      } picked: {
        shown
      } pick: {
        picked = $0
      }
    }
  }

  private func row(_ result: CheckRun.Result, isSelected: Bool, identifier: String, select: @escaping () -> Void) -> some View {
    HStack(spacing: 8) {
      Group { if result.isRunning { ProgressView().controlSize(.small) } else { CheckMark(state: result.state, size: 18) } }.frame(
        width: 18)
      Text(result.command).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 4)
      if let seconds = result.seconds { Text(seconds.briefDuration).foregroundStyle(.secondary).fixedSize() }
    }.padding(.horizontal, 6).frame(height: 30).background(
      isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6)
    ).contentShape(Rectangle()).onTapGesture(perform: select).help(result.command).accessibilityElement(children: .ignore)
      .accessibilityLabel(result.command).accessibilityValue(result.summary).accessibilityAddTraits(
        isSelected ? [.isButton, .isSelected] : .isButton
      ).accessibilityAction { select() }.accessibilityIdentifier(identifier)
  }

  @ViewBuilder private var output: some View { if let shown { CheckOutputView(result: results[shown]).id(shown) } else { Color.clear } }
}

private extension CheckRun.State {
  var appearance: (symbol: String, color: Color, label: String) {
    switch self {
    case .passed: ("checkmark", .green, "Passed")
    case .failed: ("xmark", .red, "Failed")
    case .stopped: ("stop.fill", .secondary, "Stopped")
    case .unfinished: ("circle.dotted", .secondary, "Not finished")
    }
  }
}

private extension CheckRun { var state: State { failures.isEmpty ? results.allSatisfy(\.hasPassed) ? .passed : .stopped : .failed } }

private struct CheckMark: View {
  let state: CheckRun.State
  let size: CGFloat

  var body: some View {
    let (symbol, color, label) = state.appearance
    Image(systemName: symbol).font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(color).frame(width: size, height: size)
      .background(color.opacity(0.14), in: Circle()).accessibilityLabel(label)
  }
}

/// Takes the output of a check apart only when it has changed, and not whenever something around it has.
private struct CheckOutputView: View {
  let result: CheckRun.Result

  var body: some View { CheckOutputLines(result: result) }
}

/// What a check printed. It follows the output while the check runs, and shows what is wrong afterwards.
private struct CheckOutputLines: View {
  let result: CheckRun.Result
  private let lines: [Substring]
  private let errors: [Int]
  private let errorLines: Set<Int>

  init(result: CheckRun.Result) {
    self.result = result
    lines = result.output.isEmpty ? [] : result.output.trimmingTrailingNewline.split(separator: "\n", omittingEmptySubsequences: false)
    errors = result.outcome == nil ? [] : result.errorLines(in: lines)
    errorLines = Set(errors)
  }

  var body: some View {
    ScrollViewReader { proxy in
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          Text(result.command).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
          Text(result.summary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(result.summary).accessibilityIdentifier(
            "check-result")
          Spacer()
          if let first = errors.first {
            Button("Show First Error") { proxy.scrollTo(first, anchor: .center) }.buttonStyle(.link).accessibilityIdentifier("first-error")
          }
          if !lines.isEmpty {
            Button("Copy") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(result.output, forType: .string)
            }.buttonStyle(.link).accessibilityIdentifier("copy-output")
          }
        }.padding(.horizontal, 14).frame(height: 38)
        if lines.isEmpty {
          Text(result.outcome == nil ? "" : "It printed nothing.").foregroundStyle(.secondary).frame(
            maxWidth: .infinity, maxHeight: .infinity)
        } else {
          text.onChange(of: lines.count, initial: true) { if result.isRunning { proxy.scrollTo(lines.count - 1, anchor: .bottom) } }
            .onChange(of: errors.first, initial: true) { _, first in if let first { proxy.scrollTo(first, anchor: .center) } }
        }
      }
    }
  }

  private var text: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        if result.isCut { Text("The beginning was too long to keep.").font(.callout).foregroundStyle(.secondary).padding(.bottom, 8) }
        ForEach(lines.indices, id: \.self) { index in
          Text(lines[index].isEmpty ? " " : String(lines[index])).foregroundStyle(errorLines.contains(index) ? Color.red : .primary)
            .padding(.horizontal, 12).padding(.vertical, 1.5).frame(maxWidth: .infinity, alignment: .leading).background(
              errorLines.contains(index) ? Color.red.opacity(0.13) : .clear)
        }
      }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding(.vertical, 8).overlay {
        RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor))
      }.padding(.horizontal, 14).padding(.bottom, 14)
    }
  }
}

private extension String { var trimmingTrailingNewline: Substring { hasSuffix("\n") ? dropLast() : self[...] } }

extension View {
  /// Asks before commands run that the user hasn’t agreed to.
  func confirmsChecks(of model: CheckModel, in checkout: CheckoutEntry?, workspaces: [WorkspaceRoot], preferences: UserDefaults)
    -> some View
  {
    let confirmation = model.confirmation.flatMap { $0.checkout.id == checkout?.id ? $0 : nil }
    return confirmationDialog(
      "Run the checks of \(confirmation?.repository.name ?? "")?",
      isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { model.confirmation = nil } }), presenting: confirmation
    ) { confirmation in
      Button("Run Checks") { model.approve(confirmation, workspaces: workspaces, preferences: preferences) }.accessibilityIdentifier(
        "confirm-checks")
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "\($0.commands.joined(separator: "\n"))\n\nconfig.yml lists \($0.commands.count == 1 ? "this command" : "these commands"). \($0.commands.count == 1 ? "It can" : "They can") do anything that you can do in a terminal. Logbook asks again when \($0.commands.count == 1 ? "it changes" : "they change")."
      )
    }
  }
}
