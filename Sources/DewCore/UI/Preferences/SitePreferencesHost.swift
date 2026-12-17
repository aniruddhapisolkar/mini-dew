import Foundation

/// What the site-settings screens need from the app: the preference rows and the engine for content settings.
@MainActor
public struct SitePreferencesHost {
  public var store: any SitePreferenceStore
  public var engine: (any BrowserEngine)?
  /// Where a private page's edits go (`PrivateSitePreferenceStore`); nil: private pages edit `store` too.
  public var privateStore: (any SitePreferenceStore)?
  public init(store: any SitePreferenceStore, engine: (any BrowserEngine)?, privateStore: (any SitePreferenceStore)? = nil) {
    self.store = store
    self.engine = engine
    self.privateStore = privateStore
  }

  /// The hosts "Each website" lists: the settings rows, then (while third-party cookies are blocked everywhere) the
  /// sites where only third-party cookies are allowed, read from the engine (Chromium's, per profile, not synced;
  /// pending patch 0054). Only `profile`'s (the shared one's, as Settings opens it): an allow made on a
  /// page of a "separate cookies" workspace lives in that workspace's profile, and is found and taken back in that
  /// page's own site settings ("Settings for <site>", which act on the page's profile). Listing those here too would
  /// need each such workspace's profile loaded (Chromium reads only a loaded profile's settings) and a list row per
  /// profile, whose editor acts on that profile.
  public func listedHosts(thirdPartyCookiesBlockedEverywhere: Bool, profile: ProfileKind = .shared) -> [String] {
    // An extension's row is listed as the extension (`ExtensionMediaEditor.listed`), never as a site named by its id.
    let rows = store.sitePreferences.compactMap(\.host).filter { !SitePreferenceRules.isExtensionHost(PagePreference.normalizedHost($0)) }
    guard thirdPartyCookiesBlockedEverywhere, let engine, engine.supportsThirdPartyCookiesPerSite else { return rows }
    let known = Set(rows.compactMap { PagePreference.normalizedHost($0) })
    let allowed = engine.thirdPartyCookieSites(profile: profile)
      .compactMap { URL(string: $0)?.host().flatMap { PagePreference.normalizedHost($0) } }
      .filter { !$0.isEmpty && !known.contains($0) }
    return rows + Array(Set(allowed)).sorted()
  }
}
