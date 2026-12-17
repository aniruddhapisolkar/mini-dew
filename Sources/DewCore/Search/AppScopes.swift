import Foundation

/// A place inside a web app the person has been: a Slack channel, a Notion page, a GitHub repository. Found in their own
/// history and open pages, on this Mac (`AppScopes.places`): nothing is asked of the app or sent anywhere.
public struct AppPlace: Hashable, Sendable {
  /// What it is, singular: "Channel", "DM", "Workspace", "Page", "Repository".
  public var kind: String
  public var name: String
  public var url: URL
  /// Where it is, when the app has more than one of those: Slack's workspace, a repository's owner.
  public var detail: String?
  /// How much it's used (history's visit score, summed over its addresses).
  public var score: Double
  public var lastVisit: Date?
  /// One of its pages is open.
  public var isOpen: Bool

  public init(kind: String, name: String, url: URL, detail: String? = nil, score: Double = 0, lastVisit: Date? = nil, isOpen: Bool = false) {
    self.kind = kind; self.name = name; self.url = url; self.detail = detail; self.score = score; self.lastVisit = lastVisit
    self.isOpen = isOpen
  }
}

/// Something to do in the app straight from the bar: "New message", "New issue".
public struct AppAction: Hashable, Sendable {
  public var title: String
  public var url: URL
  /// SF Symbol.
  public var symbol: String
  public init(_ title: String, _ url: String, symbol: String = "plus") {
    self.title = title; self.url = URL(string: url)!; self.symbol = symbol
  }
}

/// What the bar knows of one web app, so it can go to a place in it and act there (Slack's workspace, a DM or a
/// channel): how to read a place from a page of it (its address and title), its own search, and its actions. Apps of
/// the favorite catalog without one get the generic reading: every page of the app, by its title.
public struct AppScope: Sendable {
  /// `FavoriteCatalog.App.id` (its lowercased name).
  public let appID: String
  /// Kinds of places in the order they're listed ("Workspace", "Channel", "DM").
  public let kinds: [String]
  /// The app's own search, with `[searchTerms]`.
  public let search: String?
  public let actions: [AppAction]
  /// Reads a place from a page of the app (its address, its title as the page gives it), or nil: not a place (a
  /// settings page, a search).
  public let place: @Sendable (_ url: URL, _ title: String) -> (kind: String, name: String, detail: String?, url: URL)?

  public init(_ appID: String, kinds: [String], search: String? = nil, actions: [AppAction] = [],
              place: @escaping @Sendable (_ url: URL, _ title: String) -> (kind: String, name: String, detail: String?, url: URL)?) {
    self.appID = appID; self.kinds = kinds; self.search = search; self.actions = actions; self.place = place
  }
}

public enum AppScopes {
  /// Every app with its own reading: the four here, the work apps (`workScopes`) and the rest (`moreScopes`).
  static let registered: [String: AppScope] = {
    var map: [String: AppScope] = [:]
    for scope in coreScopes + workScopes + moreScopes where map[scope.appID] == nil { map[scope.appID] = scope }
    return map
  }()

  /// The app's scope: its own, else the generic one (every page of it, by title; its address without "#…").
  public static func scope(for appID: String) -> AppScope {
    registered[appID] ?? AppScope(appID, kinds: ["Page"]) { url, title in
      guard url.path.count > 1 || url.query != nil else { return nil }
      let name = cleanTitle(title, appName: app(id: appID)?.name)
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
      parts?.fragment = nil
      return name.isEmpty ? nil : ("Page", name, nil, parts?.url ?? url)
    }
  }

  public static func app(id: String) -> FavoriteCatalog.App? { FavoriteCatalog.appByID[id] }

  /// Whether `url` belongs to a web app with a dedicated registered `AppScope` (Slack, Notion, GitHub, Linear, …).
  public static func hasRegisteredScope(for url: URL?) -> Bool {
    guard let app = app(for: url) else { return false }
    return registered[app.id] != nil
  }

  /// The catalog app a page belongs to (its host, without "www."; a subdomain of an app's host counts, as Slack's
  /// `northwind.slack.com`).
  public static func app(for url: URL?) -> FavoriteCatalog.App? {
    guard let host = FavoriteCatalog.normalizedHost(url?.host()) else { return nil }
    // Docs, Sheets and Slides share one host: the path says which.
    if host == "docs.google.com", let path = url?.path {
      if path.hasPrefix("/spreadsheets") { return app(id: "google sheets") }
      if path.hasPrefix("/presentation") { return app(id: "google slides") }
      if path.hasPrefix("/document") { return app(id: "google docs") }
    }
    // iCloud's apps share one host too: Notes is its own app, the rest stay iCloud Mail's.
    if host == "icloud.com", url?.path.hasPrefix("/notes") == true { return app(id: "apple notes") }
    return app(forNormalizedHost: host)
  }

