import Darwin
import Foundation

/// Pure ranking algorithms of the command bar: domain ranking and history-visit grouping.
public enum LazySearchRanking {
  /// The built-in popular domains, scored
  /// `4 − 0.001·rank`.
  public static let defaultDomains: [String] = [
    "google.com", "docs.google.com", "youtube.com", "maps.google.com", "mail.google.com", "facebook.com", "amazon.com", "gmail.com",
    "chat.openai.com", "drive.google.com", "notion.so", "linkedin.com", "reddit.com", "web.whatsapp.com", "calendar.google.com",
    "canva.com", "instagram.com", "twitter.com", "duckduckgo.com", "outlook.office.com", "classroom.google.com", "netflix.com",
    "app.slack.com", "accounts.google.com", "airtable.com", "discord.com", "gitlab.com", "meet.google.com",
    "figma.com", "admin.shopify.com", "stackoverflow.com", "bing.com", "en.wikipedia.org", "messenger.com",
    "app.hubspot.com", "us-east-1.console.aws.amazon.com", "aws.amazon.com", "tiktok.com", "etsy.com", "webflow.com", "overleaf.com",
    "business.facebook.com", "nytimes.com", "one.zoho.com", "twitch.tv", "medium.com", "console.cloud.google.com", "bitbucket.org",
    "web.telegram.org", "vinted.nl", "ecosia.org", "teams.microsoft.com", "studio.youtube.com", "quizlet.com", "coursera.org",
    "translate.google.com", "arxiv.org", "dev.azure.com",
    "yahoo.com", "wikipedia.org", "ebay.com", "live.com", "office.com", "msn.com", "microsoft.com", "apple.com", "paypal.com",
    "whatsapp.com", "pinterest.com", "ikea.com", "adobe.com", "mail.ru", "imdb.com", "craigslist.org", "walmart.com", "target.com",
    "bbc.co.uk", "cnn.com", "dropbox.com", "spotify.com", "open.spotify.com", "sheets.google.com", "booking.com", "airbnb.com",
    "aliexpress.com", "yandex.ru", "vk.com", "samsung.com", "quora.com", "hulu.com", "tumblr.com", "flickr.com", "soundcloud.com",
    "vimeo.com", "dailymotion.com", "bbc.com", "forbes.com", "zoom.us", "indeed.com", "disneyplus.com", "espn.com",
    "steamcommunity.com", "chase.com", "wellsfargo.com", "bankofamerica.com", "cnbc.com", "weather.com", "news.yahoo.com", "cnet.com",
    "usatoday.com", "wsj.com", "buzzfeed.com", "guardian.co.uk", "nbcnews.com", "foxnews.com", "theverge.com", "techcrunch.com",
    "engadget.com", "gizmodo.com", "wired.com", "vice.com", "mashable.com", "zdnet.com", "autotrader.com", "cars.com", "carfax.com",
    "kbb.com", "edmunds.com", "apartments.com", "realtor.com", "zillow.com", "trulia.com", "redfin.com", "homes.com", "rent.com",
    "vrbo.com", "homeaway.com", "expedia.com", "tripadvisor.com", "travelocity.com", "orbitz.com", "priceline.com", "hotels.com",
    "kayak.com", "opodo.com",
  ]

  public struct HistoryDomainInput: Sendable {
    public let domain: String
    /// visitScore × path multiplier (1.0 for site roots, 0.1 for sub-paths).
    public let visitCountScore: Double
    public let lastVisitDate: Date
    public init(domain: String, visitCountScore: Double, lastVisitDate: Date) {
      self.domain = domain; self.visitCountScore = visitCountScore; self.lastVisitDate = lastVisitDate
    }
  }

