import Foundation

/// A change to one file as Git printed it. It keeps every byte, so that a part of it can be handed back to Git.
struct GitPatch: Equatable {
  struct Line: Equatable {
    let kind: FileDifference.Line.Kind
    let text: Data
    /// The last line of a file that doesn’t end in a line break.
    var isUnterminated = false
  }

  struct Hunk: Equatable {
    let oldStart: Int
    let newStart: Int
    let heading: String
    var lines: [Line] = []

    var shown: FileDifference.Hunk {
      var next = (old: oldStart, new: newStart)
      let lines = lines.map { line in
        let isOld = line.kind != .added
        let isNew = line.kind != .removed
        defer { next = (next.old + (isOld ? 1 : 0), next.new + (isNew ? 1 : 0)) }
        return FileDifference.Line(
          kind: line.kind, text: String(decoding: line.text, as: UTF8.self), oldNumber: isOld ? next.old : nil,
          newNumber: isNew ? next.new : nil)
      }
      return .init(heading: heading, lines: lines)
    }
  }

  /// What a part of a change is applied to.
  enum Target {
    /// The file before the change, which gets the picked lines.
    case old
    /// The file after the change, which loses them.
    case new
  }

  private(set) var hunks: [Hunk] = []
  private(set) var isBinary = false
  /// Git printed nothing at all, not even what it says of a file whose permissions changed.
  private(set) var isEmpty = false

  /// A link that Git doesn’t know yet, whose contents are the path it leads to.
  init(linkTo target: String) {
    hunks = [Hunk(oldStart: 0, newStart: 1, heading: "", lines: [Line(kind: .added, text: Data(target.utf8), isUnterminated: true)])]
  }

  init(_ output: Data) throws {
    isEmpty = output.isEmpty
    var remaining = (old: 0, new: 0)
    // Only LF ends a line here: a carriage return belongs to the file’s own text.
    for line in output.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
      if line.first == UInt8(ascii: "\\"), let last = hunks.last?.lines.indices.last {
        hunks[hunks.count - 1].lines[last].isUnterminated = true
        continue
      }
      if remaining.old == 0 && remaining.new == 0 {
        if line.starts(with: "@@ ".utf8) {
          guard let start = Self.hunkStart(String(decoding: line, as: UTF8.self)) else { throw Self.unreadable }
          remaining = start.counts
          hunks.append(Hunk(oldStart: start.numbers.old, newStart: start.numbers.new, heading: start.heading))
        } else if line.starts(with: "Binary files ".utf8) {
          isBinary = true
          return
        }
        continue
      }
      let kind: FileDifference.Line.Kind
      switch line.first {
      case UInt8(ascii: "+"): kind = .added
      case UInt8(ascii: "-"): kind = .removed
      case UInt8(ascii: " "): kind = .context
      default: throw Self.unreadable
      }
      if kind != .added { remaining.old -= 1 }
      if kind != .removed { remaining.new -= 1 }
      hunks[hunks.count - 1].lines.append(Line(kind: kind, text: Data(line.dropFirst())))
    }
    guard remaining.old == 0, remaining.new == 0 else { throw Self.unreadable }
  }

  var difference: FileDifference { isEmpty ? .gone : isBinary ? .binary : .text(hunks.map(\.shown)) }

  /// A patch with only the picked lines of a hunk, counted from its first line. `mode` is that of a file which `target` doesn’t have yet.
  static func part(of hunk: Hunk, picking picked: Set<Int>, path: String, target: Target, creatingWithMode mode: String? = nil) throws
    -> Data
  {
    var lines: [Line] = []
    var run: [(line: Line, isPicked: Bool)] = []
    for (index, line) in hunk.lines.enumerated() {
      if line.kind == .context {
        lines += Self.part(of: run, target: target) + [line]
        run = []
      } else {
        run.append((line, picked.contains(index)))
      }
    }
    lines += Self.part(of: run, target: target)
    let old = lines.filter { $0.kind != .added }
    let new = lines.filter { $0.kind != .removed }
    guard !old.dropLast().contains(where: \.isUnterminated), !new.dropLast().contains(where: \.isUnterminated) else {
      throw LogbookError.invalid("The file didn’t end in a line break, so these lines can only be used together with the last one.")
    }
    let (before, after) = (quoted("a/" + path), quoted("b/" + path))
    var patch = Data("diff --git \(before) \(after)\n".utf8)
    if let mode { patch += Data("new file mode \(mode)\n".utf8) }
    patch += Data("--- \(mode == nil ? before : "/dev/null")\n+++ \(after)\n".utf8)
    patch += Data("@@ -\(hunk.oldStart),\(old.count) +\(hunk.newStart),\(new.count) @@\n".utf8)
    for line in lines {
      let sign = [.context: " ", .added: "+", .removed: "-"][line.kind] ?? " "
      patch += Data(sign.utf8) + line.text + Data("\n".utf8)
      if line.isUnterminated { patch += Data("\\ No newline at end of file\n".utf8) }
    }
    return patch
  }

  /// The part of a patch for one run of changed lines. A picked line is changed. Any other stays as context when the target has it, and is
  /// left out when it doesn’t.
  ///
  /// Git prints what was removed before what was added, so nothing says which line took the place of which. The picked lines that the target
  /// lacks go where the picked ones that it has are, and otherwise where their number in the run suggests.
  private static func part(of run: [(line: Line, isPicked: Bool)], target: Target) -> [Line] {
    let missing: FileDifference.Line.Kind = target == .old ? .added : .removed
    let there = run.filter { $0.line.kind != missing }
    let lacking = run.filter { $0.line.kind == missing }
    guard let first = lacking.firstIndex(where: \.isPicked) else { return there.map(kept) }
    let paired = target == .old ? there.lastIndex(where: \.isPicked).map { $0 + 1 } : there.firstIndex(where: \.isPicked)
    let position = paired ?? min(first, there.count)
    return there[..<position].map(kept) + lacking.filter(\.isPicked).map(\.line) + there[position...].map(kept)
  }

  private static func kept(_ line: Line, isPicked: Bool) -> Line {
    isPicked ? line : Line(kind: .context, text: line.text, isUnterminated: line.isUnterminated)
  }

  /// A path the way Git writes one that has unusual characters, which it also reads when there are none.
  private static func quoted(_ path: String) -> String {
    let escaped = path.utf8.map { byte -> String in
      switch byte {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"): "\\" + String(UnicodeScalar(byte))
      case 0x20..<0x7F: String(UnicodeScalar(byte))
      default: "\\" + String(repeating: "0", count: byte < 0o10 ? 2 : byte < 0o100 ? 1 : 0) + String(byte, radix: 8)
      }
    }
    return "\"" + escaped.joined() + "\""
  }

  /// `@@ -28,3 +28,4 @@ heading`, where a count of one is left out.
  private static func hunkStart(_ line: String) -> (counts: (old: Int, new: Int), numbers: (old: Int, new: Int), heading: String)? {
    let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
    guard parts.count >= 4, parts[3] == "@@", let old = range(parts[1], sign: "-"), let new = range(parts[2], sign: "+") else { return nil }
    return ((old.count, new.count), (old.start, new.start), parts.count == 5 ? String(parts[4]) : "")
  }

  private static func range(_ text: Substring, sign: Character) -> (start: Int, count: Int)? {
    guard text.first == sign else { return nil }
    let values = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
    guard let start = values.first ?? nil, values.count <= 2, let count = values.count == 2 ? values[1] : 1 else { return nil }
    return (start, count)
  }

  private static var unreadable: LogbookError { RepositoryContentsParser.unreadable("file") }
}
