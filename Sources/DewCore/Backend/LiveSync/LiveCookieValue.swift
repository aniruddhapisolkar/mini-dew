import Foundation

/// A cookie as a `cookies` record's set holds it (`LiveCookies`). Foundation and `CookieRecord` only: the iOS app
/// compiles this file by path to read the Mac's cookies from records.
public enum LiveCookieValue {
  /// The record's one field: the site's cookies, an array of `value(_:)`s.
  public static let field = "cookies"

  /// An expiry to the day, rounded up: a cookie whose expiry moves on with each visit changes its set once a day, not
  /// with every read.
  static func expiryDay(_ date: Date?) -> Double {
    let t = date?.timeIntervalSince1970 ?? 0
    return (t / 86_400).rounded(.up) * 86_400
  }

  public static func value(_ c: CookieRecord) -> LiveValue {
    var o: [String: LiveValue] = [
      "name": .string(c.name), "domain": .string(c.domain.lowercased()), "path": .string(c.path.isEmpty ? "/" : c.path),
      "value": .string(c.value), "expires": .number(expiryDay(c.expiresDate)),
    ]
    if c.isSecure { o["secure"] = .bool(true) }
    if c.isHTTPOnly { o["httpOnly"] = .bool(true) }
    if c.sameSite != .unspecified { o["sameSite"] = .string(c.sameSite.rawValue) }
    if c.priority != .medium { o["priority"] = .string(c.priority.rawValue) }
    return .object(o)
  }

  public static func cookie(_ value: LiveValue) -> CookieRecord? {
    guard let o = value.object, let name = o["name"]?.string, let domain = o["domain"]?.string, let path = o["path"]?.string else { return nil }
    return CookieRecord(domain: domain, name: name, path: path, value: o["value"]?.string ?? "", isSecure: o["secure"]?.bool ?? false,
                        isHTTPOnly: o["httpOnly"]?.bool ?? false,
                        sameSite: o["sameSite"]?.string.flatMap(CookieRecord.SameSite.init(rawValue:)) ?? .unspecified,
                        expiresDate: o["expires"]?.number.map(Date.init(timeIntervalSince1970:)),
                        priority: o["priority"]?.string.flatMap(CookieRecord.Priority.init(rawValue:)) ?? .medium)
  }
}
