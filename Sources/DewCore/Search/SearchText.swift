#if canImport(AppKit)
import AppKit
#endif
import Darwin
import Foundation

public extension String {
  /// The receiver is tokenized on ` ./:-` (dropping `www`); every search term except
  /// the last must equal a token, the last must prefix some token. Empty terms match everything.
  func matches(searchTerms: [Substring]) -> Bool {
    var terms = split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
    terms.removeAll { $0 == "www" }
    var searchTerms = searchTerms
    guard let lastSearchTerm = searchTerms.popLast() else { return true }
    return searchTerms.allSatisfy { terms.contains($0) } && terms.contains { $0.hasPrefix(lastSearchTerm) }
  }

  /// Drops the prefix and trims whitespace; returns self if absent.
  func strip(prefix: String) -> String {
    guard hasPrefix(prefix) else { return self }
    return String(dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
  }

  /// Adds "s" unless `count` is 1.
  func pluralize(count: Int) -> String { self + (count == 1 ? "" : "s") }

  func capitalizingFirstLetter() -> String { prefix(1).capitalized + dropFirst() }

  /// localhost, IPv4 or IPv6 literal.
  var isIPAddress: Bool {
    if self == "localhost" { return true }
    var sin = sockaddr_in()
    var sin6 = sockaddr_in6()
    let v4 = withCString { inet_pton(AF_INET, $0, &sin.sin_addr) } == 1
    let v6 = withCString { inet_pton(AF_INET6, $0, &sin6.sin6_addr) } == 1
    return v4 || v6
  }

  /// An IPv6 literal, as it goes in brackets in an address (`::1`, `fe80::1`); not IPv4 or localhost.
  var isIPv6Address: Bool {
    var sin6 = sockaddr_in6()
    return withCString { inet_pton(AF_INET6, $0, &sin6.sin6_addr) } == 1
  }

  /// A name only this Mac or its network answers to, so it's an address when typed (`URL.isWebsite`) and never goes to
  /// Google's favicon service or a speculative preload: `localhost` and, as in Chrome's omnibox
  /// (`AutocompleteInput::Parse`), a name under `.localhost`, mDNS's `.local` (RFC 6762), `.test` (RFC 6761, local dev
  /// servers) or ICANN's private-use `.internal`, with a label of its own before the suffix (`mars.local`, not
  /// `.local`). Not `.example`, which Chrome counts too: it never resolves, and pages made up for tests use it as a name
  /// that isn't an address. Any case, a trailing dot allowed.
  var isLocalName: Bool {
    var host = lowercased()
    if host.hasSuffix(".") { host.removeLast() }
    if host == "localhost" { return true }
    guard !host.hasPrefix(".") else { return false }
    return ["localhost", "local", "test", "internal"].contains { host.count > $0.count + 1 && host.hasSuffix("." + $0) }
  }
}

/// Pre-tokenized search target: tokenization happens once per candidate, not once per keystroke.
public struct SearchTokens: Sendable, Hashable {
  public let tokens: [Substring]

  /// Words are split on anything that isn't a letter or a digit: "(543) David" is "543" and "david", "Docs | Notion"
  /// is "docs" and "notion" (it split on " ./:-" only, so a title starting "(543)" never matched "543").
  @inline(__always) public static func isSeparator(_ character: Character) -> Bool { !(character.isLetter || character.isNumber) }

  public init(_ text: String) {
    var tokens = text.split(omittingEmptySubsequences: true, whereSeparator: Self.isSeparator)
    tokens.removeAll { $0 == "www" }
    self.tokens = tokens
  }

