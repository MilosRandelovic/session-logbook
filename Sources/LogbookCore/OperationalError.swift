import Foundation

public func contextualError(_ error: Error, operation: String) -> NSError {
  let cause = error as NSError
  var details = cause.userInfo
  details[NSLocalizedDescriptionKey] = "\(operation): \(cause.localizedDescription)"
  details[NSUnderlyingErrorKey] = cause
  return NSError(domain: cause.domain, code: cause.code, userInfo: details)
}
