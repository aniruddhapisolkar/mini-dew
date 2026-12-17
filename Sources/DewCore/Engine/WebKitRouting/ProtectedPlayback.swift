import Foundation

/// What a page's media watcher saw of protected (EME) playback: Chromium's observer in the helper
/// (Sources/Helper/helper_app.mm, `kMediaObserver`, main world) and the WebKit page script (`WebKitPageScripts`, its own
/// content world). Sent as JSON in the script message `ProtectedPlaybackReport.messageName`; the engine adds the frame's
/// address and whether it's the main frame. Only facts: whether it's a failure is `ProtectedPlaybackClassifier`'s call.
public struct ProtectedPlaybackReport: Sendable, Equatable, Decodable {
  public enum Kind: String, Sendable, Decodable {
    /// `requestMediaKeySystemAccess` rejected (Chromium only: the WebKit script can't see the page's calls).
    case accessRejected = "access-rejected"
    /// `MediaKeySession.generateRequest` / `update` rejected (Chromium only).
    case generateRejected = "generate-rejected"
    case updateRejected = "update-rejected"
    /// A key session's statuses changed to a bad one (Chromium only).
    case keyStatus = "key-status"
    /// The media element's `error` while it had media keys.
    case mediaError = "media-error"
    /// WebKit's legacy `webkitkeyerror` (old FairPlay players, `WebKitMediaKeys`).
    case legacyKeyError = "legacy-key-error"
    /// The element waited for a key (`waitingforkey`) and checked again after `ProtectedPlaybackClassifier.stallSeconds`.
    case stall
  }
  public var kind: Kind
  /// The key system: `com.widevine.alpha`, `com.apple.fps…`, `org.w3.clearkey`; nil when the watcher can't know it (WebKit's
  /// content world sees no `requestMediaKeySystemAccess`).
  public var keySystem: String?
  /// WebKit: the init data type of the failing element's own `encrypted` event (`sinf` / `skd`: FairPlay; `cenc`,
  /// `keyids`, `webm`: not known to be FairPlay).
  public var initDataType: String?
  /// accessRejected: the document has a media element with a source; and whether any key system was granted in it.
  public var media: Bool?
  public var granted: Bool?
  /// keyStatus: the bad status, and how many keys of the session were usable.
  public var status: String?
  public var usable: Int?
  /// mediaError: `MediaError.code`; whether the element had media keys; and whether it had a source when it failed (a
  /// player emptying its element, `src = ''` between episodes or ads, fails with code 4 and none).
  public var code: Int?
  public var keys: Bool?
  public var source: Bool?
  /// stall: how long since `waitingforkey`, whether the element played on meanwhile, is paused, its document hidden, and
  /// (Chromium) whether a key session's `update` succeeded since.
  public var stalledMs: Int?
  public var advanced: Bool?
  public var paused: Bool?
  public var hidden: Bool?
  public var updated: Bool?
  /// The event that led to it was the browser's own (`isTrusted`), not one the page dispatched.
  public var trusted: Bool?

  /// The script message's name, the same in both engines; never one a page script can send (the engines drop it).
  public static let messageName = "dew.protectedPlayback"

  public init(kind: Kind, keySystem: String? = nil, initDataType: String? = nil, media: Bool? = nil, granted: Bool? = nil,
              status: String? = nil, usable: Int? = nil, code: Int? = nil, keys: Bool? = nil, source: Bool? = nil, stalledMs: Int? = nil,
              advanced: Bool? = nil, paused: Bool? = nil, hidden: Bool? = nil, updated: Bool? = nil, trusted: Bool? = true) {
    self.kind = kind; self.keySystem = keySystem; self.initDataType = initDataType; self.media = media; self.granted = granted
    self.status = status; self.usable = usable; self.code = code; self.keys = keys; self.source = source; self.stalledMs = stalledMs
    self.advanced = advanced; self.paused = paused; self.hidden = hidden; self.updated = updated; self.trusted = trusted
  }

  public static func decode(_ body: String) -> ProtectedPlaybackReport? {
    guard body.utf8.count < 4096, let data = body.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(ProtectedPlaybackReport.self, from: data)
  }
}

