import Foundation

// Git's record terminator is ASCII LF; Unicode newline characters can belong to a literal ref or path.
enum GitOutput {
  static func line(from data: Data) -> String? { String(data: data.last == 0x0a ? data.dropLast() : data, encoding: .utf8) }

  static func line(from text: String) -> String { text.utf8.last == 0x0a ? String(decoding: text.utf8.dropLast(), as: UTF8.self) : text }

  // Full namespaces avoid Git's ambiguity-dependent shortening; names retain their literal bytes.
  static func referenceName(_ reference: String, under namespace: String) -> String? {
    guard reference.utf8.starts(with: namespace.utf8) else { return nil }
    let name = String(decoding: reference.utf8.dropFirst(namespace.utf8.count), as: UTF8.self)
    return name.isEmpty ? nil : name
  }
}
