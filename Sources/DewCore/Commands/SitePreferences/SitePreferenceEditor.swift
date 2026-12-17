import Foundation
import Observation

/// Where site preferences live (the library's `PagePreference` rows) and what happens after an edit.
@MainActor
public protocol SitePreferenceStore: AnyObject {
  var defaultPreference: PagePreference { get }
  var sitePreferences: [PagePreference] { get }
  func add(_ preference: PagePreference)
  func remove(_ preference: PagePreference)
  /// A preference changed (`nil` = the default row): persist, and apply live to open pages (zoom, user agent,
  /// notification permission, ad blocking).
  func didChange(_ preference: PagePreference?)
  /// Same, with the content settings the edit wrote (`SitePreferenceEditor` already gave them to its profiles).
  func didChange(_ preference: PagePreference?, contentSettings: [ContentSettingWrite])
  /// The row an edit of `host` changes, `current` being the row the editor shows: `current`, or a new row (added)
  /// when `current` is the default row.
  func row(forEditing current: PagePreference, host: String) -> PagePreference
  /// Third-party cookies on `site`'s site changed (patch 0054): its open pages reload, so
  /// their frames see it at once.
  func thirdPartyCookiesDidChange(on site: URL)
}

extension SitePreferenceStore {
  public func didChange(_ preference: PagePreference?, contentSettings: [ContentSettingWrite]) { didChange(preference) }
  public func thirdPartyCookiesDidChange(on site: URL) {}

  public func row(forEditing current: PagePreference, host: String) -> PagePreference {
    guard current.isDefault else { return current }
    let site = PagePreference(host: host)
    add(site)
    return site
  }
}

/// A content setting a site edit gives the engine for the site's origins (`SitePreferenceRules.origins`): `value`, or with
/// `ifCurrently` a reset to `.default` only where it still is `ifCurrently` (what a removed row had set: an answer a prompt
/// gave since stays).
public struct ContentSettingWrite: Sendable, Equatable {
  public let kind: ContentSettingKind
  public let value: ContentSettingValue
  public let ifCurrently: ContentSettingValue?

  public init(_ kind: ContentSettingKind, _ value: ContentSettingValue, ifCurrently: ContentSettingValue? = nil) {
    self.kind = kind
    self.value = value
    self.ifCurrently = ifCurrently
  }

  @MainActor
  public func apply(to engine: any BrowserEngine, origin: URL, profile: ProfileKind) {
    if let ifCurrently {
      engine.clearContentSetting(kind, origin: origin, ifCurrently: ifCurrently, profile: profile)
    } else {
      engine.setContentSetting(kind, origin: origin, value: value, profile: profile)
    }
  }
}

/// `SitePreferenceStore` over the shared `BrowserLibrary`.
@MainActor
public final class LibrarySitePreferenceStore: SitePreferenceStore {
  public let library: BrowserLibrary
  public var onChange: (PagePreference?) -> Void
  /// `thirdPartyCookiesDidChange(on:)`: the app reloads the site's open pages.
  public var onThirdPartyCookiesChange: (URL) -> Void = { _ in }
  public init(library: BrowserLibrary, onChange: @escaping (PagePreference?) -> Void = { _ in }) {
    self.library = library
    self.onChange = onChange
  }
  public func thirdPartyCookiesDidChange(on site: URL) { onThirdPartyCookiesChange(site) }
  public var defaultPreference: PagePreference { library.defaultPagePreference }
  public var sitePreferences: [PagePreference] { library.pagePreferencesArray }
  public func add(_ preference: PagePreference) { library.addPagePreference(preference) }
  public func remove(_ preference: PagePreference) { library.removePagePreference(preference) }
  public func didChange(_ preference: PagePreference?) { onChange(preference) }
  /// An edit's content settings (`didChange(_:contentSettings:)`): the camera / microphone a person chose for a site,
  /// before `onChange`.
  public var onContentSettings: (PagePreference?, [ContentSettingWrite]) -> Void = { _, _ in }
  public func didChange(_ preference: PagePreference?, contentSettings: [ContentSettingWrite]) {
    onContentSettings(preference, contentSettings)
    onChange(preference)
  }
}

/// Site settings edited on a private page (nothing of private browsing is kept). The saved rows are read, but an
/// edit goes to the site's row of the session (`BrowserLibrary.privatePagePreferences`, starting from the saved row's
/// values), which is never saved or synced and applies to private pages only. The default row is a copy: editing it
/// changes nothing.
@MainActor
public final class PrivateSitePreferenceStore: SitePreferenceStore {
  public let library: BrowserLibrary
  /// The row and the content settings an edit wrote (every open private page's profile needs them).
  public var onChange: (PagePreference?, [ContentSettingWrite]) -> Void
  /// `thirdPartyCookiesDidChange(on:)`: the app reloads the site's open pages.
  public var onThirdPartyCookiesChange: (URL) -> Void = { _ in }
  public func thirdPartyCookiesDidChange(on site: URL) { onThirdPartyCookiesChange(site) }