/// Why protected playback failed.
public enum ProtectedPlaybackFailure: String, Sendable, Equatable {
  case accessRejected, generateRejected, updateRejected, keyStatus, mediaError, legacyKeyError, stall
}

/// "Protected playback failed", positive only: only an explicit error
/// for a key system that isn't Clear Key, in the main frame or a frame of the same site. Never "no license seen" (it
/// misfired on Hulu and Crunchyroll, which were playing), Clear Key, a probe without media, another site's (ad) frame,
/// a quality cap (one key restricted while another is usable), or a slow start.
public enum ProtectedPlaybackClassifier {
  /// Chromium: `waitingforkey` with no playback for this long is a stall. A license exchange (certificate, request,
  /// response) took 0.2-2 s on the lab's provider pages and real services; 10 s is five times the slowest of those and
  /// still short of the time a person gives a player before leaving. Chromium's watcher sees the license's `update`, so
  /// a key that came and a page still buffering isn't one. The watchers re-arm while the page is hidden or paused and
  /// end on any progress, so a slow start that then plays never reaches it. A Chromium stall shows the bar.
  public static let stallSeconds: Double = 10
  /// WebKit: a proven-FairPlay element's key wait (`waitingforkey`, or its `encrypted` / `webkitneedkey` with no key
  /// since) this long, with no `playing` / `canplay` / `loadeddata`, `readyState` under HAVE_FUTURE_DATA and no progress,
  /// per source (a seek or another source ends it), is a stall. WebKit's own-world watcher sees no license call, so a
  /// refused license on a real service usually shows only as this wait that never ends; the stall therefore switches a
  /// page routed to WebKit to Chromium by itself, but isn't saved, so a license that was only
  /// slow costs one visit. 15 s, not Chromium's 10: without `update` a slow license can't be told from a refused one, so
  /// the wait is 7.5 times the slowest exchange measured (2 s). Not 20: WebKit fails the element itself with a media
  /// error about 20 s into an unanswered key wait (the refused-license E2E on a physical M2, macOS 27: 20.4 s after the
  /// page opened, 23 Nov), and that explicit error is saved; at 20 s the two race and the error won. A license that
  /// comes later than that can't play in WebKit anyway, so waiting longer saves no working player.
  public static let webKitKeyWaitSeconds: Double = 15

  public enum KeySystemClass: Sendable, Equatable { case fairPlay, widevine, playReady, clearKey, unknown }

  public static func keySystemClass(_ report: ProtectedPlaybackReport) -> KeySystemClass {
    if let ks = report.keySystem?.lowercased() {
      if ks.contains("clearkey") { return .clearKey }
      if ks.hasPrefix("com.apple.fps") { return .fairPlay }
      if ks.hasPrefix("com.widevine") { return .widevine }
      if ks.contains("playready") { return .playReady }
    }
    switch report.initDataType?.lowercased() {
    case "sinf", "skd": return .fairPlay
    case "keyids": return .clearKey
    default: return .unknown
    }
  }

  /// The failure the report shows, or nil. `frameURL` / `pageURL`: the reporting frame's and the page's addresses.
  public static func classify(_ report: ProtectedPlaybackReport, engine: PageEngine, frameURL: URL?, isMainFrame: Bool,
                              pageURL: URL?) -> ProtectedPlaybackFailure? {
    guard report.trusted != false else { return nil }
    // Main frame or a frame of the page's own site; another site's frame (an ad player) never counts.
    if !isMainFrame {
      guard let frameHost = SiteMatching.host(of: frameURL), let pageHost = SiteMatching.host(of: pageURL),
            SiteMatching.sameSite(frameHost, pageHost) else { return nil }
    }
    switch keySystemClass(report) {
    // Only a key system the watcher saw: Chromium's knows the keys it saw made; WebKit's content world sees no page
    // call, so its element must have proven FairPlay (`sinf` / `skd` init data, the legacy `webkitneedkey`).
    case .clearKey, .unknown: return nil
    case .fairPlay, .widevine, .playReady: break
    }
    switch report.kind {
    case .accessRejected:
      // A probe without media, or a refusal followed by a grant (a player trying key systems in turn), isn't one.
      return report.media == true && report.granted == false ? .accessRejected : nil
    case .generateRejected: return .generateRejected
    case .updateRejected: return .updateRejected
    case .keyStatus:
      // Every key restricted or broken; one restricted beside a usable one is a quality cap.
      guard let status = report.status, ["output-restricted", "internal-error"].contains(status), (report.usable ?? 0) == 0 else { return nil }
      return .keyStatus
    case .mediaError:
      // A decode or source error with keys; an abort (1) is the page's, a network error (2) no key system's, and a source
      // error (4) on an element with no source left the player's emptying it.
      guard report.keys == true, let code = report.code, code == 3 || (code == 4 && report.source != false) else { return nil }
      return .mediaError
    case .legacyKeyError: return engine == .webkit ? .legacyKeyError : nil
    case .stall:
      let wait = engine == .webkit ? webKitKeyWaitSeconds : stallSeconds
      guard let ms = report.stalledMs, Double(ms) >= wait * 1000, report.advanced == false, report.paused != true,
            report.hidden != true, report.updated != true else { return nil }
      return .stall
    }
  }
}

