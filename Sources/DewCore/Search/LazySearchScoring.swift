import Foundation

/// One scale for every kind of row the bar can show (0–1000), so its groups (Pages, Commands, Workspaces…) come in the
/// order of their best row whatever their kind.
///
/// None of them comes above the bar's top rows: Go to or Search, a page of that site to jump to, Ask Dew
/// (`LazySearchOptionsBuilder.typedSections`). `leadThreshold` caps what may not outrank a named page (a folder, the
/// page in front).
public enum LazySearchScoring {
  public static let leadThreshold = 860
  /// An open page named by its site or its title's start, when the typing points at it: its group comes first.
  public static let switchToOpenPage = 950

  /// What's typed, prepared once per keystroke (each row's score reads it; preparing it per row cost every keystroke
  /// thousands of small strings).
  public struct Query: Sendable {
    public let typed: String
    public let terms: [Substring]
    /// The words run together ("git hub" → "github"), for site names.
    public let compact: String
    public init(_ text: String) {
      typed = text.lowercased().trimmingCharacters(in: .whitespaces)
      terms = typed.split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
      compact = terms.joined()
    }
  }

  // MARK: Pages

  /// How well a page matches what's typed.
  public enum PageMatch: Int, Comparable, Sendable {
    case none = 0
    /// Nothing in the title or site, but the page's address starts with what's typed, a site's path
    /// ("notes.example.net/Guide/"): path words aren't in a page's title or site. Below every title or site match.
    case address
    /// What's typed appears inside a word of the title or the site ("hub" in GitHub).
    case inside
    /// Every typed word is a title or site word, the last one its start (the old rule).
    case words
    /// …and the title starts with the first typed word.
    case titleStart
    /// The site's name starts with what's typed ("git" → github.com).
    case site
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
  }

  /// Every typed word is a whole word of the title, and what's typed is specific (two words, or one of 5+ letters):
  /// "ada park", "brightwater". Such a page, if it's the only one, heads the pages.
  public static func isPrecise(_ candidate: LazySearchRanking.SearchCandidate, terms: [Substring]) -> Bool {
    guard !terms.isEmpty, terms.count >= 2 || terms[0].count >= 5 else { return false }
    return terms.allSatisfy { candidate.titleTokens.tokens.contains($0) }
  }

  public static func pageMatch(_ candidate: LazySearchRanking.SearchCandidate, terms: [Substring], query: String,
                               allowInside: Bool = true) -> PageMatch {
    let compact = terms.joined()
    return pageMatch(candidate, terms: terms, compact: compact, compactUTF8: Array(compact.utf8), termsUTF8: terms.map { Array($0.utf8) },
                     allowInside: allowInside)
  }

  /// What's typed when it's an address into a site's path ("notes.example.net/Guide/"), prepared once per keystroke:
  /// pages of that site whose address starts with it match (`PageMatch.address`). Nil for anything else, a bare host
  /// included (its pages already match by their site).
  public struct AddressPrefix: Sendable {
    /// The address without "http(s)://" and "www.", lowercased.
    let prefix: String
    /// Its host's words, as a page's `hostTokens` has them: a cheap test before the address is compared.
    let hostTokens: [Substring]

    public init?(_ typed: String) {
      let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
      guard URL.isWebsite(trimmed) else { return nil }
      let stripped = Self.strip(trimmed)
      guard let slash = stripped.firstIndex(of: "/") else { return nil }
      prefix = stripped
      // A page's host words have no port ("localhost:3000" → "localhost"): the whole address compared after still has it.
      var host = stripped[..<slash]
      if let colon = host.lastIndex(of: ":"), colon != host.startIndex, host[host.index(after: colon)...].allSatisfy(\.isNumber) {
        host = host[..<colon]
      }
      hostTokens = SearchTokens(String(host)).tokens
      guard !hostTokens.isEmpty else { return nil }
    }

    func matches(_ candidate: LazySearchRanking.SearchCandidate) -> Bool {
      guard candidate.hostTokens.tokens == hostTokens, let url = candidate.url else { return false }
      return Self.strip(url.absoluteString).hasPrefix(prefix)
    }