  public init(library: BrowserLibrary, onChange: @escaping (PagePreference?, [ContentSettingWrite]) -> Void = { _, _ in }) {
    self.library = library
    self.onChange = onChange
  }

  public var defaultPreference: PagePreference { library.defaultPagePreference.copy(host: nil) }

  public var sitePreferences: [PagePreference] { library.privatePagePreferences + library.pagePreferencesArray }
  public func add(_ preference: PagePreference) { library.addPrivatePagePreference(preference) }

  /// A row back to the defaults stays while its site has a saved row: it still hides that row from private pages.
  public func remove(_ preference: PagePreference) {
    guard library.pagePreferencesArray.allSatisfy({ PagePreference.normalizedHost($0.host) != PagePreference.normalizedHost(preference.host) })
    else { return }
    library.removePrivatePagePreference(preference)
  }

  public func didChange(_ preference: PagePreference?) { onChange(preference, []) }
  public func didChange(_ preference: PagePreference?, contentSettings: [ContentSettingWrite]) { onChange(preference, contentSettings) }

  public func row(forEditing current: PagePreference, host: String) -> PagePreference {
    if let own = library.privatePagePreferences.first(where: { PagePreference.normalizedHost($0.host) == host }) { return own }
    let own = current.isDefault ? PagePreference(host: host) : current.copy(host: host)
    add(own)
    return own
  }
}

public enum SitePermissionKind: String, CaseIterable, Sendable {
  case location = "Location", notifications = "Notifications", camera = "Camera", microphone = "Microphone", autoPlay = "Auto-Play"

  public var icon: String {
    switch self {
    case .location: return "location.fill"
    case .autoPlay: return "play.fill"
    case .camera: return "record.circle.fill"
    case .microphone: return "mic.fill"
    case .notifications: return "bell.badge.fill"
    }
  }

  /// Options offered in a site's picker.
  public var options: [PagePreference.Permission] { self == .autoPlay ? [.always, .deny, .denyWithSound] : [.always, .ask, .deny] }

  /// Options offered in the default row's picker: camera and microphone can't be allowed for every site (Chrome has no
  /// "allow" default for them; the engine turns one into Ask), so the default row offers Ask and Never only.
  public var defaultRowOptions: [PagePreference.Permission] { asksAtMostByDefault ? [.ask, .deny] : options }

  /// Camera and microphone: the default row's "Allow" acts as "Ask me first".
  public var asksAtMostByDefault: Bool { self == .camera || self == .microphone }

  /// The default row's value as it acts: a stored "Allow" for camera or microphone (an older build offered it) is Ask.
  public func defaultRowValue(_ value: PagePreference.Permission?) -> PagePreference.Permission? {
    asksAtMostByDefault && value == .always ? .ask : value
  }

  public var contentSetting: ContentSettingKind {
    switch self {
    case .location: return .geolocation
    case .notifications: return .notifications
    case .camera: return .camera
    case .microphone: return .microphone
    case .autoPlay: return .autoplay
    }
  }
}

public extension PagePreference.Permission {
  var text: String {
    switch self {
    case .always: return "Allow"
    case .deny: return "Never"
    case .ask: return "Ask me first"
    case .denyWithSound: return "Silent only"
    }
  }

  /// Chrome content-setting value. Auto-Play's "Silent only" is ASK, which Chromium patch 0073 reads as muted autoplay
  /// only (an engine without it gets BLOCK, `CEFBrowserEngine.coreContentSetting`).
  var contentSettingValue: ContentSettingValue {
    switch self {
    case .always: return .allow
    case .deny: return .block
    case .ask, .denyWithSound: return .ask
    }
  }
}

/// "User agent" presets (nil = Dew, the engine's own user agent).
public enum SiteUserAgent {
  public static let titles = ["Safari", "Edge", "Chrome", "Mobile"]

  /// Chrome / Edge presets' major version when the engine doesn't say (the mock engine).
  public static let fallbackChromeMajorVersion = 158

