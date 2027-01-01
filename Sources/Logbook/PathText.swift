/// Paths and names of references are cut at bytes. A combining mark at the start of a name makes one character with the slash before it, which
/// is then no slash to look for.
extension String {
  /// The rest of a path that is inside a folder.
  func path(below folder: String) -> String? {
    let prefix = folder + "/"
    guard utf8.starts(with: prefix.utf8) else { return nil }
    return String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
  }

  var pathComponents: [String] { utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) } }
}