    /// Lowercased, without "http://" / "https://" and "www.".
    static func strip(_ address: String) -> String {
      var rest = Substring(address.lowercased())
      for scheme in ["http://", "https://", "www."] where rest.hasPrefix(scheme) { rest = rest.dropFirst(scheme.count) }
      return String(rest)
    }
  }

  public static func pageMatch(_ candidate: LazySearchRanking.SearchCandidate, terms: [Substring], compact: String,
                               compactUTF8: [UInt8], termsUTF8: [[UInt8]], allowInside: Bool = true,
                               address: AddressPrefix? = nil) -> PageMatch {
    let match = titleOrSiteMatch(candidate, terms: terms, compact: compact, compactUTF8: compactUTF8, termsUTF8: termsUTF8,
                                 allowInside: allowInside)
    if match == .none, let address, address.matches(candidate) { return .address }
    return match
  }

  private static func titleOrSiteMatch(_ candidate: LazySearchRanking.SearchCandidate, terms: [Substring], compact: String,
                                       compactUTF8: [UInt8], termsUTF8: [[UInt8]], allowInside: Bool) -> PageMatch {
    guard !terms.isEmpty else { return .none }
    // Every way to match needs each typed word (or all of them run together) somewhere in the title or site: a byte
    // search rules most pages out before any word is compared (else a rare word scans 21,000 pages word by word).
    let text = candidate.textUTF8
    guard termsUTF8.allSatisfy({ LazySearchRanking.contains(text, $0) }) || LazySearchRanking.contains(text, compactUTF8) else {
      return .none
    }
    // A past search ("pink bean bag – Google Search") isn't the site, so typing "goo" doesn't list every Google search
    // before Google itself. It still matches by the words of its title.
    if !candidate.isSearchResultsPage, compact.count >= 2, let site = candidate.hostTokens.tokens.first, site.hasPrefix(compact) { return .site }
    if candidate.titleTokens.matches(terms) || candidate.hostTokens.matches(terms) {
      if let first = candidate.titleTokens.tokens.first, first.hasPrefix(terms[0]) { return .titleStart }
      return .words
    }
    // Inside a word: at least 3 letters, so one or two letters don't match half the history.
    if allowInside, compactUTF8.count >= 3, LazySearchRanking.contains(candidate.textUTF8, compactUTF8) {
      return .inside
    }
    return .none
  }

  /// A search engine's results page (Google, Bing, DuckDuckGo, Ecosia, Perplexity, YouTube results).
  public static func isSearchResultsPage(_ url: URL) -> Bool {
    guard let host = url.host?.lowercased() else { return false }
    let path = url.path.lowercased()
    if host.contains("google.") { return path.hasPrefix("/search") || path.hasPrefix("/images") }
    if host.hasSuffix("bing.com") || host.hasSuffix("ecosia.org") || host.hasSuffix("perplexity.ai") { return path.hasPrefix("/search") }
    if host.hasSuffix("duckduckgo.com") { return url.query?.contains("q=") == true }
    if host.hasSuffix("youtube.com") { return path.hasPrefix("/results") }
    return false
  }

  /// A page's score: how well it matches, then how much it's used, then whether it's open (and here).
  public static func pageScore(_ candidate: LazySearchRanking.SearchCandidate, match: PageMatch) -> Int {
    let base: Int
    switch match {
    case .none: return 0
    // Ranked among themselves by use, always under every title or site match (379 at most, under an inside match's 380):
    // they weren't listed at all before, so they push nothing down, and never near Search or the lead.
    case .address: return min(addressMatchCap, 200 + pageLift(candidate))
    case .inside: base = 380
    case .words: base = 620
    case .titleStart: base = 660
    case .site: base = 700
    }
    return base + pageLift(candidate)
  }

  /// The most an address-only match scores: under an inside match (380).
  public static let addressMatchCap = 379

  /// How much it's used, then whether it's open (and here), saved or renamed.
  private static func pageLift(_ candidate: LazySearchRanking.SearchCandidate) -> Int {
    // visitScore is +100 a visit (time-decayed): 1 visit ≈ 60, 10 ≈ 90, 100 ≈ 120, capped at 150.
    var score = min(150, Int(30 * log10(1 + max(0, candidate.visitCountScore))))
    if candidate.isOpenTab { score += 60 }
    if candidate.isInCurrentWorkspace { score += 15 }
    if candidate.isSaved { score += 15 }
    if candidate.hasOverriddenTitle { score += 15 }
    return score
  }