  /// The Chromium major version in the engine's `versionDescription` ("Chromium 156.0.8078.80 (CEF 156.0.15)" → 156).
  public static func chromeMajorVersion(in engineVersion: String) -> Int? {
    guard let range = engineVersion.range(of: #"Chromium (\d+)\."#, options: .regularExpression) else { return nil }
    return Int(engineVersion[range].dropFirst("Chromium ".count).dropLast())
  }

  /// Mobile is Chrome on an Android phone: this model and Android version in its client hints (the user agent string
  /// itself is Chrome's reduced "Linux; Android 10; K", as on every Android phone). A current Google phone on a current
  /// Android, so sites send their ordinary mobile pages, not ones for an old or unusual device.
  public static let mobileModel = "Pixel 9"
  public static let mobileAndroidVersion = "16.0.0"
  /// `navigator.platform` of Chrome on an Android phone, as Chrome reports it there with its reduced user agent.
  public static let mobilePlatform = "Linux armv81"

  /// The presets' user-agent strings with this build's versions: Safari's from the installed Safari (fallback 17.2),
  /// Chrome / Edge / Mobile (Chrome on Android) at this Chromium's major version.
  public static func value(for title: String?, chromeMajorVersion: Int = fallbackChromeMajorVersion,
                           safariVersion: String = installedSafariVersion) -> String? {
    switch title {
    case "Safari":
      return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Safari/605.1.15"
    case "Edge":
      return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromeMajorVersion).0.0.0 Safari/537.36 Edg/\(chromeMajorVersion).0.0.0"
    case "Chrome":
      return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromeMajorVersion).0.0.0 Safari/537.36"
    case "Mobile":
      return "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromeMajorVersion).0.0.0 Mobile Safari/537.36"
    default:
      return nil
    }
  }

  /// The Chromium version in the engine's `versionDescription` ("Chromium 158.0.8127.18 (CEF …)" → "158.0.8127.18").
  public static func chromiumFullVersion(in engineVersion: String) -> String? {
    guard let range = engineVersion.range(of: #"Chromium \d+\.\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
    return String(engineVersion[range].dropFirst("Chromium ".count))
  }

  /// The UA client hints a real Chrome / Edge on this Mac, or Chrome on an Android phone (Mobile), sends at this Chromium
  /// version; nil for Safari, which sends none. Chrome and Mobile report the engine's own build for "Chromium", "Google
  /// Chrome" and the full version, as Chrome reports one build for both. Edge reports its own build of the engine's major
  /// (`SiteUserAgentVersions`) for "Microsoft Edge" and the full version, beside the engine's build for "Chromium", as
  /// Edge does; a major the table lacks reports the engine's build.
  public static func metadata(for title: String?, chromiumFullVersion: String,
                              host: UserAgentHost = .current) -> UserAgentMetadata? {
    let major = Int(chromiumFullVersion.split(separator: ".").first ?? "") ?? fallbackChromeMajorVersion
    let brand: String, chromium: String, product: String
    switch title {
    case "Chrome", "Mobile":
      brand = "Google Chrome"
      chromium = chromiumFullVersion
      product = chromium
    case "Edge":
      brand = "Microsoft Edge"
      chromium = chromiumFullVersion
      product = SiteUserAgentVersions.edgeMac(major: major) ?? chromiumFullVersion
    default:
      return nil
    }
    let brands = UserAgentMetadata.chromiumBrands(major: major, brand: brand, version: "\(major)", fullVersions: false)
    let fullVersionList = UserAgentMetadata.chromiumBrands(major: major, brand: brand, version: chromium, brandVersion: product,
                                                           fullVersions: true)
    if title == "Mobile" {
      // Chrome on an Android phone: mobile, Android's version and the phone's model; no architecture or bitness (Chrome
      // reports neither on a phone).
      return UserAgentMetadata(brands: brands, fullVersionList: fullVersionList, fullVersion: product, platform: "Android",
                               platformVersion: mobileAndroidVersion, architecture: "", model: mobileModel, mobile: true, bitness: "",
                               wow64: false, formFactors: ["Mobile"])
    }
    return UserAgentMetadata(
      brands: brands, fullVersionList: fullVersionList,
      fullVersion: product, platform: "macOS", platformVersion: host.macOSVersion, architecture: host.architecture,
      model: "", mobile: false, bitness: "64", wow64: false, formFactors: ["Desktop"])
  }

  /// A preset's user agent with its client hints (nil = Dew's own), at the engine's Chromium version
  /// (`fallbackChromeMajorVersion` when the engine doesn't say).
  public static func override(for title: String?, engineVersion: String, host: UserAgentHost = .current,
                              safariVersion: String = installedSafariVersion) -> UserAgentOverride? {
    let major = chromeMajorVersion(in: engineVersion) ?? fallbackChromeMajorVersion
    guard let agent = value(for: title, chromeMajorVersion: major, safariVersion: safariVersion) else { return nil }
    let full = chromiumFullVersion(in: engineVersion) ?? "\(major).0.0.0"
    return UserAgentOverride(userAgent: agent, metadata: metadata(for: title, chromiumFullVersion: full, host: host),
                             platform: title == "Mobile" ? mobilePlatform : nil)
  }

  public static let installedSafariVersion: String =
    Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "17.2"
}

