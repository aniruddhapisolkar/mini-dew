import Foundation

/// What a conversion kept, changed and dropped. Counts only: safe to log (never names, values or domains).
public struct CookieConversionReport: Sendable, Equatable, Codable {
  /// Records handed to the conversion.
  public var input = 0
  /// Records the target should receive.
  public var accepted = 0
  public var skippedExpired = 0
  /// Session cookies dropped because the target can't persist them (binarycookies).
  public var skippedSession = 0
  /// Name/value/domain/path the target would reject (control characters, `;`, empty name and value, size limits…).
  public var skippedInvalid = 0
  /// `__Secure-` / `__Host-` prefix rules not met.
  public var skippedPrefix = 0
  /// Partitioned (CHIPS) cookies the target API can't store as partitioned (CEF's cookie API has no partition key);
  /// dropped rather than widened to unpartitioned cookies.
  public var skippedPartitioned = 0
  /// Duplicates of the same (name, domain, path, partition) in the input; the most recently created one is kept.
  public var skippedDuplicate = 0
  /// Already present in the target store (the target's copy is newer: it wins).
  public var skippedExisting = 0
  /// `SameSite=None` without `Secure` stored as unspecified (Chromium rejects None on insecure cookies).
  public var adjustedSameSite = 0
  /// Creation time moved forward so the target's 400-day lifetime cap keeps the original expiry, or expiry capped.
  public var adjustedLifetime = 0

  public init() {}

  public var skipped: Int { skippedExpired + skippedSession + skippedInvalid + skippedPrefix + skippedPartitioned + skippedDuplicate + skippedExisting }

  public static func + (a: Self, b: Self) -> Self {
    var r = Self()
    r.input = a.input + b.input
    r.accepted = a.accepted + b.accepted
    r.skippedExpired = a.skippedExpired + b.skippedExpired
    r.skippedSession = a.skippedSession + b.skippedSession
    r.skippedInvalid = a.skippedInvalid + b.skippedInvalid
    r.skippedPrefix = a.skippedPrefix + b.skippedPrefix
    r.skippedPartitioned = a.skippedPartitioned + b.skippedPartitioned
    r.skippedDuplicate = a.skippedDuplicate + b.skippedDuplicate
    r.skippedExisting = a.skippedExisting + b.skippedExisting
    r.adjustedSameSite = a.adjustedSameSite + b.adjustedSameSite
    r.adjustedLifetime = a.adjustedLifetime + b.adjustedLifetime
    return r
  }
}

/// Rules for handing `CookieRecord`s to Chromium (model → Chromium). Mirrors what `CanonicalCookie::CreateSanitizedCookie`
/// and `CookieMonster::SetCanonicalCookie` would reject or change, so the report explains every cookie that doesn't
/// arrive (docs/cookies.md "Mapping").
public enum ChromiumCookieRules {
  /// Chromium caps a cookie's lifetime at 400 days from its creation time (`kMaxCookieExpiry`).
  public static let maxLifetime: TimeInterval = 400 * 86_400
  /// Name + value limit (`kMaxCookieNamePlusValueSize`) and attribute value limit (`kMaxCookieAttributeValueSize`).
  public static let maxNamePlusValueBytes = 4096
  public static let maxAttributeValueBytes = 1024

  /// Filters and adjusts `cookies` for Chromium. `existing` are the keys already in the target profile (they win: the
  /// user may have signed in again since). `supportsPartitioned`: whether the target API can store a partition key.
  public static func prepare(_ cookies: [CookieRecord], now: Date = Date(), existing: Set<CookieRecord.Key> = [],
                             supportsPartitioned: Bool = false) -> (cookies: [CookieRecord], report: CookieConversionReport) {
    var report = CookieConversionReport()
    report.input = cookies.count
    var byKey: [CookieRecord.Key: CookieRecord] = [:]
    var order: [CookieRecord.Key] = []
    for original in cookies {
      if original.isExpired(at: now) { report.skippedExpired += 1; continue }
      if original.partitionKey != nil, !supportsPartitioned { report.skippedPartitioned += 1; continue }
      var cookie = original
      cookie.domain = cookie.domain.lowercased()
      if cookie.path.isEmpty || !cookie.path.hasPrefix("/") { cookie.path = "/" }
      if !isValid(cookie) { report.skippedInvalid += 1; continue }
      if cookie.prefixViolation != nil { report.skippedPrefix += 1; continue }
      if cookie.sameSite == .none, !cookie.isSecure {
        cookie.sameSite = .unspecified
        report.adjustedSameSite += 1
      }
      if adjustLifetime(&cookie, now: now) { report.adjustedLifetime += 1 }
      let key = cookie.key
      if existing.contains(key) { report.skippedExisting += 1; continue }
      if let previous = byKey[key] {
        report.skippedDuplicate += 1
        if (cookie.creationDate ?? .distantPast) >= (previous.creationDate ?? .distantPast) { byKey[key] = cookie }
        continue
      }
      byKey[key] = cookie
      order.append(key)
    }
    let result = order.compactMap { byKey[$0] }
    report.accepted = result.count
    return (result, report)
  }