  public struct SearchCandidate: Sendable {
    public let url: URL?
    public let title: String
    public let visitCountScore: Double
    /// On Shelves (`LazySearchScoring.pageScore` lifts it, as tags did).
    public var isSaved: Bool
    public let hasOverriddenTitle: Bool
    public let isInCurrentWorkspace: Bool
    public let isOpenTab: Bool
    /// Pre-tokenized lowercased title / host (built once per session for speed).
    public let titleTokens: SearchTokens
    public let hostTokens: SearchTokens
    /// Lowercased title and site as UTF-8, for the inside-a-word match (`memmem`, not a Swift substring search per word).
    public let textUTF8: [UInt8]
    /// Precomputed search-results-page check (`LazySearchScoring.isSearchResultsPage`) so keystroke scoring does zero URL parsing.
    public let isSearchResultsPage: Bool
    /// Opaque payload for mapping results back (tab / history entry ids).
    public let key: String

    public init(url: URL?, title: String, visitCountScore: Double, isSaved: Bool = false, hasOverriddenTitle: Bool, isInCurrentWorkspace: Bool,
                isOpenTab: Bool, key: String = "", tokens: CandidateTokens? = nil) {
      self.url = url; self.title = title; self.visitCountScore = visitCountScore; self.isSaved = isSaved
      self.hasOverriddenTitle = hasOverriddenTitle; self.isInCurrentWorkspace = isInCurrentWorkspace; self.isOpenTab = isOpenTab
      let tokens = tokens ?? CandidateTokens(title: title, url: url)
      self.titleTokens = tokens.title
      self.hostTokens = tokens.host
      self.textUTF8 = tokens.text
      self.isSearchResultsPage = tokens.isSearchResultsPage
      self.key = key
    }
  }

  /// Tokenized title + host of a page (the expensive part of a candidate; cached across presentations).
  public struct CandidateTokens: Sendable {
    public let title: SearchTokens
    public let host: SearchTokens
    public let text: [UInt8]
    public let isSearchResultsPage: Bool
    public init(title: String, url: URL?) {
      let lowerTitle = title.lowercased()
      let host = url?.host?.strip(prefix: "www.").lowercased() ?? ""
      self.title = SearchTokens(lowerTitle)
      self.host = SearchTokens(host)
      self.text = Array("\(lowerTitle) \(host)".utf8)
      self.isSearchResultsPage = url.map(LazySearchScoring.isSearchResultsPage) ?? false
    }
  }

  public struct HistoryVisitInput: Sendable, Hashable {
    public let url: URL
    public let title: String
    public let visitDate: Date
    /// Lowercased UTF-8, prepared once (the history filter scans every visit per keystroke).
    public let lowercasedTitleUTF8: [UInt8]
    /// The address without its scheme and "www.", lowercased: History shows it, so typing it finds the page.
    public let lowercasedAddressUTF8: [UInt8]
    /// Title and site: History shows one row a day for pages that look the same.
    public let lookAlikeKey: String
    /// Opaque index back into the caller's visit list.
    public let payload: Int
    public init(url: URL, title: String, visitDate: Date, payload: Int = 0) {
      self.url = url; self.title = title; self.visitDate = visitDate; self.lowercasedTitleUTF8 = Array(title.lowercased().utf8); self.payload = payload
      self.lowercasedAddressUTF8 = Array(url.absoluteString.lowercased().strip(prefix: "http://").strip(prefix: "https://").strip(prefix: "www.").utf8)
      self.lookAlikeKey = "\(title.lowercased())\u{1}\((url.host() ?? "").lowercased().strip(prefix: "www."))"
    }

    private init(_ other: HistoryVisitInput, payload: Int) {
      url = other.url; title = other.title; visitDate = other.visitDate; lowercasedTitleUTF8 = other.lowercasedTitleUTF8
      lowercasedAddressUTF8 = other.lowercasedAddressUTF8; lookAlikeKey = other.lookAlikeKey; self.payload = payload
    }

    /// The same visit at another place in the list, without preparing its text again.
    public func moved(to payload: Int) -> HistoryVisitInput { HistoryVisitInput(self, payload: payload) }

    func matches(_ needle: [UInt8]) -> Bool {
      needle.isEmpty || LazySearchRanking.contains(lowercasedTitleUTF8, needle) || LazySearchRanking.contains(lowercasedAddressUTF8, needle)
    }
  }