  /// Whether `app(for:)` inspects the URL path for this normalized host (keep in sync with `app(for:)`).
  static func usesPath(forNormalizedHost host: String) -> Bool {
    host == "docs.google.com" || host == "icloud.com"
  }

  /// The catalog app a bare domain/host belongs to (without constructing a `URL` for each domain).
  public static func app(forHost rawHost: String?) -> FavoriteCatalog.App? {
    guard let host = FavoriteCatalog.normalizedHost(rawHost) else { return nil }
    return app(forNormalizedHost: host)
  }

  static func app(forNormalizedHost host: String) -> FavoriteCatalog.App? {
    if let app = FavoriteCatalog.appByHost[host] { return app }
    var parts = host.split(separator: ".")
    while parts.count > 2 {
      parts.removeFirst()
      if let app = FavoriteCatalog.appByHost[parts.joined(separator: ".")] { return app }
    }
    return nil
  }

  /// The app's places from history and open pages, most used first; one per place (its addresses merged). `isOpen` says
  /// which of `tabs` make a place "open" (the others still name places, as history does).
  public static func places(appID: String, history: [HistoryEntry], tabs: [TabSummary], limit: Int = 5000,
                            isOpen: (TabSummary) -> Bool = { _ in true }) -> [AppPlace] {
    guard let app = app(id: appID) else { return [] }
    let scope = scope(for: appID)
    func belongs(_ url: URL) -> Bool { Self.app(for: url)?.id == app.id }
    var byKey: [String: AppPlace] = [:]
    var order: [String] = []
    // One row per place, keyed by its address as the app's reading gives it (a channel titled "general" one day and by
    // its unread count the next is one channel; two documents both named "Untitled" are two).
    func add(_ url: URL, _ title: String, score: Double, lastVisit: Date?, open: Bool) {
      // (Past searches aren't places, as the generic reading goes: an app's own reading decides, Perplexity's threads live
      // under /search/.)
      guard belongs(url), registered[appID] != nil || !LazySearchScoring.isSearchResultsPage(url),
            let found = scope.place(url, title), !isNoise(found.name),
            // (A page titled only by the app names no place, in the generic reading; an app's own reading decides: Bluesky's
            // own profile is a place.)
            registered[appID] != nil || found.name.caseInsensitiveCompare(app.name) != .orderedSame else { return }
      let key = found.url.absoluteString
      if var place = byKey[key] {
        place.score += score
        if let lastVisit, place.lastVisit.map({ lastVisit > $0 }) ?? true { place.lastVisit = lastVisit }
        place.isOpen = place.isOpen || open
        byKey[key] = place
      } else {
        byKey[key] = AppPlace(kind: found.kind, name: found.name, url: found.url, detail: found.detail, score: score,
                              lastVisit: lastVisit, isOpen: open)
        order.append(key)
      }
    }
    // An open page by the title its app gave it, not a name the person gave the tab ("our slack" isn't a channel).
    for tab in tabs { if let url = tab.url { add(url, tab.title.isEmpty ? tab.overriddenTitle ?? "" : tab.title, score: 0, lastVisit: tab.lastAccessed, open: isOpen(tab)) } }
    for entry in history { add(entry.url, entry.displayTitle, score: entry.visitScore, lastVisit: entry.lastVisit, open: false) }
    let places = order.compactMap { byKey[$0] }
    return Array(LazySearchRanking.stableSorted(places) { a, b in
      (a.isOpen ? 1 : 0, a.score) > (b.isOpen ? 1 : 0, b.score)
    }.prefix(limit))
  }

  /// Names that aren't a place's: an app's unread count standing in for its title ("2 new items", "3 new messages").
  /// (A bare number can be one: Zoom names a meeting by its id.)
  static func isNoise(_ name: String) -> Bool {
    let words = name.lowercased().split(separator: " ")
    guard words.count <= 4, let first = words.first, Int(first) != nil else { return false }
    return words.dropFirst().contains { $0.hasPrefix("new") || $0.hasPrefix("unread") }
  }

