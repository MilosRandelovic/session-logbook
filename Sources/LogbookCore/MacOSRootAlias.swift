import Foundation

package func macOSRootAlias(_ path: String) -> String {
  for root in ["/var", "/tmp", "/etc"] where path == root || path.utf8.starts(with: (root + "/").utf8) { return "/private" + path }
  return path
}