/// Old page-preference rules: effective values fall back to the default row (then the base defaults); editing a host
/// that has no row creates one (all "inherit"); a row equal to the default is deleted; Chrome content settings follow
/// the site row.
public enum SitePreferenceRules {
  @MainActor
  public static func permission(_ kind: SitePermissionKind, of preference: PagePreference) -> PagePreference.Permission? {
    switch kind {
    case .location: return preference.location
    case .notifications: return preference.notifications
    case .camera: return preference.camera
    case .microphone: return preference.microphone
    case .autoPlay: return preference.autoPlay
    }
  }

  @MainActor
  public static func setPermission(_ kind: SitePermissionKind, _ value: PagePreference.Permission?, on preference: PagePreference) {
    switch kind {
    case .location: preference.location = value
    case .notifications: preference.notifications = value
    case .camera: preference.camera = value
    case .microphone: preference.microphone = value
    case .autoPlay: preference.autoPlay = value
    }
  }

  /// Every field inherits or equals the reference (the default row for sites, the base
  /// defaults for the default row). The default row is compared, and read as a site's reference, as it shows and
  /// acts: its camera / microphone "Allow" as Ask, and without `openInWorkspace` (Waypoints' "Other links open in") and
  /// `popOutSetting` (the link preview mode's mirror), which are Pages & Links settings kept on that row, not website
  /// settings. A site row's "Open in mini-window" isn't counted either: nothing shows or reads it (a SigmaOS import or an
  /// older build may have left one).
  @MainActor
  public static func matchesDefault(_ preference: PagePreference, defaultPreference: PagePreference) -> Bool {
    let isDefault = preference.isDefault
    let reference = isDefault ? PagePreference.makeBaseDefault() : defaultPreference
    func same<T: Equatable>(_ value: T?, _ ref: T?) -> Bool { value == nil || value == ref }
    func value(_ kind: SitePermissionKind) -> PagePreference.Permission? {
      isDefault ? kind.defaultRowValue(permission(kind, of: preference)) : permission(kind, of: preference)
    }
    // A site inheriting the default row's camera / microphone "Allow" gets the Ask it acts as.
    return SitePermissionKind.allCases.allSatisfy { same(value($0), $0.defaultRowValue(permission($0, of: reference))) }
      && same(preference.adBlockSetting, reference.adBlockSetting)
      && same(preference.zoomFactor, reference.zoomFactor)
      && (preference.userAgent == nil || preference.userAgent == reference.userAgent)
      && (isDefault || same(preference.openInWorkspace, reference.openInWorkspace))
  }

  /// The origins a site row's content settings go to: its host with and without "www." (`PagePreference.normalizedHost`)
  /// over https, and the origin of a page on that site when it differs (http, a port): a prompt's answer is kept for the
  /// page's own origin.
  public nonisolated static func origins(host: String, pageURL: URL?) -> [URL] {
    // An extension's row: its own origin (its pages, popup and offscreen documents ask as it).
    if isExtensionHost(host) { return [URL(string: "chrome-extension://\(host)/")].compactMap { $0 } }
    let https = ["https://\(host)", "https://www.\(host)"].compactMap { URL(string: $0) }
    guard let page = pageOrigin(of: pageURL, host: host), !https.contains(page) else { return https }
    return https + [page]
  }

  /// A row of an extension's camera and microphone (`chrome-extension://<id>/`, keyed by the id): Chrome's extension ids
  /// are 32 letters a to p, a name no web host has (no dot).
  public nonisolated static func isExtensionHost(_ host: String?) -> Bool {
    guard let host, host.count == 32 else { return false }
    return host.unicodeScalars.allSatisfy { $0.value >= 97 && $0.value <= 112 }
  }

  /// The row a camera / microphone answer for `site` (a page's origin, or an extension's) belongs to: its host without
  /// "www.", or the extension's id. Nil for one without a host.
  public nonisolated static func mediaRowHost(of site: URL?) -> String? {
    guard let host = site?.host()?.lowercased(), !host.isEmpty else { return nil }
    return PagePreference.normalizedHost(host)
  }