  /// A page's title without the app's name around it: "general (Channel) - Northwind Labs - Slack" keeps
  /// "general (Channel) - Northwind Labs"; "Roadmap | Notion" → "Roadmap"; "(3) Inbox" → "Inbox".
  public static func cleanTitle(_ title: String, appName: String?) -> String {
    var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    // A count of unread things in front: "(3) Inbox".
    if t.hasPrefix("("), let close = t.firstIndex(of: ")"), t[t.index(after: t.startIndex)..<close].allSatisfy(\.isNumber) {
      t = String(t[t.index(after: close)...]).trimmingCharacters(in: .whitespaces)
    }
    if let appName {
      for separator in [" - ", " – ", " — ", " | ", " · "] {
        if t.lowercased().hasSuffix((separator + appName).lowercased()) { t = String(t.dropLast(separator.count + appName.count)) }
        if t.lowercased().hasPrefix((appName + separator).lowercased()) { t = String(t.dropFirst(separator.count + appName.count)) }
      }
    }
    return t.trimmingCharacters(in: .whitespaces)
  }

  /// The parts of a title split on " - " / " | " / " · " (and the dashes), trimmed.
  public static func titleParts(_ title: String) -> [String] {
    var parts = [title]
    for separator in [" - ", " – ", " — ", " | ", " · "] { parts = parts.flatMap { $0.components(separatedBy: separator) } }
    return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// `url` with only its scheme, host and path (a place's address, without tracking or view state).
  public static func canonical(_ url: URL, keepQuery: Bool = false) -> URL {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    if !keepQuery { parts.query = nil }
    parts.fragment = nil
    return parts.url ?? url
  }

  // MARK: The first four (Slack, Notion; the most used developer apps)

  static let coreScopes: [AppScope] = [slack, notion, github, linear]

  /// Slack: workspaces, channels, DMs and apps. `app.slack.com/client/<team>/<channel>`: a channel id starts with C (G
  /// for an older private one), a DM's (or app DM's) with D. Titles read "general (Channel) - Northwind Labs - Slack",
  /// "Jane (DM) - Northwind Labs - Slack", "GitHub (App) - Northwind Labs - Slack".
  static let slack = AppScope("slack", kinds: ["Workspace", "Channel", "DM", "App"],
                              actions: [AppAction("New message", "https://app.slack.com/client", symbol: "square.and.pencil")]) { url, title in
    // Unread marks in front ("* ", "! ") go; a title that is only a count ("2 new items - Slack") names nothing.
    var bare = title.trimmingCharacters(in: .whitespaces)
    while let first = bare.first, "*!•".contains(first) { bare = String(bare.dropFirst()).trimmingCharacters(in: .whitespaces) }
    let parts = titleParts(cleanTitle(bare, appName: "Slack"))
    // The workspace is the last part that isn't an unread count ("general (Channel) - 3 new items - Northwind Labs").
    let workspace = parts.dropFirst().last { !isNoise($0) }
    let path = url.pathComponents.filter { $0 != "/" }
    func isSlackID(_ value: String, prefixes: String) -> Bool {
      guard let first = value.first, prefixes.contains(first), value.count >= 2 else { return false }
      return value.dropFirst().allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }
    func label(_ first: String?) -> (name: String, isApp: Bool) {
      var name = first ?? ""
      let isApp = name.hasSuffix(" (App)")
      for suffix in [" (Channel)", " (DM)", " (Private channel)", " (Group DM)", " (App)"] where name.hasSuffix(suffix) {
        name = String(name.dropLast(suffix.count))
      }
      if name.hasPrefix("#") { name = String(name.dropFirst()) }
      return (name, isApp)
    }
    if path.first == "client", path.count >= 2 {
      let team = path[1]
      guard isSlackID(team, prefixes: "TE") else { return nil }
      let teamURL = URL(string: "https://app.slack.com/client/\(team)")!
      // The workspace's own page is titled by the workspace alone ("Northwind Labs - Slack").
      guard path.count >= 3 else {
        // (Titled "Slack" alone before it loads: no name yet.)
        return parts.last.flatMap { $0.caseInsensitiveCompare("Slack") == .orderedSame ? nil : ("Workspace", $0, nil, teamURL) }
      }
      let id = path[2]
      let place = URL(string: "https://app.slack.com/client/\(team)/\(id)")!
      let (name, isApp) = label(parts.first)
      guard !name.isEmpty, name.caseInsensitiveCompare("Slack") != .orderedSame else { return nil }
      if isSlackID(id, prefixes: "D") { return (isApp ? "App" : "DM", name, workspace, place) }
      if isSlackID(id, prefixes: "CG") { return ("Channel", name, workspace, place) }
      return nil
    }
    // `<team>.slack.com/archives/<channel>` (drop trailing message permalink segments like `/p1700...`).
    if path.first == "archives", path.count >= 2, isSlackID(path[1], prefixes: "CGD") {
      let (name, isApp) = label(parts.first)
      guard !name.isEmpty, name.caseInsensitiveCompare("Slack") != .orderedSame else { return nil }
      let kind = path[1].hasPrefix("D") ? (isApp ? "App" : "DM") : "Channel"
      var components = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)
      components?.path = "/archives/\(path[1])"
      return (kind, name, workspace, components?.url ?? canonical(url))
    }
    return nil
  }

