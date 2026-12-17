import Foundation

/// Engine-neutral cookie: the model of the cookie conversion layer (docs/cookies.md).
///
/// Readers turn an engine's store into records (`BinaryCookiesReader` for WebKit, the engine's `allCookies` for
/// Chromium, the browser-import readers for Chrome/Firefox/Safari files); writers turn records into an engine's store
/// (`BinaryCookiesWriter` / `httpCookie` for WebKit, the engine's `importCookies` for Chromium). Target-specific
/// adjustments live next to the writers (`ChromiumCookieRules`), never in the readers, so a record
/// always describes the source faithfully.
///
/// Conventions shared by WebKit (CFNetwork) and Chromium (`CanonicalCookie`): `domain` is stored with a leading dot for
/// domain cookies (sent to subdomains) and without one for host-only cookies (set without a `Domain` attribute).
public struct CookieRecord: Sendable, Codable, Hashable {
  public enum SameSite: String, Sendable, Codable, CaseIterable {
    /// No SameSite attribute. Chromium applies Lax-by-default; WebKit sends it like `none`.
    case unspecified
    /// `SameSite=None`. Chromium rejects it on cookies that are not `Secure`.
    case none
    case lax
    case strict
  }

  /// Chromium's cookie priority (eviction order). WebKit has none (reads as `.medium`).
  public enum Priority: String, Sendable, Codable, CaseIterable {
    case low, medium, high
  }

  /// As stored: a leading dot for domain cookies, the bare host for host-only cookies.
  public var domain: String
  public var name: String
  public var path: String
  public var value: String
  public var isSecure: Bool
  public var isHTTPOnly: Bool
  public var sameSite: SameSite
  /// nil for session cookies (WebKit never persists them; Chromium does with `persist_session_cookies`).
  public var expiresDate: Date?
  public var creationDate: Date?
  public var lastAccessDate: Date?
  /// CHIPS partition (`Partitioned` attribute): the top-level site, e.g. `https://example.com`. nil = unpartitioned.
  public var partitionKey: String?
  public var priority: Priority
  /// Source-specific raw flag word (binarycookies flags, …), for diagnostics only.
  public var rawFlags: UInt32

