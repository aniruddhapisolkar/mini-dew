import Foundation

/// The search engines and the popular sites with a search of their own, hand-picked and each checked
/// (`Resources/site-searches.json`; "bing ⇥" searches Bing). Read once, at the first use of `SiteSearch.builtIn`. An
/// entry that can't be used (no `[searchTerms]`, not https, a keyword taken or too short, one of Dew's own modes) is
/// left out, not fixed up.
extension SiteSearch {
  /// One entry of the file.
  struct Bundled: Decodable {
    let name: String
    let keyword: String
    let template: String
    let category: String
    let hosts: [String]?
  }

  /// Keywords that open Dew's own modes ("agents", "ask"): never a site's.
  static let reservedKeywords: Set<String> = ["agents", "agent", "ask", "/"]

  /// Settings' groups, in order, and their titles.
  public static let categories: [(id: String, title: String)] = [
    ("engine", "Search engines"), ("shopping", "Shopping"), ("reference", "Reference"), ("knowledge", "Research"),
    ("developer", "Developer"), ("news", "News"), ("media", "Movies, music & books"), ("games", "Games"),
    ("travel", "Travel"), ("local", "Places & food"), ("jobs", "Jobs"), ("realestate", "Homes"), ("other", "More"),
  ]

  /// The built-in keywords in Settings' groups (the first few as "Popular", then `categories`' in order), narrowed to
  /// those whose name or keyword has every word of `find`: over 250, one long list would bury them. Settings › General
  /// › Site Search's list.
  public static func settingsGroups(matching find: String) -> [(title: String, sites: [SiteSearch])] {
    let words = find.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    let shown = builtIn.filter { site in words.allSatisfy { site.name.lowercased().contains($0) || site.keyword.contains($0) } }
    var groups: [(title: String, sites: [SiteSearch])] = []
    let first = shown.filter { $0.category == nil }
    if !first.isEmpty { groups.append(("Popular", first)) }
    for category in categories {
      let sites = shown.filter { $0.category == category.id }
      if !sites.isEmpty { groups.append((category.title, sites)) }
    }
    return groups
  }

  /// The file's entries that can be used, in its order; none whose keyword is `taken`.
  static func bundled(taken: Set<String>, data: Data? = nil) -> [SiteSearch] {
    guard let data = data ?? Bundle.dewCore.url(forResource: "site-searches", withExtension: "json").flatMap({ try? Data(contentsOf: $0) }),
          let entries = try? JSONDecoder().decode([Bundled].self, from: data) else { return [] }
    let known = Set(categories.map(\.id))
    var taken = taken.union(reservedKeywords)
    return entries.compactMap { entry in
      let keyword = entry.keyword.lowercased()
      guard keyword.count >= 2, keyword.allSatisfy({ $0.isLetter || $0.isNumber }), !taken.contains(keyword),
            entry.template.contains("[searchTerms]"), entry.template.hasPrefix("https://"),
            let searchHost = Self.host(entry.template), !searchHost.isEmpty else { return nil }
      taken.insert(keyword)
      return SiteSearch(keyword: keyword, name: entry.name, engine: .custom(entry.template),
                        category: known.contains(entry.category) ? entry.category : "other",
                        hosts: (entry.hosts ?? []).compactMap { Self.host($0) })
    }
  }

  /// The category of a search learned from history (`SiteIndex.learned`): never in Settings' groups.
  static let learnedCategory = "learned"

  /// "www."-less, lowercased host of an address or a host.
  static func host(_ addressOrHost: String) -> String? {
    let host = addressOrHost.contains("://") ? URL(string: addressOrHost.replacingOccurrences(of: "[searchTerms]", with: "x"))?.host() : addressOrHost
    return FavoriteCatalog.normalizedHost(host)
  }

  /// Each built-in one by the hosts it searches: its search address's host, and its other hosts. A search engine wins its
  /// host (Google over Google Maps and Images, which search on google.com too), else the first listed.
  static let builtInByHost: [String: SiteSearch] = {
    var map: [String: SiteSearch] = [:]
    for site in builtIn.filter({ $0.category == "engine" }) + builtIn.filter({ $0.category != "engine" }) {
      let own = Self.host(site.engine.searchURLTemplate).map { [$0] } ?? []
      for name in own + site.hosts where map[name] == nil { map[name] = site }
    }
    return map
  }()

  /// The built-in Site Search for a page on `host`, or on one of its subdomains ("en.wikipedia.org" is Wikipedia's) unless
  /// `exactly`. A subdomain is never its search engine's: support.google.com or mail.yahoo.com isn't a web search.
  public static func builtIn(forHost pageHost: String, exactly: Bool = false) -> SiteSearch? {
    guard var name = host(pageHost) else { return nil }
    if let site = builtInByHost[name] { return site }
    guard !exactly else { return nil }
    while let dot = name.firstIndex(of: "."), name[name.index(after: dot)...].contains(".") {
      name = String(name[name.index(after: dot)...])
      if let site = builtInByHost[name], site.category != "engine", !isWebSearch(site) { return site }
    }
    return nil
  }

  /// Google, Google Images and Maps of the first few: they search the whole web from google.com.
  static func isWebSearch(_ site: SiteSearch) -> Bool {
    host(site.engine.searchURLTemplate) == "google.com" || site.keyword == "ddg"
  }
}