  /// Notion: pages (`notion.so/<workspace>/<Title>-<32 hex>`), titled by the page.
  static let notion = AppScope("notion", kinds: ["Page"], actions: [AppAction("New page", "https://www.notion.so/new", symbol: "doc.badge.plus")]) { url, title in
    guard let last = url.pathComponents.last, last.count >= 32,
          last.suffix(32).allSatisfy(\.isHexDigit) else { return nil }
    let name = cleanTitle(title, appName: "Notion")
    let workspace = url.pathComponents.count >= 3 ? url.pathComponents[1] : nil
    return name.isEmpty ? nil : ("Page", name, workspace, canonical(url))
  }

  /// GitHub: repositories, pull requests and issues.
  static let github = AppScope("github", kinds: ["Repository", "Pull request", "Issue", "Gist"], search: "https://github.com/search?q=[searchTerms]",
                               actions: [AppAction("New repository", "https://github.com/new", symbol: "plus.square"),
                                         AppAction("New gist", "https://gist.github.com", symbol: "doc.text")]) { url, title in
    let path = url.pathComponents.filter { $0 != "/" }
    // A gist lives on its own host.
    if url.host()?.lowercased() == "gist.github.com" {
      guard path.count >= 2 else { return nil }
      let name = titleParts(cleanTitle(title, appName: "GitHub")).first ?? path[1]
      return ("Gist", name, path[0], canonical(url))
    }
    let reserved: Set<String> = ["settings", "notifications", "search", "marketplace", "explore", "topics", "orgs", "login", "pulls",
                                 "issues", "new", "codespaces", "sponsors", "features", "about", "pricing", "trending"]
    guard path.count >= 2, !reserved.contains(path[0]) else { return nil }
    let repo = "\(path[0])/\(path[1])"
    if path.count >= 4, ["pull", "issues"].contains(path[2]), Int(path[3]) != nil {
      // "Fix the thing by someone · Pull Request #12 · owner/repo"
      var name = titleParts(cleanTitle(title, appName: "GitHub")).first ?? "#\(path[3])"
      if let by = name.range(of: " by ", options: .backwards) { name = String(name[..<by.lowerBound]) }
      let place = URL(string: "https://github.com/\(repo)/\(path[2])/\(path[3])")!
      return (path[2] == "pull" ? "Pull request" : "Issue", name, "\(repo) #\(path[3])", place)
    }
    guard path.count == 2 || ["tree", "blob", "commits", "actions", "pulls", "issues", "releases", "wiki"].contains(path[2]) else { return nil }
    return ("Repository", repo, nil, URL(string: "https://github.com/\(repo)")!)
  }

  /// Linear: issues (`linear.app/<workspace>/issue/ABC-123/<slug>`, titled "ABC-123 Title") and projects.
  static let linear = AppScope("linear", kinds: ["Issue", "Project", "View"],
                               actions: [AppAction("New issue", "https://linear.app/new", symbol: "square.and.pencil")]) { url, title in
    let path = url.pathComponents.filter { $0 != "/" }
    guard path.count >= 3 else { return nil }
    let name = titleParts(cleanTitle(title, appName: "Linear")).first ?? ""
    guard !name.isEmpty else { return nil }
    switch path[1] {
    case "issue": return ("Issue", name, path[2], URL(string: "https://linear.app/\(path[0])/issue/\(path[2])")!)
    case "project": return ("Project", name, path[0], canonical(url))
    case "view", "team": return ("View", name, path[0], canonical(url))
    default: return nil
    }
  }
}