  /// Host-only cookie (set without a `Domain` attribute).
  public var isHostOnly: Bool { !domain.hasPrefix(".") }
  /// The domain without its leading dot, lowercased.
  public var host: String { (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased() }
  public var isSession: Bool { expiresDate == nil }

  public init(
    domain: String,
    name: String,
    path: String,
    value: String,
    isSecure: Bool = false,
    isHTTPOnly: Bool = false,
    sameSite: SameSite = .unspecified,
    expiresDate: Date? = nil,
    creationDate: Date? = nil,
    lastAccessDate: Date? = nil,
    partitionKey: String? = nil,
    priority: Priority = .medium,
    rawFlags: UInt32 = 0
  ) {
    self.domain = domain
    self.name = name
    self.path = path
    self.value = value
    self.isSecure = isSecure
    self.isHTTPOnly = isHTTPOnly
    self.sameSite = sameSite
    self.expiresDate = expiresDate
    self.creationDate = creationDate
    self.lastAccessDate = lastAccessDate
    self.partitionKey = partitionKey
    self.priority = priority
    self.rawFlags = rawFlags
  }

  private enum CodingKeys: String, CodingKey {
    case domain, name, path, value, isSecure, isHTTPOnly, sameSite, expiresDate, creationDate, lastAccessDate, partitionKey, priority, rawFlags
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    domain = try c.decode(String.self, forKey: .domain)
    name = try c.decode(String.self, forKey: .name)
    path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
    value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
    isSecure = try c.decodeIfPresent(Bool.self, forKey: .isSecure) ?? false
    isHTTPOnly = try c.decodeIfPresent(Bool.self, forKey: .isHTTPOnly) ?? false
    sameSite = try c.decodeIfPresent(SameSite.self, forKey: .sameSite) ?? .unspecified
    expiresDate = try c.decodeIfPresent(Date.self, forKey: .expiresDate)
    creationDate = try c.decodeIfPresent(Date.self, forKey: .creationDate)
    lastAccessDate = try c.decodeIfPresent(Date.self, forKey: .lastAccessDate)
    partitionKey = try c.decodeIfPresent(String.self, forKey: .partitionKey)
    priority = try c.decodeIfPresent(Priority.self, forKey: .priority) ?? .medium
    rawFlags = try c.decodeIfPresent(UInt32.self, forKey: .rawFlags) ?? 0
  }

  /// Identity inside one cookie store: a store keeps at most one cookie per (name, domain, path, partition).
  public struct Key: Hashable, Sendable {
    public var name: String
    public var domain: String
    public var path: String
    public var partitionKey: String?
  }

  public var key: Key { Key(name: name, domain: domain.lowercased(), path: path.isEmpty ? "/" : path, partitionKey: partitionKey) }

  /// Expired at `now` (session cookies never are).
  public func isExpired(at now: Date) -> Bool {
    guard let expiresDate else { return false }
    return expiresDate <= now
  }

  // MARK: Cookie name prefixes (RFC 6265bis §4.1.3; Chromium matches them case-insensitively)

  public enum NamePrefix: Sendable { case secure, host }

  public var namePrefix: NamePrefix? {
    let lower = name.lowercased()
    if lower.hasPrefix("__host-") { return .host }
    if lower.hasPrefix("__secure-") { return .secure }
    return nil
  }

  /// Why the name prefix rules reject this cookie (`__Secure-` needs Secure; `__Host-` needs Secure, host-only and
  /// path `/`), or nil when they don't apply or are met.
  public var prefixViolation: String? {
    switch namePrefix {
    case .secure: return isSecure ? nil : "__Secure- without Secure"
    case .host:
      if !isSecure { return "__Host- without Secure" }
      if !isHostOnly { return "__Host- with a Domain" }
      if path != "/" { return "__Host- with a path other than /" }
      return nil
    case nil: return nil
    }
  }

  // MARK: Foundation / WKHTTPCookieStore

  /// A Foundation cookie with the same attributes (`HTTPCookie` keeps HttpOnly, SameSite and the creation time), e.g.
  /// for `WKHTTPCookieStore.setCookie`. Limits (verified on macOS 27, docs/cookies.md): CFNetwork caps the lifetime at
  /// 400 days from the time the cookie is stored; `unspecified` SameSite set through the API is stored as `none`; the
  /// partition key and the priority are not carried. Use `expiresDate` directly when feeding Chromium.
  public var httpCookie: HTTPCookie? {
    var properties: [HTTPCookiePropertyKey: Any] = [
      .domain: domain,
      .path: path.isEmpty ? "/" : path,
      .name: name,
      .value: value,
    ]
    if let expiresDate { properties[.expires] = expiresDate }
    if isSecure { properties[.secure] = "TRUE" }
    if isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
    if let creationDate { properties[HTTPCookiePropertyKey("Created")] = creationDate.timeIntervalSinceReferenceDate }
    switch sameSite {
    case .lax: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
    case .strict: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
    case .none: properties[.sameSitePolicy] = "none"
    case .unspecified: break
    }
    return HTTPCookie(properties: properties)
  }

  /// Record for a Foundation cookie (e.g. from `WKHTTPCookieStore.getAllCookies`). The creation time comes from the
  /// `Created` property (seconds since 2001) when present.
  public init(httpCookie cookie: HTTPCookie) {
    let sameSite: SameSite
    switch cookie.sameSitePolicy?.rawValue.lowercased() {
    case "lax": sameSite = .lax
    case "strict": sameSite = .strict
    case "none": sameSite = .none
    default: sameSite = .unspecified
    }
    let created = (cookie.properties?[HTTPCookiePropertyKey("Created")] as? NSNumber)?.doubleValue
    self.init(domain: cookie.domain, name: cookie.name, path: cookie.path, value: cookie.value, isSecure: cookie.isSecure,
              isHTTPOnly: cookie.isHTTPOnly, sameSite: sameSite, expiresDate: cookie.isSessionOnly ? nil : cookie.expiresDate,
              creationDate: created.map(Date.init(timeIntervalSinceReferenceDate:)))
  }
}
