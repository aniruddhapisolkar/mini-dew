import Foundation

/// Search engines. Persisted by `rawValue` (custom engines persist their template).
public enum SearchEngine: RawRepresentable, CaseIterable, Codable, Sendable, Hashable {
  case google
  case chatGPT, perplexity
  case duckDuckGo, ecosia, bing
  /// Brave Search. Kept by its template, as a custom engine is (`braveTemplate`), so a Mac on an older Dew that syncs
  /// this choice reads it as a working custom engine rather than an unknown name.
  case brave
  /// Kagi. Kept by its template too (`kagiTemplate`), for the same reason.
  case kagi
  case youtube, googleImages, googleMaps, wikipedia, amazon, twitter, gmail
  case exa
  case custom(String)

  public static var allCases: [SearchEngine] {
    [.google, .chatGPT, .perplexity, .duckDuckGo, .brave, .kagi, .ecosia, .bing, .youtube, .googleImages, .googleMaps, .wikipedia, .amazon, .twitter, .gmail, .exa, .custom("")]
  }

  public init(rawValue: String) {
    switch rawValue {
    case "google": self = .google
    case "chatGPT": self = .chatGPT
    case "duckDuckGo": self = .duckDuckGo
    case "ecosia": self = .ecosia
    case "bing": self = .bing
    case "youtube": self = .youtube
    case "googleImages": self = .googleImages
    case "googleMaps": self = .googleMaps
    case "wikipedia": self = .wikipedia
    case "amazon": self = .amazon
    case "twitter": self = .twitter
    case "gmail": self = .gmail
    case "perplexity": self = .perplexity
    case "exa": self = .exa
    case Self.braveTemplate: self = .brave
    // Kagi set up before as a custom engine (saved with `%s`) becomes Kagi.
    case Self.kagiTemplate, "https://kagi.com/search?q=%s": self = .kagi
    default: self = .custom(rawValue)
    }
  }

  public var rawValue: String {
    switch self {
    case .google: return "google"
    case .chatGPT: return "chatGPT"
    case .perplexity: return "perplexity"
    case .duckDuckGo: return "duckDuckGo"
    case .ecosia: return "ecosia"
    case .bing: return "bing"
    case .youtube: return "youtube"
    case .googleImages: return "googleImages"
    case .googleMaps: return "googleMaps"
    case .wikipedia: return "wikipedia"
    case .amazon: return "amazon"
    case .twitter: return "twitter"
    case .gmail: return "gmail"
    case .exa: return "exa"
    case .brave: return Self.braveTemplate
    case .kagi: return Self.kagiTemplate
    // Saved before `%s` was read (as `…q=%s[searchTerms]`): searched for "%s" and the words. Kept as `%s`.
    case .custom(let template): return template.replacingOccurrences(of: Self.placeholder + Self.legacyPlaceholder, with: Self.placeholder)
    }
  }

  /// Where a custom engine's address takes the words, as Dew saves and shows it (Chrome's way).
  public static let placeholder = "%s"
  /// What custom engines were saved with before, and the built-in templates still are: read wherever `%s` is.
  public static let legacyPlaceholder = "[searchTerms]"

  /// Brave Search's address (Chromium's own entry for it, `prepopulated_engines.json`), which is also its saved value.
  static let braveTemplate = "https://search.brave.com/search?q=[searchTerms]"
  /// The search address Kagi gives for adding it to a browser, which is also its saved value.
  static let kagiTemplate = "https://kagi.com/search?q=[searchTerms]"

  /// The engines setup offers, two to a row (Brave Search instead of Ecosia, which stays in Settings).
  public static let setupChoices: [SearchEngine] = [.google, .chatGPT, .perplexity, .duckDuckGo, .brave, .bing]