  /// Name, value, domain and path that Chromium accepts (`ParsedCookie::IsValidCookieName/Value`,
  /// `ParseTokenString/ParseValueString` round trip, size limits, a host to set it against).
  public static func isValid(_ cookie: CookieRecord) -> Bool {
    if cookie.name.isEmpty && cookie.value.isEmpty { return false }
    if cookie.name.utf8.count + cookie.value.utf8.count > maxNamePlusValueBytes { return false }
    if cookie.path.utf8.count > maxAttributeValueBytes || cookie.domain.utf8.count > maxAttributeValueBytes { return false }
    // An empty name with a value that looks like a prefixed name would bypass the prefix rules.
    if cookie.name.isEmpty, cookie.value.lowercased().hasPrefix("__secure-") || cookie.value.lowercased().hasPrefix("__host-") { return false }
    let host = cookie.host
    if host.isEmpty || host.hasPrefix(".") || host.contains("/") || host.contains(where: { $0.isWhitespace }) { return false }
    func isControl(_ byte: UInt8) -> Bool { byte < 0x20 || byte == 0x7F }
    func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    let name = Array(cookie.name.utf8), value = Array(cookie.value.utf8)
    if name.contains(where: { isControl($0) || $0 == UInt8(ascii: ";") || $0 == UInt8(ascii: "=") }) { return false }
    if value.contains(where: { isControl($0) || $0 == UInt8(ascii: ";") }) { return false }
    // Chromium trims leading/trailing blanks when it re-parses; a cookie that changes on the round trip is rejected.
    if let first = name.first, let last = name.last, isBlank(first) || isBlank(last) { return false }
    if let first = value.first, let last = value.last, isBlank(first) || isBlank(last) { return false }
    if cookie.path.utf8.contains(where: { isControl($0) || $0 == UInt8(ascii: ";") }) { return false }
    return true
  }

  /// Keeps the original expiry under Chromium's 400-day cap: the cap counts from the creation time, and an old creation
  /// time would make a cookie that WebKit still sends expire at once. Moves the creation time forward (never past
  /// `now`) and caps the expiry at `now + 400 days`. Returns whether anything changed.
  @discardableResult
  public static func adjustLifetime(_ cookie: inout CookieRecord, now: Date) -> Bool {
    guard let expires = cookie.expiresDate else { return false }
    var changed = false
    var creation = cookie.creationDate ?? now
    if creation > now { creation = now; changed = true }
    if expires.timeIntervalSince(creation) > maxLifetime {
      creation = min(now, expires.addingTimeInterval(-maxLifetime))
      changed = true
      if expires.timeIntervalSince(creation) > maxLifetime { cookie.expiresDate = creation.addingTimeInterval(maxLifetime) }
    }
    if changed || cookie.creationDate != nil { cookie.creationDate = creation }
    if let access = cookie.lastAccessDate, access < creation { cookie.lastAccessDate = creation; changed = true }
    return changed
  }

  /// URL a cookie is set against: its host and path. `https` unless the host is a loopback / `*.localhost` name (local
  /// development servers are plain http). Chromium records the URL scheme as the cookie's source scheme; secure cookies
  /// always use https.
  public static func setURL(for cookie: CookieRecord) -> URL? {
    let host = cookie.host
    let local = host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "[::1]"
    let scheme = cookie.isSecure || !local ? "https" : "http"
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    components.path = cookie.path.isEmpty ? "/" : cookie.path
    return components.url
  }
}
