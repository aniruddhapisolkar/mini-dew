import Foundation

/// Preferences › Websites › Data: one row per site, including cookie-only fallback records.
public enum WebsiteDataCatalog {
  public static func records(from cookies: [CookieRecord]) -> [WebsiteDataRecord] {
    let sites = Set(cookies.compactMap { site(ofCookieDomain: $0.domain) })
    return sites.sorted().map { WebsiteDataRecord(domain: $0, kinds: ["Cookies"]) }
  }

  public static func merged(_ records: [WebsiteDataRecord]) -> [WebsiteDataRecord] {
    var bySite: [String: Set<String>] = [:]
    for record in records { bySite[record.domain, default: []].formUnion(record.kinds) }
    return bySite.keys.sorted().map { WebsiteDataRecord(domain: $0, kinds: bySite[$0, default: []].sorted()) }
  }

  /// The site a cookie belongs to ("github.com" for ".github.com" or "api.github.com").
  public static func site(ofCookieDomain domain: String) -> String? {
    var host = domain.lowercased()
    while host.hasPrefix(".") { host.removeFirst() }
    guard !host.isEmpty else { return nil }
    return SiteMatching.site(of: host)
  }

  public static func cookie(domain: String, isIn sites: Set<String>) -> Bool {
    site(ofCookieDomain: domain).map(sites.contains) ?? false
  }

  /// Origins whose storage is cleared for a site (http / https, with and without "www.").
  public static func origins(of site: String) -> [String] {
    ["https://\(site)", "https://www.\(site)", "http://\(site)", "http://www.\(site)"]
  }
}
