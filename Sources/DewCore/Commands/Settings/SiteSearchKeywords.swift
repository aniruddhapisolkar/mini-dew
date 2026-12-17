import Foundation

/// The person's own Site Search keywords (`CommandSettings.siteSearchShortcuts`: keyword → search address), as
/// Settings › General › Site Search lists and edits them: what makes a keyword and an address valid, which built-in
/// keyword one replaces, and the edits themselves.
public enum SiteSearchKeywords {
  /// One of the person's keywords and the address it searches, as saved.
  public struct Entry: Equatable, Identifiable, Sendable {
    public var keyword: String
    public var address: String
    public var id: String { keyword }

    public init(keyword: String, address: String) {
      self.keyword = keyword
      self.address = address
    }
  }

  /// Why a keyword or its address can't be saved.
  public enum Problem: Equatable, Sendable {
    case keywordNotLettersOrDigits, keywordTooShort, keywordTaken, addressNotWeb, addressWithoutSearchTerms

    public var message: String {
      switch self {
      case .keywordNotLettersOrDigits: return "A keyword is letters and digits only, with no spaces."
      case .keywordTooShort: return "A keyword is 2 or more letters or digits."
      case .keywordTaken: return "You already have this keyword."
      case .addressNotWeb: return "The address is a web address, like https://example.com/search?q=%s."
      case .addressWithoutSearchTerms: return "Put %s in the address where your search goes."
      }
    }
  }

  /// Where the search goes in an address. `SiteSearch.match` reads `%s` as `[searchTerms]`.
  public static let placeholders = ["[searchTerms]", "%s"]

  /// A keyword as it's saved and matched: Lazy Search lowercases what's typed before it looks one up.
  public static func normalizedKeyword(_ typed: String) -> String {
    typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// An address as it's saved: one typed without "https://" gets it, as an address typed in the bar does. Anything that
  /// names another scheme ("ftp://…", "javascript:…") is left as typed, for `problem` to turn down.
  public static func normalizedAddress(_ typed: String) -> String {
    let address = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !address.isEmpty, !address.contains("://") else { return address }
    // Up to the path: a host, or a host and its port. A colon followed by anything but a port number is a scheme.
    let authority = address.prefix { !"/?#".contains($0) }
    if let colon = authority.firstIndex(of: ":") {
      let port = authority[authority.index(after: colon)...]
      guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return address }
    }
    return "https://" + address
  }

  /// What's wrong with a keyword and its address (both already normalized), or nil when they can be saved. `old` is the
  /// keyword being edited, which may keep its own name.
  public static func problem(keyword: String, address: String, in custom: [String: String], replacing old: String? = nil) -> Problem? {
    guard !keyword.isEmpty, keyword.allSatisfy({ $0.isLetter || $0.isNumber }) else {
      return keyword.isEmpty ? .keywordTooShort : .keywordNotLettersOrDigits
    }
    // One letter stays the gray completion's ("w" then Tab accepts wikipedia.org), as for the built-in keywords.
    guard keyword.count >= 2 else { return .keywordTooShort }
    if keyword != old, custom[keyword] != nil { return .keywordTaken }
    guard isWebAddress(address) else { return .addressNotWeb }
    guard placeholders.contains(where: { address.contains($0) }) else { return .addressWithoutSearchTerms }
    return nil
  }

  /// An http(s) address with a host. The placeholders aren't valid in an address as they are, so a word stands in.
  static func isWebAddress(_ address: String) -> Bool {
    guard !address.contains(where: \.isWhitespace) else { return false }
    var probe = address
    for placeholder in placeholders { probe = probe.replacingOccurrences(of: placeholder, with: "terms") }
    guard let parts = URLComponents(string: probe), let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = parts.host, !host.isEmpty else { return false }
    return true
  }

  /// The person's keywords in the order Settings lists them.
  public static func entries(_ custom: [String: String]) -> [Entry] {
    custom.map { Entry(keyword: $0.key, address: $0.value) }.sorted { $0.keyword.localizedStandardCompare($1.keyword) == .orderedAscending }
  }

  /// The built-in keyword one of the person's replaces ("yt" of theirs takes YouTube's place), if any.
  public static func replacedBuiltIn(_ keyword: String) -> SiteSearch? {
    let keyword = normalizedKeyword(keyword)
    return SiteSearch.builtIn.first { $0.keyword == keyword }
  }

