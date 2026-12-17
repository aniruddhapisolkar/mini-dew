import Foundation

/// What a WebKit page's site prompts (location, camera, microphone, screen sharing) answer from, and what their answers
/// keep (WebKit routing): the same site settings a Chromium page's prompts use, so an answer given on one engine's page
/// holds on the other's, and Website settings reach both.
/// - Persistent profiles (shared, a workspace's separate one): Chromium's settings (`RoutingEngine.primary`), which hold
///   the prompts' kept answers and the app's Website settings rows.
/// - A private page's profile: kept here, in memory, for as long as the app runs (Chromium has no context for a WebKit
///   page's private profile). It also gets what the app writes for private pages (`RoutingEngine` forwards those), and
///   inherits a Never of its workspace's profile, as Chrome's incognito does (an Allow stays the regular profile's).
/// - "Allow this time" (a prompt allowed without "Remember for this site"): in memory, for the site's visit. It ends
///   once no WebKit page of that profile shows the site (`endVisits`), and a kept answer for the site replaces it, as
///   Chrome's one-time grants do.
/// - A certificate error the person continued past ("Continue anyway"): that host's certificate, for this run, per
///   profile, as Chrome keeps such a decision for the session.
@MainActor
public final class WebKitSiteDecisions {
  /// Chromium's settings, nil in a run without Chromium (tests): persistent profiles' answers are then kept here too.
  private let shared: (any BrowserEngine)?
  private var kept: [ProfileKind: [Key: ContentSettingValue]] = [:]
  private var once: [ProfileKind: Set<Key>] = [:]
  private var certificates: [ProfileKind: [String: Set<Data>]] = [:]

  private struct Key: Hashable {
    var kind: ContentSettingKind
    var origin: String
  }

  public init(shared: (any BrowserEngine)?) { self.shared = shared }

  /// `url`'s origin as the settings key it: scheme, host and a port other than the scheme's own ("https://example.com").
  /// Nil for a page without one (about:blank, data:).
  public static func origin(of url: URL?) -> URL? {
    guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
    var c = URLComponents()
    c.scheme = scheme
    c.host = host
    if let port = url.port, port != (scheme == "https" ? 443 : 80) { c.port = port }
    return c.url
  }

  private func key(_ kind: ContentSettingKind, _ origin: URL) -> Key {
    Key(kind: kind, origin: (Self.origin(of: origin) ?? origin).absoluteString)
  }

  /// Whether `host` only allows secure connections, as Chromium knows it for `profile`: its preload list and what sites
  /// asked for there (a private page's: the preload list only, never its workspace's sites). False when Chromium can't
  /// say.
  public func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool {
    guard let shared else { return false }
    return await shared.requiresSecureConnections(host: host, profile: profile)
  }

  private func storesHere(_ profile: ProfileKind) -> Bool { profile.isIncognito || shared == nil }

  /// The workspace's profile a private profile is off the record of.
  private static func parent(of profile: ProfileKind) -> ProfileKind? {
    guard case .incognito(_, let parent) = profile else { return nil }
    return parent.map { .isolated(id: $0) } ?? .shared
  }

  /// What applies to `kind` for `origin` now: an Allow for this visit, the kept answer or Website settings' value, else
  /// the default (`.default` / `.ask`: ask).
  public func value(_ kind: ContentSettingKind, origin url: URL, profile: ProfileKind) -> ContentSettingValue {
    let origin = Self.origin(of: url) ?? url
    let k = key(kind, origin)
    if once[profile]?.contains(k) == true { return .allow }
    guard storesHere(profile) else { return shared?.contentSetting(kind, origin: origin, profile: profile) ?? .default }
    if let v = kept[profile]?[k], v != .default { return v }
    // A Chromium context of the same private profile (none for a WebKit page's own), then the workspace's Never.
    if let v = shared?.contentSetting(kind, origin: origin, profile: profile), v != .default { return v }
    if let parent = Self.parent(of: profile), value(kind, origin: origin, profile: parent) == .block { return .block }
    return .default
  }

  /// Keeps `value` for the site (a prompt's remembered answer, or the app's setting for a private page). It replaces an
  /// Allow for this visit.
  public func set(_ kind: ContentSettingKind, origin url: URL, value: ContentSettingValue, profile: ProfileKind) {
    let origin = Self.origin(of: url) ?? url
    let k = key(kind, origin)
    once[profile]?.remove(k)
    if storesHere(profile) {
      kept[profile, default: [:]][k] = value == .default ? nil : value
    } else {
      shared?.setContentSetting(kind, origin: origin, value: value, profile: profile)
    }
  }