  /// scheme://host[:port] of an http(s) page on `host`'s site (nil otherwise).
  public nonisolated static func pageOrigin(of url: URL?, host: String) -> URL? {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let pageHost = url.host()?.lowercased(), PagePreference.normalizedHost(pageHost) == host else { return nil }
    return URL(string: "\(scheme)://\(pageHost)\(url.port.map { ":\($0)" } ?? "")")
  }

  /// A row's camera / microphone answer for a page asking. A private page keeps apart, as Chrome's incognito does: a
  /// saved row's Never applies there, its Allow doesn't (`savedRowOnPrivatePage`; a private page's own row, edited on a
  /// private page, applies whole). Every other saved setting still reaches private pages as before.
  @MainActor
  public static func mediaAnswer(_ kind: SitePermissionKind, of row: PagePreference, savedRowOnPrivatePage: Bool) -> PagePreference.Permission? {
    let value = permission(kind, of: row)
    return savedRowOnPrivatePage && value == .always ? nil : value
  }

  /// A card's lasting camera / microphone answer ("Always allow" / "Never allow") as its site's row (an extension's:
  /// keyed by its id), so it's shared by every workspace's profile and synced, as every row is. It replaces the row's
  /// value. No row is made for what the Default row gives anyway, and a row left matching the default goes. True when a
  /// row changed.
  @MainActor @discardableResult
  public static func keepMediaAnswer(_ value: PagePreference.Permission, kind: SitePermissionKind, host: String,
                                     store: any SitePreferenceStore) -> Bool {
    guard kind == .camera || kind == .microphone, !host.isEmpty else { return false }
    let existing = store.sitePreferences.first { PagePreference.normalizedHost($0.host) == host }
    guard existing.flatMap({ permission(kind, of: $0) }) != value else { return false }
    if existing == nil, value == defaultMediaValue(kind, store.defaultPreference) { return false }
    let row = existing ?? PagePreference(host: host)
    if existing == nil { store.add(row) }
    setPermission(kind, value, on: row)
    if matchesDefault(row, defaultPreference: store.defaultPreference) { store.remove(row) }
    return true
  }

  /// The one-time merge of a profile's camera / microphone answers kept before they were rows
  /// (`SavedSiteContentSettings`). Answers that are what the Default row gives are no answers (Chromium reads the
  /// default for an origin with nothing of its own). It fills only a row with no value of its own for that kind; among
  /// the old answers, Never wins: a Never replaces what an earlier merge filled (`filled`, "host|kind") and the row still
  /// holds. A row's own value (made in Settings, on a card, or by another Mac) always decides. True when a row changed.
  @MainActor @discardableResult
  public static func mergeMediaAnswers(_ answers: [SavedSiteContentSettings.MediaAnswer], store: any SitePreferenceStore,
                                       filled: inout [String: PagePreference.Permission]) -> Bool {
    var combined: [String: (host: String, kind: SitePermissionKind, value: PagePreference.Permission)] = [:]
    for answer in answers where answer.kind == .camera || answer.kind == .microphone {
      let key = "\(answer.host)|\(answer.kind.rawValue)"
      if combined[key]?.value == .deny { continue }
      combined[key] = (answer.host, answer.kind, answer.value)
    }
    var changed = false
    for (key, answer) in combined.sorted(by: { $0.key < $1.key }) {
      guard answer.value != defaultMediaValue(answer.kind, store.defaultPreference) else { continue }
      let existing = store.sitePreferences.first { PagePreference.normalizedHost($0.host) == answer.host }
      let current = existing.flatMap { permission(answer.kind, of: $0) }
      if let current {
        // Only what a merge filled and the row still holds, and only by a Never.
        guard answer.value == .deny, current != .deny, filled[key] == current else { continue }
      }
      let row = existing ?? PagePreference(host: answer.host)
      if existing == nil { store.add(row) }
      setPermission(answer.kind, answer.value, on: row)
      filled[key] = answer.value
      changed = true
    }
    return changed
  }

  /// What the Default row gives a site for camera / microphone, as it acts (its "Allow" from an older build is Ask).
  @MainActor
  static func defaultMediaValue(_ kind: SitePermissionKind, _ defaultPreference: PagePreference) -> PagePreference.Permission {
    kind.defaultRowValue(permission(kind, of: defaultPreference)) ?? .ask
  }

  /// Content settings Chrome should hold for a site row (inherit → `.default`).
  @MainActor
  public static func contentSettings(for preference: PagePreference) -> [(ContentSettingKind, ContentSettingValue)] {
    var settings = SitePermissionKind.allCases.map { ($0.contentSetting, permission($0, of: preference)?.contentSettingValue ?? .default) }
    let ads: ContentSettingValue
    switch preference.adBlockSetting {
    case .on: ads = .block
    case .off: ads = .allow
    case nil: ads = .default
    }
    settings.append((.ads, ads))
    return settings
  }
}