/// One visit's fallback funnel: WebKit fails on a page it
/// was routed to → Dew loads it again in Chromium by itself (once per visit, after the unsaved-input check); an explicit
/// error saves the site's WebKit failure, a stall (`webKitKeyWaitSeconds`) doesn't (`WebKitRouting.playbackReport`);
/// Chromium fails → the bar (Open in Safari, Open in <another browser> as `WebKitRouting.otherBrowser()` picks, and Try in
/// WebKit when the page wasn't tried in WebKit this visit). Never back to WebKit by itself; one switch per direction per
/// visit; the bar once per attempt. A visit is a page's time on one site: it starts again when the page's main document commits on
/// another site.
public struct ProtectedVideoFunnel: Sendable, Equatable {
  /// What the bar offers besides Open in Safari (always) and Open in <another browser> (`WebKitRouting.otherBrowser()`,
  /// when one is installed).
  public struct BarOffer: Sendable, Equatable {
    /// "Try in WebKit": a Chromium page not tried in WebKit this visit.
    public var tryWebKit: Bool
    /// "Load in Chromium": a WebKit page that stays (opened in WebKit by the person, or with unsaved input).
    public var tryChromium: Bool
    public init(tryWebKit: Bool = false, tryChromium: Bool = false) { self.tryWebKit = tryWebKit; self.tryChromium = tryChromium }
  }

  public enum Action: Sendable, Equatable {
    case none
    /// Load the page's address again in Chromium (and save the site's WebKit failure, unless it was a stall).
    case reloadInChromium
    case showBar(BarOffer)
  }

  /// The visit's site (`SiteMatching.site`).
  public private(set) var site: String?
  public private(set) var triedWebKit = false
  public private(set) var switchedToChromium = false
  public private(set) var switchedToWebKit = false
  /// The bar was shown for the current attempt.
  public private(set) var barShown = false

  public init() {}

  /// The page's main document committed at `url` in `engine`. Another site starts a new visit; every document may show
  /// its own bar (the switches stay counted for the visit).
  public mutating func documentCommitted(_ url: URL?, engine: PageEngine) {
    let next = SiteMatching.host(of: url).map(SiteMatching.site(of:))
    if next != site {
      self = ProtectedVideoFunnel()
      site = next
    }
    barShown = false
    if engine == .webkit { triedWebKit = true }
  }

  /// The page is loaded again in `engine` (automatically, or by the person: the bar, the menu). A new attempt: the bar
  /// may show again for it.
  public mutating func switched(to engine: PageEngine) {
    if engine == .chromium { switchedToChromium = true } else { switchedToWebKit = true; triedWebKit = true }
    barShown = false
  }

