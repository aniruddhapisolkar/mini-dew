import Foundation

/// Host parsing and site grouping. Passwords use the bundled Public Suffix List rather than the approximate site
/// grouping used elsewhere.
public enum SiteMatching {
  static let multiLabelSuffixes: Set<String> = [
    "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "net.uk", "ltd.uk", "plc.uk",
    "com.au", "net.au", "org.au", "edu.au", "gov.au", "co.nz", "org.nz", "net.nz",
    "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "co.kr", "or.kr", "co.in", "net.in", "org.in", "co.id", "co.il", "co.th",
    "com.br", "net.br", "org.br", "com.mx", "com.ar", "com.co", "com.pe", "com.cn", "net.cn", "org.cn", "com.hk", "com.tw",
    "com.sg", "com.my", "com.ph", "com.tr", "com.ua", "com.pl", "co.za", "com.eg", "com.sa", "com.vn", "com.pk", "com.ng",
    "github.io", "gitlab.io", "herokuapp.com", "vercel.app", "netlify.app", "pages.dev", "workers.dev", "web.app",
    "firebaseapp.com", "appspot.com", "blogspot.com", "azurewebsites.net", "cloudfront.net", "amazonaws.com", "glitch.me",
    "onrender.com", "fly.dev", "repl.co", "ngrok.io", "ngrok-free.app",
  ]

  /// Lowercased host without a trailing dot / port / scheme; nil when empty or not a plausible host.
  public static func normalizedHost(_ raw: String) -> String? {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if text.contains("://"), let host = URL(string: text)?.host { text = host }
    if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
    if let colon = text.lastIndex(of: ":"), !text.contains("]"), text[text.index(after: colon)...].allSatisfy(\.isNumber) {
      text = String(text[..<colon])
    }
    while text.hasSuffix(".") { text.removeLast() }
    guard !text.isEmpty, !text.contains(" "), text.allSatisfy({ $0.isLetter || $0.isNumber || "-.[]:_".contains($0) }) else { return nil }
    return text
  }

  /// Host of a page / frame URL (http(s) only).
  public static func host(of url: URL?) -> String? {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = url.host else { return nil }
    return normalizedHost(host)
  }

  /// Registrable-domain approximation: the last two labels, three under a multi-label public suffix; IPs and
  /// single-label hosts are their own site.
  public static func site(of host: String) -> String {
    let host = normalizedHost(host) ?? host.lowercased()
    if host.allSatisfy({ $0.isNumber || $0 == "." }) || host.contains(":") { return host }
    let labels = host.split(separator: ".")
    guard labels.count > 2 else { return host }
    let lastTwo = labels.suffix(2).joined(separator: ".")
    let count = multiLabelSuffixes.contains(lastTwo) ? 3 : 2
    return labels.suffix(count).joined(separator: ".")
  }

  public static func sameSite(_ lhs: String, _ rhs: String) -> Bool {
    site(of: lhs) == site(of: rhs)
  }

  static func samePasswordSite(_ lhs: String, _ rhs: String) -> Bool {
    registrableSite(of: lhs) == registrableSite(of: rhs)
  }

  /// Use the full public suffix list, keeping the exact host when the registry or hosting suffix is unknown.
  static func registrableSite(of raw: String) -> String {
    let host = normalizedHost(raw) ?? raw.lowercased()
    guard !host.allSatisfy({ $0.isNumber || $0 == "." }), !host.contains(":"),
          let ascii = PublicSuffixList.asciiHost(host) else { return host }
    return PublicSuffixList.bundledList?.registrableDomain(of: ascii, requiresKnownSuffix: true) ?? ascii
  }

  /// Logins for a page host: exact host matches first, then the rest of the site; within each, usernames starting
  /// with what the user typed first (old behavior), then alphabetical.
  public static func credentials(_ all: [SavedCredential], forPageHost pageHost: String, typedUsername: String = "") -> [SavedCredential] {
    guard let host = normalizedHost(pageHost) else { return [] }
    let typed = typedUsername.lowercased()
    let pageSite = registrableSite(of: host)
    return all
      .filter { registrableSite(of: $0.host) == pageSite }
      .sorted { lhs, rhs in
        func key(_ c: SavedCredential) -> (Int, Int, String, String) {
          (c.host == host ? 0 : 1, !typed.isEmpty && c.username.lowercased().hasPrefix(typed) ? 0 : 1, c.username.lowercased(), c.host)
        }
        return key(lhs) < key(rhs)
      }
  }
}
