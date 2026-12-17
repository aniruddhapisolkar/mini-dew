import Foundation

/// Links Dew handles itself instead of loading a page: a sign-in link (`DewMagicLink`) and a report's link. A launch that
/// brings one opens no tab or mini-window for it, as for a `dew://` address.
///
/// A report's link is `<api>/reports/<code>` (clicked in a page, or opened by another app while Dew is the default
/// browser) or `dew://report/<code>` (the Open in Dew button on the page that link shows in other browsers). It carries
/// the code alone: Dew shows a report only to the account that sent it.
public enum DewOwnLink: Equatable, Sendable {
  case signIn(DewMagicLink)
  /// A report, by its code (`DEW-7K2M`).
  case report(code: String)

  /// The `dew://` addresses Dew answers when another app opens them, by their host. Any other `dew://` from outside
  /// brings Dew forward and opens nothing: Dew's own pages open only from inside Dew.
  static let fromOtherApps: Set<String> = ["report"]

  /// The link `url` is, or nil. `apiBase`: the configured server (nil: none configured, so `dew://` links only).
  public static func parse(_ url: URL, apiBase: URL?) -> DewOwnLink? {
    let scheme = url.scheme?.lowercased()
    if scheme == BrowserTab.internalScheme {
      let host = url.host(percentEncoded: false)?.lowercased() ?? ""
      guard fromOtherApps.contains(host) else { return nil }
      let parts = url.path(percentEncoded: false).split(separator: "/").map(String.init)
      return host == "report" && parts.count == 1 ? reportCode(parts[0]).map { .report(code: $0) } : nil
    }
    guard let apiBase else { return nil }
    if let link = DewMagicLink.parse(url, apiBase: apiBase) { return .signIn(link) }
    guard ["http", "https"].contains(scheme ?? ""),
          url.host(percentEncoded: false)?.lowercased() == apiBase.host(percentEncoded: false)?.lowercased(),
          url.port == apiBase.port else { return nil }
    let base = apiBase.path.hasSuffix("/") ? String(apiBase.path.dropLast()) : apiBase.path
    let path = url.path(percentEncoded: false)
    guard path.hasPrefix(base + "/reports/") else { return nil }
    let rest = path.dropFirst(base.count + "/reports/".count).split(separator: "/", omittingEmptySubsequences: false)
    return rest.count == 1 ? reportCode(String(rest[0])).map { .report(code: $0) } : nil
  }

  /// `url` is one of Dew's own links.
  public static func isOwn(_ url: URL, apiBase: URL?) -> Bool { parse(url, apiBase: apiBase) != nil }

  static let codeAlphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

  /// A report's code as the server writes it (`DEW-7K2M`), read the way the server reads one: any case, with or without
  /// `DEW-`, I and L as 1, O as 0. Nil when it can't be one.
  public static func reportCode(_ text: String) -> String? {
    var body = text.trimmingCharacters(in: .whitespaces).uppercased()
    if body.hasPrefix("DEW-") || body.hasPrefix("DEW ") { body.removeFirst(4) } else if body.hasPrefix("DEW") { body.removeFirst(3) }
    body = body.replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "L", with: "1").replacingOccurrences(of: "O", with: "0")
    return body.count == 4 && body.allSatisfy(codeAlphabet.contains) ? "DEW-\(body)" : nil
  }
}
