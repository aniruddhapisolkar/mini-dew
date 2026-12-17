import CryptoKit
import Foundation

/// Where live sync reads and writes cookies (the engine's stores).
@MainActor
public protocol LiveCookieStore: AnyObject {
  func allCookies(profile: ProfileKind) async -> [CookieRecord]
  /// Stores cookies (an expired one deletes the cookie with its name, domain and path).
  func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int
  func flushCookies(profile: ProfileKind) async
}

/// Cookies as live sync's records: one record per profile and site
/// (registrable domain: `personal/github.com`, `<profile id>/google.co.uk`) holding that site's whole cookie set in one
/// field (`cookies`), so the newest set wins as a unit: a site's session, CSRF and sign-in cookies
/// often only work together, and two Macs signed in to different accounts must never be mixed. Only sites whose cookies
/// changed go up. Persistent cookies only (a session cookie ends with the browser), never a partitioned one (CEF can't
/// store its partition). A site whose cookies all went is an empty set. Readable by the server, like the rest of the
/// records.
@MainActor
public final class LiveCookies {
  public let store: any LiveCookieStore
  /// A site's set is capped below the server's limit (`live.ts`: 64 KB a `cookies` record); a bigger one isn't synced.
  public nonisolated static let maxBytes = 60 * 1024
  public nonisolated static let field = LiveCookieValue.field
  /// How many empty sets in one push the server refuses as a wipe of the cookies (`live.ts` `WIPE_SITES`).
  public nonisolated static let wipeSites = 5

  public init(store: any LiveCookieStore) { self.store = store }

  /// The record id's profile part: `personal`, or the profile's id.
  public nonisolated static func profileKey(_ profile: BrowserProfile) -> String { profile.isPersonal ? "personal" : profile.id.uuidString }

  public func records(profiles: [BrowserProfile]) async -> [LiveRecordKey: LiveFields] {
    var out: [LiveRecordKey: LiveFields] = [:]
    for profile in profiles {
      let cookies = await store.allCookies(profile: profile.engineProfile)
      for (key, fields) in Self.records(cookies, profileKey: Self.profileKey(profile)) { out[key] = fields }
    }
    return out
  }

  /// A profile's cookies as records, one per site.
  public nonisolated static func records(_ cookies: [CookieRecord], profileKey: String) -> [LiveRecordKey: LiveFields] {
    var bySite: [String: [CookieRecord]] = [:]
    for c in cookies where c.expiresDate != nil && c.partitionKey == nil {
      guard let site = WebsiteDataCatalog.site(ofCookieDomain: c.domain), !site.contains("/") else { continue }
      bySite[site, default: []].append(c)
    }
    var out: [LiveRecordKey: LiveFields] = [:]
    let encoder = JSONEncoder()
    for (site, list) in bySite {
      let set = LiveValue.array(list.sorted { ($0.key.domain, $0.key.path, $0.key.name) < ($1.key.domain, $1.key.path, $1.key.name) }.map(value))
      guard ((try? encoder.encode(set))?.count ?? .max) <= maxBytes else { continue }
      out[key(profileKey: profileKey, site: site)] = [field: set]
    }
    return out
  }

  public nonisolated static func key(profileKey: String, site: String) -> LiveRecordKey {
    LiveRecordKey(LiveSyncRecords.cookies, "\(profileKey)/\(site)")
  }

  /// A site with no cookies left: an empty set.
  public nonisolated static let emptySet: LiveFields = [field: .array([])]

  nonisolated static func value(_ c: CookieRecord) -> LiveValue { LiveCookieValue.value(c) }
  nonisolated static func cookie(_ value: LiveValue) -> CookieRecord? { LiveCookieValue.cookie(value) }

