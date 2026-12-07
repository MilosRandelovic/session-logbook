import Foundation

enum SessionTitles {
  static func normalized(_ title: String) -> String? {
    let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.utf8.count <= 512,
      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains)
    else { return nil }
    return value
  }

  // Codex appends rename records to its local title index. Read only the recent bounded tail.
  static func codex(in directory: URL?, matching ids: Set<String>, beforePublication: (() throws -> Void)? = nil) -> [String: String] {
    guard !ids.isEmpty, let directory, let root = try? OwnedDirectory.open(path: directory.path),
      let file = try? root.openRegularFile(named: "session_index.jsonl")
    else { return [:] }
    defer { try? file.close() }
    let limit = 1_048_576
    guard let end = try? file.seekToEnd() else { return [:] }
    let offset = end > UInt64(limit) ? end - UInt64(limit) : 0
    // One look-behind byte distinguishes a complete first record from a partial one.
    let start = offset > 0 ? offset - 1 : 0
    guard (try? file.seek(toOffset: start)) != nil, let bytes = try? file.read(upToCount: limit + (offset > 0 ? 1 : 0)) else { return [:] }
    do { try beforePublication?() } catch { return [:] }
    guard root.matchesCurrentPath else { return [:] }
    let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
    var titles: [String: String] = [:]
    for line in lines.dropFirst(offset == 0 ? 0 : 1) {
      guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let id = record["id"] as? String,
        UUID(uuidString: id) != nil, ids.contains(id), let raw = record["thread_name"] as? String, let title = normalized(raw)
      else { continue }
      titles[id] = title
    }
    return titles
  }
}