/// Edits one host's preferences (or the default row) with the same rules (Preferences › Websites, website settings
/// list, page settings popover).
@MainActor
@Observable
public final class SitePreferenceEditor {
  @ObservationIgnored public let store: any SitePreferenceStore
  @ObservationIgnored public let engine: (any BrowserEngine)?
  @ObservationIgnored public let profile: ProfileKind
  /// The page the editor was opened for, when its profile isn't `profile` ("separate cookies" workspace): it gets the
  /// content settings too, and shows what its prompts were answered.
  @ObservationIgnored public let pageProfile: ProfileKind?
  /// That page's own origin when it isn't https://<host> (http, a port, "www."): its prompts' answers are kept for it.
  @ObservationIgnored public let pageOrigin: URL?
  /// Normalized host; nil = the default row.
  public let host: String?
  public private(set) var preference: PagePreference
  /// Bumped on every edit (views re-read the reference-type preference).
  public private(set) var revision = 0

  /// `pageURL`: the page the editor was opened for (its site's origin is written and read as well).
  public init(host: String?, store: any SitePreferenceStore, engine: (any BrowserEngine)? = nil, profile: ProfileKind = .shared,
              pageProfile: ProfileKind? = nil, pageURL: URL? = nil) {
    let host = PagePreference.normalizedHost(host).flatMap { $0.isEmpty ? nil : $0 }
    self.host = host
    self.store = store
    self.engine = engine
    self.profile = profile
    self.pageProfile = pageProfile == profile ? nil : pageProfile
    self.pageOrigin = host.flatMap { SitePreferenceRules.pageOrigin(of: pageURL, host: $0) }
    self.preference = host.flatMap { host in store.sitePreferences.first { PagePreference.normalizedHost($0.host) == host } } ?? store.defaultPreference
  }

  public var title: String { host.map { "Settings for \($0)" } ?? "Default settings" }
  /// Editing a private page's settings (`PrivateSitePreferenceStore`).
  public var isPrivate: Bool { store is PrivateSitePreferenceStore }
  /// The page's site key for clearing. Use its actual origin so host exceptions such as www.ck keep their full name.
  public var websiteDataSite: String? {
    (SiteMatching.host(of: pageOrigin) ?? host).map(SiteMatching.registrableSite(of:))
  }
  /// Whose cookies and storage the site menu's "Clear" clears: the page's own profile. None on a private page (its data
  /// goes with the page): clearing the site in Personal instead would sign the person out there.
  public var websiteDataProfile: ProfileKind? {
    let profile = pageProfile ?? profile
    return isPrivate || profile.isIncognito ? nil : profile
  }
  private var defaultPreference: PagePreference { store.defaultPreference }
  public var isDefaultRow: Bool { host == nil }

  // MARK: Effective values

  public func permission(_ kind: SitePermissionKind) -> PagePreference.Permission {
    _ = revision
    if isDefaultRow { return kind.defaultRowValue(rowPermission(kind)) ?? .ask }
    return answeredPermission(kind) ?? rowPermission(kind)
  }

  /// What this row's picker offers (`SitePermissionKind.defaultRowOptions` on the default row).
  public func options(_ kind: SitePermissionKind) -> [PagePreference.Permission] {
    isDefaultRow ? kind.defaultRowOptions : kind.options
  }

  private func rowPermission(_ kind: SitePermissionKind) -> PagePreference.Permission {
    // What a site inherits from the default row is what that row acts as (its camera / microphone "Allow" is Ask). A site
    // with no row of its own edits the default row's object until its first change (`init`): read as the default too.
    let own = SitePreferenceRules.permission(kind, of: preference)
    return (preference.isDefault ? kind.defaultRowValue(own) : own)
      ?? kind.defaultRowValue(SitePreferenceRules.permission(kind, of: defaultPreference))
      ?? SitePreferenceRules.permission(kind, of: .makeBaseDefault()) ?? .ask
  }