  /// Same rule as `String.matches(searchTerms:)`.
  public func matches(_ searchTerms: [Substring]) -> Bool {
    guard let last = searchTerms.last else { return true }
    for term in searchTerms.dropLast() where !tokens.contains(term) { return false }
    return tokens.contains { $0.hasPrefix(last) }
  }
}

public extension URL {
  private var secondLevelDomainComponents: [String] {
    guard let host else { return [] }
    let components = host.components(separatedBy: ".")
    // co.uk / ac.uk take three components (no public-suffix list).
    let suffix = (components.suffix(2) == ["co", "uk"] || components.suffix(2) == ["ac", "uk"]) ? 3 : 2
    return Array(components.suffix(suffix))
  }

  var secondLevelDomain: String? {
    let components = secondLevelDomainComponents
    return components.isEmpty ? nil : components.joined(separator: ".")
  }

  /// "example" for www.example.com; the host itself for IP addresses/localhost.
  var websiteName: String? {
    if host?.isIPAddress == true { return host }
    return secondLevelDomainComponents.first
  }

  /// Whether the text is a website: parses; with a scheme → website when it's an address (`opensAsAddress`: "://", the
  /// browser's own schemes, one an app opens), not any word before a colon (`site:reddit.com`, `re: lunch`); otherwise
  /// the host (text up to the first "/") must end in a known TLD (any case) with valid host characters (letters beyond
  /// ASCII too: `münchen.de`), or be localhost/IPv4/IPv6.
  /// A host with a port (`127.0.0.1:8765/a`, `example.com:8080`) is a website too, though it has no scheme; a dotted host
  /// with a port that isn't a valid one (`tab127.0.0.1:8765`) is neither a website nor a scheme.
  static func isWebsite(_ text: String) -> Bool {
    if let host = hostBeforePort(text) {
      if isHostWithPort(text) { return true }
      if host.contains(".") { return false }
    }
    guard let url = URL(string: text) else { return false }
    if let scheme = url.scheme { return opensAsAddress(text, scheme: scheme) }
    guard let host = text.split(separator: "/").first else { return false }
    // A bracketed IPv6 literal (`[::1]`), not IPv4 or a name in brackets.
    if host.hasPrefix("["), host.hasSuffix("]") { return String(host.dropFirst().dropLast()).isIPv6Address }
    // Every label has something in it (a trailing dot aside): `.env.local` and `a..com` are text, not hosts.
    let labels = (host.hasSuffix(".") ? host.dropLast() : host).split(separator: ".", omittingEmptySubsequences: false)
    if labels.count > 1, !labels.contains(where: \.isEmpty), let tld = labels.last?.lowercased(),
       TopLevelDomains.all.contains(tld) || String(host).isLocalName, isHostText(host) {
      return true
    }
    return host.split(separator: ":").first.map { String($0).isIPAddress } ?? false
  }

  /// Text with a scheme that is an address: "://" in it (`https://…`, `zoommtg://…`), or with nothing but the address
  /// (no spaces) a scheme the browser loads itself or an app on this Mac opens (`mailto:`, `about:`, `spotify:track:…`).
  /// Any other word before a colon is a search: `site:reddit.com`, `define:word`, `re: lunch` led the list as Go to, and
  /// Enter opened a blank page (Chromium found no app for the scheme and did nothing).
  private static func opensAsAddress(_ text: String, scheme: String) -> Bool {
    if text.contains("://") { return true }
    guard !text.contains(where: \.isWhitespace) else { return false }
    let scheme = scheme.lowercased()
    return browserSchemes.contains(scheme) || appOpensScheme(scheme)
  }

  /// Schemes Chromium or Dew load themselves, or hand to the Mac's own apps, written without "//".
  private static let browserSchemes: Set<String> = [
    "http", "https", "file", "ftp", "about", "data", "blob", "javascript", "view-source", "mailto", "tel", "sms",
    "chrome", "chrome-extension", "dew",
  ]

  /// Whether an app on this Mac opens addresses with the scheme (lowercased). Tests stand in their own.
  nonisolated(unsafe) static var appOpensScheme: @Sendable (String) -> Bool = launchServicesOpensScheme