  // MARK: Commands

  /// A command's score: the title starting with what's typed, a whole title word equal to a typed word ("pin" → Pin
  /// page), a title word starting with it, or only its keywords matching. Enabled before disabled, then priority.
  public static func commandScore(title: String, titleTokens: SearchTokens, keywordTokens: SearchTokens, query: String,
                                  disabled: Bool, priority: Int) -> Int {
    commandScore(titleTokens: titleTokens, keywordTokens: keywordTokens, query: Query(query), disabled: disabled, priority: priority)
  }

  public static func commandScore(titleTokens: SearchTokens, keywordTokens: SearchTokens, query: Query, disabled: Bool, priority: Int) -> Int {
    let typed = query.typed, terms = query.terms
    guard !typed.isEmpty, !terms.isEmpty else { return 0 }
    // Cheapest test first: most commands match nothing.
    guard keywordTokens.matches(terms) || titleTokens.matches(terms) else { return 0 }
    var base: Int
    // The title starts with what's typed: its words, in order, start the title ("new pa" → "New page").
    let startsTitle = typed.count >= 3 && titleTokens.tokens.count >= terms.count
      && zip(terms, titleTokens.tokens).enumerated().allSatisfy { index, pair in
        index == terms.count - 1 ? pair.1.hasPrefix(pair.0) : pair.1 == pair.0
      }
    // The fewer extra words the title has, the closer it is to what's typed: "settings" → Dew Settings before Edit
    // workspace settings.
    let extraWords = min(5, max(0, titleTokens.tokens.count - terms.count))
    if startsTitle {
      base = 900 - extraWords * 3
    } else if typed.count >= 3, titleTokens.matches(terms), terms.allSatisfy({ term in titleTokens.tokens.contains(term) }) {
      base = 880 - extraWords * 3
    } else if titleTokens.matches(terms) {
      base = typed.count >= 3 ? 700 : 560
    } else if keywordTokens.matches(terms) {
      base = 470
    } else {
      return 0
    }
    if disabled { base -= 200 }
    return base + min(20, max(0, priority) * 5)
  }

  // MARK: Workspaces

  public static func workspaceScore(title: String, query: String) -> Int {
    let typed = query.lowercased().trimmingCharacters(in: .whitespaces)
    let name = title.lowercased()
    guard !typed.isEmpty, !name.isEmpty else { return 0 }
    // A workspace is named by the person: typed by name, it beats a command named alike ("sig" → Signals, not Sign in).
    if typed.count >= 2, name.hasPrefix(typed) { return typed.count >= 3 ? 905 : 760 }
    let words = SearchTokens(name).tokens
    let terms = typed.split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
    if !terms.isEmpty, SearchTokens(name).matches(terms) { return 700 }
    if typed.count >= 3, words.contains(where: { $0.contains(typed) }) { return 420 }
    return 0
  }

  // MARK: Agents

  /// An agent typed by name ("cla" → Claude Code) heads its group as a workspace does; "agent" lists them all.
  public static func agentScore(name: String, query: String) -> Int {
    let typed = query.lowercased().trimmingCharacters(in: .whitespaces)
    guard typed.count >= 2 else { return 0 }
    if "agents".hasPrefix(typed), typed.count >= 3 { return 880 }
    let name = name.lowercased()
    if name.hasPrefix(typed) { return typed.count >= 3 ? 905 : 760 }
    let terms = typed.split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
    return SearchTokens(name).matches(terms) ? 700 : 0
  }

  // MARK: Go to

  /// The "Go to" row: a typed address always leads (990); a site the inline completion offers leads when it's one the
  /// person visits (`rank` in the ranked domains: history first, the built-in list after).
  public static func goToScore(typedIsAddress: Bool, domainRank: Int?) -> Int {
    if typedIsAddress { return 990 }
    guard let rank = domainRank else { return 0 }
    return rank < 40 ? 920 : 870
  }
}