  /// Camera / microphone allowed or blocked in the site's prompt (kept by the engine for the page's profile, not in
  /// the row) when that isn't what the row gives: shown, so it can be changed or reset. An Allow for this visit only
  /// isn't kept, so it isn't shown: the row's value is what stays, and choosing Allow keeps one.
  private func answeredPermission(_ kind: SitePermissionKind) -> PagePreference.Permission? {
    guard kind == .camera || kind == .microphone, let engine else { return nil }
    let row = rowPermission(kind)
    for origin in pageOrigin.map({ [$0] }) ?? origins {  // the page's own when known (not another "www." variant's)
      let answered: PagePreference.Permission?
      let profile = pageProfile ?? profile
      switch engine.contentSetting(kind.contentSetting, origin: origin, profile: profile) {
      case .allow where engine.contentSettingIsAllowedOnce(kind.contentSetting, origin: origin, profile: profile): answered = nil
      case .allow: answered = .always
      case .block: answered = .deny
      default: answered = nil
      }
      if let answered, answered != row { return answered }
    }
    return nil
  }

  /// 50…200 %.
  public var zoomPercent: Int {
    _ = revision
    return Int(((preference.zoomFactor ?? defaultPreference.zoomFactor ?? 1) * 100).rounded())
  }

  /// nil = "Dew".
  public var userAgent: String? {
    _ = revision
    return preference.userAgent ?? defaultPreference.userAgent
  }

  public var openIn: PagePreference.OpenInWorkspace {
    _ = revision
    return preference.openInWorkspace ?? defaultPreference.openInWorkspace ?? .junkDrawer
  }

  /// "Reset" is enabled when the row differs from what it would inherit.
  public var canReset: Bool {
    _ = revision
    return !SitePreferenceRules.matchesDefault(preference, defaultPreference: defaultPreference)
      || SitePermissionKind.allCases.contains { answeredPermission($0) != nil }
      || thirdPartyCookiesAllowed
  }

  // MARK: Third-party cookies on this site (patch 0054)

  /// The page's site, for third-party cookies: its own origin when known, else https://<host>.
  private var cookieSiteURL: URL? { pageOrigin ?? host.flatMap { URL(string: "https://\($0)/") } }
  /// Where the site's allow and grants live: the page's own profile (a private page's, a "separate cookies" workspace's).
  private var cookieProfile: ProfileKind { pageProfile ?? profile }

  /// A site's editor with an engine that can allow third-party cookies on one site. The view also hides the row while
  /// third-party cookies are on everywhere.
  public var supportsThirdPartyCookies: Bool {
    host != nil && cookieSiteURL != nil && engine?.supportsThirdPartyCookiesPerSite == true
  }

  /// Third-party cookies allowed while this site is the page ("Allowed"), not blocked ("Blocked").
  public var thirdPartyCookiesAllowed: Bool {
    _ = revision
    guard supportsThirdPartyCookies, let engine, let site = cookieSiteURL else { return false }
    return engine.areThirdPartyCookiesAllowed(onSite: site, profile: cookieProfile)
  }

  /// Allows or blocks them on this site; the site's open pages reload.
  public func setThirdPartyCookiesAllowed(_ allowed: Bool) {
    guard supportsThirdPartyCookies, let engine, let site = cookieSiteURL, allowed != thirdPartyCookiesAllowed else { return }
    engine.setThirdPartyCookies(allowed, onSite: site, profile: cookieProfile)
    store.thirdPartyCookiesDidChange(on: site)
    revision += 1
  }

  /// The embedded sites a login pop-up (or a storage-access prompt) let use their cookies here, until when.
  public var storageAccessGrants: [StorageAccessGrant] {
    _ = revision
    guard supportsThirdPartyCookies, let engine, let site = cookieSiteURL else { return [] }
    return engine.storageAccessGrants(onSite: site, profile: cookieProfile)
  }

  public func removeStorageAccessGrant(_ grant: StorageAccessGrant) {
    guard let engine, let site = cookieSiteURL else { return }
    engine.revokeStorageAccess(for: grant.site, onSite: site, profile: cookieProfile)
    revision += 1
  }

  /// "google.com can use its cookies here until 27 Dec" (no date when it's kept until removed).
  public static func grantLine(_ grant: StorageAccessGrant, now: Date = Date(), locale: Locale = .current) -> String {
    let host = URL(string: grant.site)?.host() ?? grant.site
    guard let expires = grant.expires else { return "\(host) can use its cookies here" }
    let sameYear = Calendar.current.component(.year, from: expires) == Calendar.current.component(.year, from: now)
    let style = Date.FormatStyle(locale: locale).day().month(.abbreviated)
    return "\(host) can use its cookies here until \(expires.formatted(sameYear ? style : style.year()))"
  }

  // MARK: Edits

  public func setPermission(_ kind: SitePermissionKind, _ value: PagePreference.Permission) {
    mutate(setting: [kind.contentSetting]) { SitePreferenceRules.setPermission(kind, value, on: $0) }
  }