  /// The value kept for a private profile itself (not the workspace's it inherits): `.default` when none.
  public func keptValue(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    kept[profile]?[key(kind, origin)] ?? .default
  }

  /// "Allow this time": `kind` for the site until its visit ends.
  public func allowOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) {
    once[profile, default: []].insert(key(kind, origin))
  }

  /// A lasting answer for the site came from elsewhere (Website settings): its Allow for this visit ends.
  public func endOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) {
    once[profile]?.remove(key(kind, origin))
  }

  public func isAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    once[profile]?.contains(key(kind, origin)) == true
  }

  /// The visits that ended: an Allow for this visit stays only for a site a WebKit page of its profile still shows
  /// (`showing`: each live page's profile and site).
  public func endVisits(showing: [(profile: ProfileKind, origin: URL?)]) {
    var live: [ProfileKind: Set<String>] = [:]
    for page in showing {
      if let origin = Self.origin(of: page.origin) { live[page.profile, default: []].insert(origin.absoluteString) }
    }
    for (profile, keys) in once {
      let kept = keys.filter { live[profile]?.contains($0.origin) == true }
      once[profile] = kept.isEmpty ? nil : kept
    }
  }

  /// A private profile's pages are gone: what it kept goes with it.
  public func forget(_ profile: ProfileKind) {
    guard profile.isIncognito else { return }
    kept[profile] = nil
    once[profile] = nil
    certificates[profile] = nil
  }

  // MARK: Prompts' answers

  /// What a site prompt's answer keeps, for each kind it asked (Chrome's rules, `PromptCopy.Answers`):
  /// - an Allow with "Remember for this site", or an Allow of a kind that can't be allowed once: kept for the site;
  /// - an Allow without it: for this visit;
  /// - a Don't allow with "Remember": Never for the site;
  /// - a Don't allow without it, or a dismissal: nothing (asked again next time).
  public func record(_ kinds: Set<ContentSettingKind>, origin: URL, profile: ProfileKind, allowed: Bool, remember: Bool,
                     canAllowOnce: Bool) {
    for kind in kinds {
      if allowed {
        if remember || !canAllowOnce { set(kind, origin: origin, value: .allow, profile: profile) } else { allowOnce(kind, origin: origin, profile: profile) }
      } else if remember {
        set(kind, origin: origin, value: .block, profile: profile)
      }
    }
  }

  // MARK: Certificates

  /// The person continued past `host`'s certificate error: its certificate (`leaf`, DER) is let through for this run.
  public func allowCertificate(_ leaf: Data, host: String, profile: ProfileKind) {
    certificates[profile, default: [:]][host.lowercased(), default: []].insert(leaf)
  }

  /// Whether the person continued past `host`'s error with this certificate.
  public func allowsCertificate(_ leaf: Data, host: String, profile: ProfileKind) -> Bool {
    certificates[profile]?[host.lowercased()]?.contains(leaf) == true
  }

  /// Whether any certificate was let through for `host`: only then does a WebKit page look at its certificate itself.
  public func hasCertificateException(host: String, profile: ProfileKind) -> Bool {
    certificates[profile]?[host.lowercased()]?.isEmpty == false
  }
}

public extension ContentSettingKind {
  /// The site setting a permission prompt's kind is kept in (nil: none of Dew's).
  init?(_ kind: PermissionKind) {
    switch kind {
    case .geolocation: self = .geolocation
    case .notifications: self = .notifications
    case .camera: self = .camera
    case .microphone: self = .microphone
    case .screenCapture: self = .screenCapture
    case .clipboard: self = .clipboard
    default: return nil
    }
  }

  init(_ kind: MediaCaptureKind) {
    switch kind {
    case .camera: self = .camera
    case .microphone: self = .microphone
    case .screenVideo, .screenAudio: self = .screenCapture
    }
  }
}

/// A link a WebKit page can't show (another app's: mailto:, zoommtg:, spotify:): what the page asks of the app instead
/// (`BrowserHandleDelegate.requestsExternalProtocol`, as a Chromium page's).
public enum WebKitLinkSchemes {
  /// The schemes a WebKit page loads itself.
  public static let pageSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript"]

  /// True when `url` is another app's link, to be asked about.
  public static func opensAnotherApp(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
    return !pageSchemes.contains(scheme)
  }
}