  public init(from decoder: any Decoder) throws {
    self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  /// Engines offered in "Change search engine".
  public var usableAsDefault: Bool {
    switch self {
    case .google, .chatGPT, .perplexity, .duckDuckGo, .brave, .kagi, .ecosia, .bing, .custom: return true
    default: return false
    }
  }

  /// Settings › General's "Search engine" choices: the ones a profile can start on, then the engine in use when it isn't
  /// one of them (a custom one, picked in "Change search engine"), so the menu shows it checked rather than nothing.
  public static func settingsChoices(current: SearchEngine) -> [SearchEngine] {
    let engines = allCases.filter(\.usableAsInitialDefault)
    return engines.contains(current) ? engines : engines + [current]
  }

  public var usableAsInitialDefault: Bool {
    if case .custom = self { return false }
    return usableAsDefault
  }

  public var name: String {
    switch self {
    case .googleImages: return "Google Images"
    case .googleMaps: return "Google Maps"
    case .brave: return "Brave Search"
    case .kagi: return "Kagi"
    case .custom: return URL(string: searchURLTemplate)?.websiteName?.capitalizingFirstLetter() ?? "Custom"
    default: return rawValue.capitalizingFirstLetter()
    }
  }

  /// URL template with `[searchTerms]` where the words go: a custom engine's `%s` (or `[searchTerms]`, saved before
  /// `%s` was, or the two run together) reads as it, so every reader of a template takes either.
  public var searchURLTemplate: String {
    switch self {
    case .google: return "https://www.google.com/search?q=[searchTerms]"
    // ChatGPT: as OpenAI's own ChatGPT search extension sends it (1.11, 2026): the question asked at once, with search.
    case .chatGPT: return "https://chatgpt.com/?q=[searchTerms]&hints=search"
    // Perplexity: a new search straight away (`/search?q=` now only redirects here, 2026-11-19).
    case .perplexity: return "https://www.perplexity.ai/search/new?q=[searchTerms]"
    case .duckDuckGo: return "https://duckduckgo.com/?q=[searchTerms]"
    case .ecosia: return "https://www.ecosia.org/search?q=[searchTerms]"
    case .bing: return "https://www.bing.com/search?q=[searchTerms]"
    case .youtube: return "https://www.youtube.com/results?search_query=[searchTerms]"
    case .googleImages: return "https://www.google.com/images?q=[searchTerms]"
    case .googleMaps: return "https://www.google.com/maps?q=[searchTerms]"
    case .wikipedia: return "https://www.wikipedia.org/w/index.php?title=Special:Search&search=[searchTerms]"
    case .amazon: return "https://www.amazon.com/s/?field-keywords=[searchTerms]"
    case .twitter: return "https://twitter.com/search?q=[searchTerms]"
    case .gmail: return "https://mail.google.com/mail/u/1/#search/[searchTerms]"
    case .exa: return "https://www.exa.ai/search?q=[searchTerms]"
    case .brave: return Self.braveTemplate
    case .kagi: return Self.kagiTemplate
    case .custom: return rawValue.replacingOccurrences(of: Self.placeholder, with: Self.legacyPlaceholder)
    }
  }

  /// Row data: favicon of the search URL, name ("{Site} (custom)"), and the template as subtitle for custom engines.
  public var displayTitle: String {
    if case .custom = self { return name == "Custom" ? name : "\(name) (custom)" }
    return name
  }

  public var displaySubtitle: String {
    if case .custom = self { return searchURLTemplate.replacingOccurrences(of: Self.legacyPlaceholder, with: Self.placeholder) }
    return ""
  }

  public var icon: IconSpec {
    let url = URL(string: searchURLTemplate) ?? URL(string: "about:blank")!
    if case .custom = self { return .favicon(page: url, fallback: "star.fill") }
    return .favicon(page: url, fallback: "magnifyingglass")
  }

  /// The engine's logo bundled with the app (the sign-in preview's, sharp at 30 pt), for the engines Dew ships one for;
  /// nil for the rest (Bing's bundled one is 16 pt, too small).
  public var bundledLogoAsset: String? {
    switch self {
    case .google: return "signin-fav-google"
    case .duckDuckGo: return "signin-fav-duckduckgo"
    case .perplexity: return "signin-fav-perplexity"
    case .chatGPT: return "signin-fav-chatgpt"
    default: return nil
    }
  }

  /// The engine's own icon at once (DuckDuckGo's, Google's), never a magnifying glass: its bundled logo, else its
  /// favicon, which shows the magnifier until it has loaded.
  public var logoIcon: IconSpec { bundledLogoAsset.map { .asset($0) } ?? icon }

  /// Substitute (percent-encoded, `+` → `%2B`) search terms into the template.
  public func searchURL(for text: String) -> URL? {
    let encoded = (text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text).replacingOccurrences(of: "+", with: "%2B")
    return URL(string: searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: encoded))
  }

  /// A custom engine's address as typed in "Edit custom search engine", as it's saved: https:// added when it has no
  /// scheme, `%s` where the words go (`[searchTerms]`, and the two run together, read as it), and `%s` added at the end of
  /// a query without one. Nil for text that isn't a web address ("hello"). The template may still lack `%s` (no query to
  /// add it to). `url` is the address without the placeholder, for its site's name and icon.
  public static func customTemplate(typed: String) -> (template: String, url: URL)? {
    var template = typed.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: placeholder + legacyPlaceholder, with: placeholder)
      .replacingOccurrences(of: legacyPlaceholder, with: placeholder)
    if !template.contains("://") { template = "https://" + template }
    // `%s` isn't a percent escape: parse the address without it.
    guard let url = URL(string: template.replacingOccurrences(of: placeholder, with: "")),
          ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          let host = url.host(), host.contains(".") || host == "localhost" else { return nil }
    if let query = url.query, !query.isEmpty, !template.contains(placeholder) { template += placeholder }
    return (template, url)
  }

  /// If `urlString` is a search on this engine, the decoded `q` terms.
  public func searchTerms(in urlString: String) -> String? {
    let prefix = searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: "")
    guard !prefix.isEmpty, urlString.contains(prefix) else { return nil }
    return Self.decodedQuery(urlString)
  }

  /// A page's search terms as its title: decoded `q` terms when the URL starts with any engine's search prefix.
  public static func searchTerms(inEngineURL urlString: String) -> String? {
    guard allCases.contains(where: { engine in
      let prefix = engine.searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: "")
      return !engine.searchURLTemplate.isEmpty && urlString.hasPrefix(prefix)
    }) else { return nil }
    return decodedQuery(urlString)
  }

  static func decodedQuery(_ urlString: String) -> String? {
    guard let value = URLComponents(string: urlString)?.percentEncodedQueryItems?.first(where: { $0.name == "q" })?.value else { return nil }
    return value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
  }
}

public extension CharacterSet {
  /// Query-allowed minus `&` and `=`.
  static let urlQueryValueAllowed: CharacterSet = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&="))
}