  static let launchServicesOpensScheme: @Sendable (String) -> Bool = { scheme in
    #if canImport(AppKit)
    guard let url = URL(string: "\(scheme):") else { return false }
    return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    #else
    return false
    #endif
  }

  /// A host as typed: ASCII host characters, or letters and digits beyond ASCII (an internationalised name, which the
  /// address carries as punycode).
  private static func isHostText(_ host: Substring) -> Bool {
    host.unicodeScalars.allSatisfy { scalar in
      scalar.isASCII ? CharacterSet.urlHostAllowed.contains(scalar) : scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }
  }

  /// `host:port` with an optional path, query or fragment and no scheme: `127.0.0.1:8765/a`, `localhost:3000`,
  /// `example.com:8080?q`, `[::1]:8080`. `URL(string:)` reads the host as a scheme (`example.com:` or `localhost:`) or
  /// fails (`127.0.0.1:`, which starts with a digit). The host needs a dot, or is localhost or an IP literal, so a scheme
  /// followed by digits (`tel:911`) stays a scheme. A host ending in a number is a full dotted IPv4 address or nothing:
  /// browsers take it for IPv4 (the URL Standard's "ends in a number"), so Chromium refuses `http://tab127.0.0.1:8765/`
  /// as an invalid URL and loads nothing, with no error to show; and times and ratios (`10:30`, `16:9`, `1.5:1`) are
  /// searched, not gone to (shorthand IPv4 such as `10` or `1.5` doesn't count).
  static func isHostWithPort(_ text: String) -> Bool {
    guard var host = hostBeforePort(text) else { return false }
    if host.hasPrefix("[") { return String(host.dropFirst().dropLast()).isIPv6Address }
    host = host.lowercased()
    if let last = host.split(separator: ".").last, last.allSatisfy(\.isNumber) || last.hasPrefix("0x") { return host.isIPAddress }
    return host.contains(".") || host.isIPAddress
  }

  /// A local path used as typed: text that parses and ends in "/" (`file:///Users/`), and isn't `host:port/…`
  /// (`tab127.0.0.1:8765/`, which isn't a website: loaded as typed, it was a blank page).
  static func isLocalPath(_ text: String) -> Bool {
    URL(string: text) != nil && text.hasSuffix("/") && hostBeforePort(text) == nil
  }

  /// The host of text shaped `host:port[/…|?…|#…]` (a 1–5 digit port; host characters only, or a bracketed IPv6
  /// literal), else nil.
  private static func hostBeforePort(_ text: String) -> String? {
    let end = text.firstIndex { "/?#".contains($0) } ?? text.endIndex
    let authority = text[..<end]
    guard let colon = authority.lastIndex(of: ":") else { return nil }
    let port = authority[authority.index(after: colon)...]
    guard (1...5).contains(port.count), port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    let host = String(authority[..<colon])
    if host.hasPrefix("["), host.hasSuffix("]") { return host }
    guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."),
          host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
    return host
  }
}

/// Google's favicon service for a page URL (Google properties use google.com/favicon.ico).
public enum FaviconURL {
  public static func forPage(_ url: URL) -> URL? {
    guard !BrowserTab.isInternal(url) else { return url }
    guard var host = url.host else { return nil }
    // A local name or an IP address: Google can't reach it, and asking would send the name to Google.
    let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    guard !bare.isLocalName, !bare.isIPAddress else { return nil }
    if let websiteName = url.websiteName {
      if websiteName == "google" { return URL(string: "https://www.google.com/favicon.ico") }
      if let range = host.range(of: websiteName) { host = String(host[range.lowerBound...]) }
    }
    return URL(string: "https://www.google.com/s2/favicons?sz=64&domain=\(host)")
  }
}

/// Google `gl` country code for the current time zone.
public enum GoogleCountryCode {
  public static func forTimeZone(_ identifier: String) -> String {
    TimeZoneCountryCodes.map[identifier] ?? "us"
  }
  public static var current: String { forTimeZone(TimeZone.current.identifier) }
}