  /// Domains for inline autocomplete: history hosts scored `max(1, score × timeDecay)` (decay `10/days` after 10 days)
  /// summed with the defaults' baseline, sorted descending.
  public static func rankDomains(history: [HistoryDomainInput], defaults: [String], now: Date = Date()) -> [String] {
    func timeDecayedScore(_ input: HistoryDomainInput) -> Double {
      let days = now.timeIntervalSince(input.lastVisitDate) / 86400.0
      let decay = days <= 10 ? 1.0 : 10.0 / days
      return max(1, input.visitCountScore * decay)
    }
    var scores: [String: Double] = [:]
    var order: [String: Int] = [:]
    for input in history {
      scores[input.domain, default: 0] += timeDecayedScore(input)
      if order[input.domain] == nil { order[input.domain] = order.count }
    }
    for (index, domain) in defaults.enumerated() {
      scores[domain, default: 0] += 4.0 - Double(index) * 0.001
      if order[domain] == nil { order[domain] = order.count }
    }
    // Ties keep first-seen order.
    return scores.sorted { $0.value != $1.value ? $0.value > $1.value : order[$0.key]! < order[$1.key]! }.map(\.key)
  }

  /// Domain inputs from history entries (site roots count fully, sub-pages 10 %).
  public static func domainInputs(from entries: [HistoryEntry]) -> [HistoryDomainInput] {
    entries.compactMap { entry in
      guard let domain = entry.url.host?.strip(prefix: "www.") else { return nil }
      let isRoot = entry.url.lastPathComponent.isEmpty || entry.url.lastPathComponent == "/"
      return HistoryDomainInput(domain: domain, visitCountScore: entry.visitScore * (isRoot ? 1.0 : 0.1), lastVisitDate: entry.lastVisit ?? .distantPast)
    }
  }

  /// History filter: visits (newest first) filtered by title or address, grouped by calendar day, one row per page a
  /// day; stops at `max` rows (`allFound: false`). Pages that look the same (title and site) share their day's row,
  /// the newest one's: `folded` lists the other addresses by that row's payload (its Remove takes them too).
  public static func groupHistoryVisits(_ visits: [HistoryVisitInput], matching searchText: String, max: Int,
                                        calendar: Calendar = .current)
    -> (groups: [(Date, [HistoryVisitInput])], allFound: Bool, folded: [Int: [URL]]) {
    let text = searchText.lowercased().trimmingCharacters(in: .whitespaces)
    let needle = Array(text.utf8)
    var count = 0
    var groups: [(Date, [HistoryVisitInput])] = []
    // The day's row (payload) of each address and look.
    var rowOfURL: [URL: Int] = [:]
    var rowOfLook: [String: Int] = [:]
    var folded: [Int: [URL]] = [:]
    var allFound = true
    for visit in visits {
      if !visit.matches(needle) { continue }
      let day = calendar.startOfDay(for: visit.visitDate)
      if count >= max {
        allFound = false
        // Past the last row shown, that day's look-alikes of rows shown still fold into them (their Remove takes them).
        guard day == groups.last?.0 else { break }
        if rowOfURL[visit.url] == nil, let row = rowOfLook[visit.lookAlikeKey] {
          rowOfURL[visit.url] = row
          folded[row, default: []].append(visit.url)
        }
        continue
      }
      if groups.last?.0 != day {
        groups.append((day, []))
        rowOfURL.removeAll()
        rowOfLook.removeAll()
      }
      if rowOfURL[visit.url] != nil { continue }
      if let row = rowOfLook[visit.lookAlikeKey] {
        rowOfURL[visit.url] = row
        folded[row, default: []].append(visit.url)
        continue
      }
      rowOfURL[visit.url] = visit.payload
      rowOfLook[visit.lookAlikeKey] = visit.payload
      groups[groups.count - 1].1.append(visit)
      count += 1
    }
    return (groups, allFound, folded)
  }