  /// Another Mac's sets: each site's cookies here become that set (this Mac's other cookies of the site go: stored
  /// expired, which deletes them).
  /// Returns the sets it couldn't apply (a profile this Mac doesn't have yet), and the sets the engine stored otherwise
  /// than sent (a cookie it refused or changed): those are what this Mac has, so they aren't sent back as its change.
  /// Nothing more reaches the engine once `proceed` says no (checked before each write and read-back).
  ///
  /// `ownSets`: the sets this Mac sent itself, coming back (a push whose answer was lost, refused when it's sent again;
  /// a download of everything). They aren't written: the engine had that set when this Mac read it, and the site may
  /// have replaced cookies of it since, which a site that ends the session when a replaced one comes back (Google)
  /// answers by signing the person out. Whatever this Mac has goes up at the next cookie check if it differs. The caller
  /// leaves out the ones to write all the same (a refused wipe's, a fresh join's).
  @discardableResult
  public func apply(_ plan: LiveApplyPlan, profiles: [BrowserProfile], ownSets: Set<LiveRecordKey> = [],
                    while proceed: () -> Bool = { true }) async -> (failed: Set<LiveRecordKey>, stored: [LiveRecordKey: LiveFields]) {
    let byKey = Dictionary(profiles.map { (Self.profileKey($0), $0) }, uniquingKeysWith: { a, _ in a })
    var sites: [String: [String: [CookieRecord]]] = [:]
    var failed = Set<LiveRecordKey>()
    var stored: [LiveRecordKey: LiveFields] = [:]
    for (key, fields) in plan.upserts {
      guard let slash = key.id.firstIndex(of: "/"), let set = fields[Self.field]?.array else { continue }
      let profileKey = String(key.id[..<slash])
      // A profile this Mac doesn't have (yet): the set waits, and nothing is read back for it meanwhile.
      guard byKey[profileKey] != nil else { failed.insert(key); continue }
      sites[profileKey, default: [:]][String(key.id[key.id.index(after: slash)...])] = set.compactMap(Self.cookie)
    }
    for (profileKey, bySite) in sites {
      guard let profile = byKey[profileKey] else { continue }
      let kind = profile.engineProfile
      guard proceed() else { break }
      let local = await store.allCookies(profile: kind)
      var writes: [CookieRecord] = []
      var moved = Set<String>()
      for (site, set) in bySite {
        let key = Self.key(profileKey: profileKey, site: site)
        if ownSets.contains(key) {
          moved.insert(site)
          continue
        }
        let kept = Set(set.map(\.key))
        for c in local where c.partitionKey == nil && !kept.contains(c.key) && WebsiteDataCatalog.site(ofCookieDomain: c.domain) == site {
          var gone = c
          gone.value = ""
          gone.expiresDate = Date(timeIntervalSince1970: 1)
          writes.append(gone)
        }
        writes += ChromiumCookieRules.prepare(set).cookies
      }
      guard !writes.isEmpty else { continue }
      guard proceed() else { break }
      _ = await store.importCookies(writes, profile: kind)
      guard proceed() else { break }
      await store.flushCookies(profile: kind)
      guard proceed() else { break }
      let read = Self.records(await store.allCookies(profile: kind), profileKey: profileKey)
      for site in bySite.keys where !moved.contains(site) {
        let key = Self.key(profileKey: profileKey, site: site)
        let sent = plan.upserts[key].flatMap { Self.normalized($0) }
        let have = read[key] ?? Self.emptySet
        if sent != have { stored[key] = have }
      }
    }
    return (failed, stored)
  }

  /// A set as this Mac reads its own (sorted, expiries to the day).
  nonisolated static func normalized(_ fields: LiveFields) -> LiveFields? {
    guard let set = fields[field]?.array else { return nil }
    let cookies = set.compactMap(cookie).filter { $0.expiresDate != nil && $0.partitionKey == nil }
    let sorted = cookies.sorted { ($0.key.domain, $0.key.path, $0.key.name) < ($1.key.domain, $1.key.path, $1.key.name) }
    return [field: .array(sorted.map(value))]
  }
}

/// The engine's cookie stores (`BrowserEngine.allCookies` / `importCookies` / `flushCookies`, docs/cookies.md).
@MainActor
public final class EngineCookieStore: LiveCookieStore {
  public let engine: any BrowserEngine
  public init(engine: any BrowserEngine) { self.engine = engine }
  public func allCookies(profile: ProfileKind) async -> [CookieRecord] { await engine.allCookies(profile: profile) }
  public func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int { await engine.importCookies(cookies, profile: profile) }
  public func flushCookies(profile: ProfileKind) async { await engine.flushCookies(profile: profile) }
}