  public func setZoomPercent(_ percent: Int) { mutate { $0.zoomFactor = Double(percent) / 100 } }
  /// The site's own zoom, nil for none (the default row's then): what a suggestion's Undo puts back.
  public var zoomFactorSetting: Double? {
    _ = revision
    guard let host = PagePreference.normalizedHost(host), PagePreference.normalizedHost(preference.host) == host else { return nil }
    return preference.zoomFactor
  }
  public func setZoomFactor(_ factor: Double?) { mutate { $0.zoomFactor = factor } }
  public func setUserAgent(_ title: String?) { mutate { $0.userAgent = title } }
  public func setOpenIn(_ value: PagePreference.OpenInWorkspace) { mutate { $0.openInWorkspace = value } }

  /// Old "Reset": the default row goes back to the base defaults; a site row takes the default row's values (which
  /// makes it match the default, so it is deleted).
  public func reset() {
    // A site's editor (it can reset a prompt's answer while the site has no row): its row, never the default row.
    let reference = isDefaultRow ? PagePreference.makeBaseDefault() : defaultPreference
    let target = host.map { store.row(forEditing: preference, host: $0) } ?? preference
    preference = target
    for kind in SitePermissionKind.allCases {
      // A site takes the default as it acts: a camera / microphone "Allow" an older build stored there is the Ask it
      // acts as, never a real Allow for the site (the default row's own Reset goes to the base defaults).
      let value = SitePreferenceRules.permission(kind, of: reference)
      SitePreferenceRules.setPermission(kind, isDefaultRow ? value : kind.defaultRowValue(value), on: target)
    }
    target.adBlockSetting = reference.adBlockSetting
    target.zoomFactor = reference.zoomFactor
    target.userAgent = reference.userAgent
    // The default row keeps where links from other apps open and the link preview mode's mirror (Pages & Links').
    if !isDefaultRow {
      target.popOutSetting = reference.popOutSetting
      target.openInWorkspace = reference.openInWorkspace
    }
    finishEdit(setting: Set(ContentSettingKind.allCases))  // prompts' camera / microphone answers too
    if thirdPartyCookiesAllowed { setThirdPartyCookiesAllowed(false) }  // the site's own allow (Chromium's, not the row's)
  }

  /// `setting`: the content settings the edit is about. Only those are written: rewriting another one would undo what
  /// the site's prompts were answered (camera, microphone) — and stop a call using them.
  private func mutate(setting: Set<ContentSettingKind> = [], _ change: (PagePreference) -> Void) {
    if let host { preference = store.row(forEditing: preference, host: host) }
    change(preference)
    finishEdit(setting: setting)
  }

  private func finishEdit(setting: Set<ContentSettingKind>) {
    var edited: PagePreference? = preference.isDefault ? nil : preference
    var writes: [ContentSettingWrite] = []
    if let site = edited, SitePreferenceRules.matchesDefault(site, defaultPreference: defaultPreference) {
      store.remove(site)
      if store.sitePreferences.contains(where: { $0 === site }) {
        // Kept (a private page's row hiding a saved one, `PrivateSitePreferenceStore.remove`): its own values count —
        // an inherited one would let the saved row's block through to the private page.
        writes = Self.writes(setting, of: site)
      } else {
        preference = defaultPreference
        writes = Self.writes(setting, of: PagePreference(host: host))
        // What the row had set itself goes too where it still holds (a prompt's answer given since stays): a "Never"
        // left behind would block the site with nothing in its settings saying so.
        writes += SitePreferenceRules.contentSettings(for: site).filter { !setting.contains($0.0) && $0.1 != .default }
          .map { ContentSettingWrite($0.0, .default, ifCurrently: $0.1) }
      }
      edited = site
    } else if let site = edited {
      writes = Self.writes(setting, of: site)
    }
    applyContentSettings(writes)
    store.didChange(edited, contentSettings: writes)
    revision += 1
  }

  private static func writes(_ kinds: Set<ContentSettingKind>, of site: PagePreference) -> [ContentSettingWrite] {
    SitePreferenceRules.contentSettings(for: site).filter { kinds.contains($0.0) }.map { ContentSettingWrite($0.0, $0.1) }
  }

  private var origins: [URL] { host.map { SitePreferenceRules.origins(host: $0, pageURL: pageOrigin) } ?? [] }

  private func applyContentSettings(_ writes: [ContentSettingWrite]) {
    guard let engine else { return }
    for write in writes {
      for origin in origins {
        for profile in [profile] + (pageProfile.map { [$0] } ?? []) {
          write.apply(to: engine, origin: origin, profile: profile)
        }
      }
    }
  }
}