  /// Every page (by URL, newest visit first) whose visits match `searchText`: what History's "Remove all N results"
  /// removes, past the rows shown.
  public static func historyMatchURLs(_ visits: [HistoryVisitInput], matching searchText: String) -> [URL] {
    let needle = Array(searchText.lowercased().trimmingCharacters(in: .whitespaces).utf8)
    var seen = Set<URL>()
    return visits.compactMap { $0.matches(needle) && seen.insert($0.url).inserted ? $0.url : nil }
  }

  /// Byte-wise substring search (`memmem`) on prepared lowercased UTF-8.
  static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty else { return true }
    guard haystack.count >= needle.count else { return false }
    return haystack.withUnsafeBytes { h in needle.withUnsafeBytes { n in memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil } }
  }

  /// Top-hit search terms: lowercased, `http(s)://` / `www.` stripped, split like `SearchTokens` (anything not a letter or digit).
  public static func topHitTerms(_ text: String) -> [Substring] {
    text.lowercased().trimmingCharacters(in: .whitespaces)
      .strip(prefix: "http://").strip(prefix: "https://").strip(prefix: "www.")
      .split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
  }

  static func stableSorted<T>(_ array: [T], by areInIncreasingOrder: (T, T) -> Bool) -> [T] {
    array.enumerated().sorted { a, b in
      if areInIncreasingOrder(a.element, b.element) { return true }
      if areInIncreasingOrder(b.element, a.element) { return false }
      return a.offset < b.offset
    }.map(\.element)
  }

  static func isSortedByScore(_ list: [HistoryEntry]) -> Bool {
    // Index loop: reads only the scores (no copies of whole entries).
    var index = 1
    while index < list.count {
      if !(list[index - 1].visitScore >= list[index].visitScore) { return false }
      index += 1
    }
    return true
  }

  /// `a + b` stably sorted by `visitScore` descending: an O(n) merge when both lists are already sorted (ties keep
  /// `a`'s entries first, like the stable sort), else a stable sort of the concatenation.
  static func stableMergedByScore(_ a: [HistoryEntry], _ b: [HistoryEntry]) -> [HistoryEntry] {
    guard isSortedByScore(a), isSortedByScore(b) else { return stableSorted(a + b) { $0.visitScore > $1.visitScore } }
    var merged: [HistoryEntry] = []
    merged.reserveCapacity(a.count + b.count)
    var i = 0, j = 0
    while i < a.count, j < b.count {
      if b[j].visitScore > a[i].visitScore { merged.append(b[j]); j += 1 } else { merged.append(a[i]); i += 1 }
    }
    merged.append(contentsOf: a[i...])
    merged.append(contentsOf: b[j...])
    return merged
  }
}

/// Relative times in full ("2 hours ago"), and History's day headers and times.
public enum RelativeTime {
  // Formatters are expensive to create; formatting is thread-safe.
  nonisolated(unsafe) private static let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .full
    return formatter
  }()
  /// History's day headers and times, in the Mac's language and 12 / 24-hour setting.
  nonisolated(unsafe) private static let historyFormatters: (day: DateFormatter, dayInYear: DateFormatter, time: DateFormatter) = {
    let day = DateFormatter()
    day.setLocalizedDateFormatFromTemplate("EEEEdMMMMy")
    let dayInYear = DateFormatter()
    dayInYear.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
    let time = DateFormatter()
    time.dateStyle = .none
    time.timeStyle = .short
    return (day, dayInYear, time)
  }()

  public static func full(_ date: Date, now: Date = Date()) -> String {
    if abs(date.timeIntervalSince(now)) < 60 { return "a few seconds ago" }
    return relativeFormatter.localizedString(for: date, relativeTo: now.addingTimeInterval(1))
  }

  /// History's day header: "Today", "Yesterday", "Monday 27 October", with the year when it isn't this one.
  public static func historyDay(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "Today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
    let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
    return (sameYear ? historyFormatters.dayInYear : historyFormatters.day).string(from: date)
  }

  /// History's time at the end of a row: "10:31" or "10:31 AM", as the Mac shows times.
  public static func historyTime(_ date: Date) -> String { historyFormatters.time.string(from: date) }
}