  /// Protected playback failed in `engine`. `automaticWebKit`: the page is in WebKit because the list (or a saved
  /// failure's absence) put it there, not the person's choice. `hasUnsavedInput`: something typed would be lost (or a
  /// sign-in under way, or a form post's document): the bar with Load in Chromium instead of a switch by itself.
  public mutating func failed(in engine: PageEngine, automaticWebKit: Bool, hasUnsavedInput: Bool) -> Action {
    switch engine {
    case .webkit:
      triedWebKit = true
      if automaticWebKit, !switchedToChromium, !hasUnsavedInput {
        switchedToChromium = true
        barShown = false
        return .reloadInChromium
      }
      // Load in Chromium unless the person chose this WebKit page after Chromium this visit (the list's, Back's too).
      return bar(BarOffer(tryWebKit: false, tryChromium: !switchedToChromium || hasUnsavedInput || automaticWebKit))
    case .chromium:
      return bar(BarOffer(tryWebKit: !triedWebKit, tryChromium: false))
    }
  }

  private mutating func bar(_ offer: BarOffer) -> Action {
    guard !barShown else { return .none }
    barShown = true
    return .showBar(offer)
  }
}

/// The sites where WebKit couldn't play protected video, per profile, since this build of Dew: routing
/// sends them to Chromium. Cleared when Dew updates, so a site is tried in WebKit again after a fix ships. Private
/// pages' failures are kept in memory only, for the app's run. A key wait that ran out (a stall: maybe only a slow
/// license) isn't one; the site's second this run is (`stalled`).
@MainActor
public final class WebKitPlaybackFailures {
  private let defaults: UserDefaults
  private let build: String
  private var saved: Set<String>
  private var memoryOnly: Set<String> = []
  /// The sites (as `memoryOnly`'s keys) whose WebKit key wait ran out once this run.
  private var stalledOnce: Set<String> = []
  static let defaultsKey = "webKitPlaybackFailures"

  public init(defaults: UserDefaults = .standard, build: String = WebKitPlaybackFailures.currentBuild) {
    self.defaults = defaults
    self.build = build
    let stored = defaults.dictionary(forKey: Self.defaultsKey)
    if stored?["build"] as? String == build {
      saved = Set(stored?["sites"] as? [String] ?? [])
    } else {
      saved = []
      if stored != nil { defaults.removeObject(forKey: Self.defaultsKey) }
    }
  }

  /// The app's version and build (`CFBundleShortVersionString` + `CFBundleVersion`): an update changes it.
  public nonisolated static var currentBuild: String {
    let info = Bundle.main.infoDictionary
    return "\(info?["CFBundleShortVersionString"] as? String ?? "0")(\(info?["CFBundleVersion"] as? String ?? "0"))"
  }

  /// A profile's key: shared, an isolated profile's id; private pages aren't saved.
  public nonisolated static func key(site: String, profile: ProfileKind) -> String? {
    switch profile {
    case .shared: return "shared|" + site
    case .isolated(let id): return "isolated:\(id)|" + site
    case .incognito: return nil
    }
  }

  public func failed(site: String, profile: ProfileKind) -> Bool {
    if let key = Self.key(site: site, profile: profile) { return saved.contains(key) }
    return memoryOnly.contains(Self.privateKey(site: site, profile: profile))
  }

  public func save(site: String, profile: ProfileKind) {
    guard let key = Self.key(site: site, profile: profile) else {
      memoryOnly.insert(Self.privateKey(site: site, profile: profile))
      return
    }
    guard saved.insert(key).inserted else { return }
    defaults.set(["build": build, "sites": saved.sorted()], forKey: Self.defaultsKey)
  }

  /// WebKit's key wait ran out on the site: saved (as `save`) when it's the second time this run.
  public func stalled(site: String, profile: ProfileKind) {
    if !stalledOnce.insert(Self.privateKey(site: site, profile: profile)).inserted { save(site: site, profile: profile) }
  }

  /// The person chose an engine for the site (the menu): the saved failure gives way to it.
  public func forget(site: String, profile: ProfileKind) {
    stalledOnce.remove(Self.privateKey(site: site, profile: profile))
    guard let key = Self.key(site: site, profile: profile) else {
      memoryOnly.remove(Self.privateKey(site: site, profile: profile))
      return
    }
    guard saved.remove(key) != nil else { return }
    defaults.set(["build": build, "sites": saved.sorted()], forKey: Self.defaultsKey)
  }

  private static func privateKey(site: String, profile: ProfileKind) -> String {
    if case .incognito(let id, _) = profile { return "incognito:\(id)|" + site }
    return key(site: site, profile: profile) ?? site
  }
}