  /// Dew's own keywords turned off, in Settings' order.
  public static func turnedOff(_ settings: CommandSettings) -> [SiteSearch] {
    settings.siteSearchOff.isEmpty ? [] : SiteSearch.builtIn.filter { settings.siteSearchOff.contains($0.keyword) }
  }

  /// The ones Settings shows as off: turned off and not replaced by one of theirs (a replaced row shows only that it's
  /// replaced). What the General link counts, what makes "Turn all on" show, and what it turns on.
  public static func shownOff(_ settings: CommandSettings) -> [SiteSearch] {
    turnedOff(settings).filter { settings.siteSearchShortcuts[$0.keyword] == nil }
  }

  /// The site an address searches, named as Lazy Search's chip names it.
  public static func siteName(_ address: String) -> String {
    SearchEngine.custom(address).name
  }
}

extension CommandSettings {
  /// Adds one of the person's Site Search keywords, or changes one (`old`: its keyword before the edit, which the new
  /// one takes the place of). When the keyword or the address can't be saved, nothing changes and the reason comes back.
  @discardableResult
  public mutating func setSiteSearch(keyword: String, address: String, replacing old: String? = nil) -> SiteSearchKeywords.Problem? {
    let keyword = SiteSearchKeywords.normalizedKeyword(keyword), address = SiteSearchKeywords.normalizedAddress(address)
    if let problem = SiteSearchKeywords.problem(keyword: keyword, address: address, in: siteSearchShortcuts, replacing: old) { return problem }
    if let old, old != keyword { siteSearchShortcuts[old] = nil }
    siteSearchShortcuts[keyword] = address
    return nil
  }

  /// Removes one of the person's keywords; a built-in one it replaced works again, unless it's turned off.
  public mutating func removeSiteSearch(keyword: String) {
    siteSearchShortcuts[keyword] = nil
  }

  /// Turns one of Dew's own keywords off or on again (Settings' Built in switch). A keyword that isn't one does nothing.
  public mutating func setBuiltInSiteSearch(keyword: String, on: Bool) {
    let keyword = SiteSearchKeywords.normalizedKeyword(keyword)
    guard SiteSearchKeywords.replacedBuiltIn(keyword) != nil else { return }
    if on { siteSearchOff.remove(keyword) } else { siteSearchOff.insert(keyword) }
  }

  /// Settings' "Turn all on": every built-in keyword shown as off (`SiteSearchKeywords.shownOff`) on again; one replaced
  /// by theirs stays as it was, as removing theirs would find it.
  public mutating func turnAllBuiltInSiteSearchOn() {
    siteSearchOff.subtract(SiteSearchKeywords.shownOff(self).map(\.keyword))
  }
}

extension SiteSearchKeywords {
  /// What a keyword searches, as a Help card, the chat's Undo list and Help say it: one of the person's addresses by the
  /// name Dew's own keywords give its site ("GitHub"), else by its host ("music.youtube.com", "gitlab.com": a name made
  /// from it would read "Youtube"); with no address of theirs, the built-in keyword's site ("YouTube (built in)"), or
  /// "nothing", with why when the built-in is turned off (`builtInOff`).
  public static func word(_ address: String, keyword: String, builtInOff: Bool = false) -> String {
    if !address.isEmpty {
      let probe = address.replacingOccurrences(of: "%s", with: "x").replacingOccurrences(of: "[searchTerms]", with: "x")
      if let site = SiteSearch.builtIn(forHost: probe, exactly: true) { return site.name }
      return SiteSearch.host(probe) ?? address
    }
    guard let site = replacedBuiltIn(keyword) else { return "nothing" }
    return builtInOff ? "nothing (Dew's \(site.name) keyword is off)" : "\(site.name) (built in)"
  }

  /// Whether `address` (normalized) searches what the built-in `keyword` already does, so one of the person's would add
  /// nothing.
  public static func isBuiltIn(_ keyword: String, address: String) -> Bool {
    guard let site = replacedBuiltIn(keyword) else { return false }
    return site.engine.searchURLTemplate == SearchEngine.custom(address).searchURLTemplate
  }
}
