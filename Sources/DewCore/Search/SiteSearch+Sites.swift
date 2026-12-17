import Foundation

/// Site Search for the sites that have a search of their own; the rest complete on Tab. Two sources, best first:
/// 1. The built-in keywords and yours (Settings › General › Site Search).
/// 2. A site's own search, learned from your history (a site is added once you've searched there): a page
///    address with a search parameter (`/search?query=…`, `?q=…`) is that site's search address.
/// A site with neither has no Site Search: your engine limited to it (`site:…`) isn't the site's search.
/// A web app of the catalog (Slack, YouTube, Spotify…) has its own scope instead, with its places and its own search.
extension SiteSearch {
  /// Query names that always hold what was searched; `weakKeys` only on a search page ("/search?s=…").
  static let strongKeys: Set<String> = ["q", "query", "search_query", "search", "searchterm", "search_term", "keyword", "keywords"]
  static let weakKeys: Set<String> = ["s", "k", "p", "term", "text", "kw", "wd", "find"]
  /// Parameters of one visit, not of the search (a page of results, tracking): left out of a learned address.
  static let visitKeys: Set<String> = ["page", "offset", "start", "cursor", "ref", "ref_", "fbclid", "gclid", "sid", "session",
                                       "_", "ts", "t", "from", "source", "src"]
  /// Search engines themselves: your default engine already searches them.
  static let engineHosts: [String] = ["google.", "bing.com", "duckduckgo.com", "yahoo.com", "baidu.com", "yandex.", "ecosia.org",
                                      "search.brave.com", "perplexity.ai", "chatgpt.com", "kagi.com", "startpage.com"]

  /// What history says about sites, read in one pass (a presentation's worth: the bar builds it once): each host's
  /// search addresses with their use, and the names its pages give themselves.
  public struct SiteIndex: Sendable {
    var templates: [String: [String: Double]] = [:]
    var titleNames: [String: [String: Int]] = [:]
    var pages: [String: Int] = [:]

    public init(history: [HistoryEntry], limit: Int = 5000) {
      for entry in history.prefix(limit) {
        guard let host = entry.url.host()?.lowercased() else { continue }
        pages[host, default: 0] += 1
        if let name = SiteSearch.titleSuffix(entry.lastVisitTitle) { titleNames[host, default: [:]][name, default: 0] += 1 }
        if let template = SiteSearch.searchTemplate(in: entry.url) {
          templates[host, default: [:]][template, default: 0] += max(entry.visitScore, 1)
        }
      }
    }

    /// A site's name as its pages call themselves ("Demo Day RSVP | Bookface" → "Bookface"), else its address's
    /// ("bookface.ycombinator.com" → "Bookface").
    public func name(for host: String) -> String {
      if let (name, count) = titleNames[host]?.max(by: { $0.value < $1.value }), count >= 2,
         Double(count) >= Double(pages[host] ?? 0) * 0.3 { return name }
      let labels = host.split(separator: ".").map(String.init).filter { !["www", "m", "app", "web", "en"].contains($0) }
      let label = labels.count > 2 ? labels[0] : labels.first ?? host
      return label.prefix(1).uppercased() + label.dropFirst()
    }

    /// The sites you've searched on and their search addresses, most used first: one per site, each keyword once (a
    /// second site of the same name gets its address's: "docs" for docs.alpha.com, "docsbeta" for docs.beta.com).
    /// None on a site whose built-in keyword is turned off (`off`): off, Dew offers no search for it unless it's yours.
    public func learned(taken: Set<String>, off: Set<String> = []) -> [SiteSearch] {
      var taken = taken
      struct Site { let host: String; let uses: [String: Double]; let total: Double }
      var sites: [Site] = []
      for (host, uses) in templates {
        let total: Double = uses.values.reduce(0, +)
        sites.append(Site(host: host, uses: uses, total: total))
      }
      sites.sort { (a: Site, b: Site) -> Bool in a.total != b.total ? a.total > b.total : a.host < b.host }
      var out: [SiteSearch] = []
      for site in sites {
        let host = site.host
        if !off.isEmpty, let builtIn = SiteSearch.builtIn(forHost: host), off.contains(builtIn.keyword) { continue }
        // The most used address; on a tie, the first in order.
        let byUse: [(key: String, value: Double)] = site.uses.sorted { (a, b) -> Bool in a.value != b.value ? a.value > b.value : a.key < b.key }
        guard let best = byUse.first?.key else { continue }
        let name = name(for: host)
        var keyword = SiteSearch.keyword(for: name)
        if keyword.isEmpty || taken.contains(keyword) {
          keyword = SiteSearch.keyword(for: host.split(separator: ".").dropLast().filter { $0 != "www" }.joined())
        }
        guard !keyword.isEmpty, !taken.contains(keyword) else { continue }
        taken.insert(keyword)
        out.append(SiteSearch(keyword: keyword, name: name, engine: .custom(best), category: SiteSearch.learnedCategory))
      }
      return out
    }
  }

  /// The sites you've searched on (`SiteIndex.learned`), none named as a built-in keyword.
  public static func learned(from history: [HistoryEntry], limit: Int = 5000) -> [SiteSearch] {
    SiteIndex(history: history, limit: limit).learned(taken: Set(builtIn.map(\.keyword)))
  }

  /// The search address a page address shows (`https://bookface.ycombinator.com/search?query=[searchTerms]&tab=posts`),
  /// when it's a search on a site Site Search covers: its port, path and other parameters kept as they were, what was
  /// searched replaced, a visit's own parameters (a page of results, tracking) left out.
  static func searchTemplate(in url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host()?.lowercased(),
          !engineHosts.contains(where: { host.contains($0) }), AppScopes.app(for: url) == nil,
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let items = components.percentEncodedQueryItems else { return nil }
    let path = components.percentEncodedPath
    let searchPage = ["search", "find", "results"].contains { path.lowercased().contains($0) }
    guard let index = items.firstIndex(where: { item in
      let key = item.name.lowercased()
      guard strongKeys.contains(key) || (searchPage && weakKeys.contains(key)),
            let value = item.value?.removingPercentEncoding?.trimmingCharacters(in: .whitespaces) else { return false }
      return !value.isEmpty && value.count <= 120 && !value.contains("://")
    }) else { return nil }
    let query = items.enumerated().compactMap { offset, item -> String? in
      if offset == index { return "\(item.name)=[searchTerms]" }
      let key = item.name.lowercased()
      guard !visitKeys.contains(key), !key.hasPrefix("utm_") else { return nil }
      return item.value.map { "\(item.name)=\($0)" } ?? item.name
    }
    let port = components.port.map { ":\($0)" } ?? ""
    return "\(scheme)://\(host)\(port)\(path)?\(query.joined(separator: "&"))"
  }

  /// The site's name at the end of a page title ("Demo Day RSVP | Bookface" → "Bookface"), when there is one.
  static func titleSuffix(_ title: String) -> String? {
    for separator in [" | ", " - ", " – ", " — ", " · "] {
      guard let range = title.range(of: separator, options: .backwards) else { continue }
      let last = title[range.upperBound...].trimmingCharacters(in: .whitespaces)
      return !last.isEmpty && last.count <= 30 ? last : nil
    }
    return nil
  }

  /// The keyword that names a site's search: its name in lowercase letters and digits ("Hacker News" → "hackernews").
  static func keyword(for name: String) -> String {
    String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(Character.init))
  }
}
