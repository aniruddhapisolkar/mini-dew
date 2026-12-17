import AppKit
import DewCore
import WebKit

/// Sites' notifications on WebKit pages, through WebKit's private notification calls (`WebKitNotificationSPI`) and
/// posted by Dew itself (`SiteNotificationPoster`).
///
/// - Asking: WebKit's UI-delegate call (`WebKitBrowserHandle`) comes here. The site's settings are Chromium's content
///   settings for the page's profile (`contentSetting`, the routing engine's primary), so a site's WebKit and Chromium
///   pages agree: allowed or blocked → answered with no card; otherwise Dew's permission card (`requestsPermission`),
///   whose answer is kept there as a Chromium page's would be (`SiteNotificationPolicy.answer`). Private pages: refused.
/// - `Notification.permission`: WebKit keeps a map (origin → allowed) per process pool, and each profile has its own
///   pool (`WebKitBrowserEngine.processPool(for:)`). Each navigation pushes its origin's setting to its profile's pool
///   only (`pushPolicy`); a store's new web processes are seeded from what was pushed for its profile (the data-store
///   delegate's `notificationPermissionsForWebsiteDataStore:`). A private context's pool gets no provider and no push:
///   it never says "granted". The shared service-worker manager is never pushed to: a worker's permission comes from its
///   store's seed or its calling page, never from that manager's map (measured on macOS 26.7).
/// - Showing: the provider's `show` (a page's `new Notification`, a service worker's `showNotification`). Checked again
///   for the page's profile and its mute (`WebNotificationMuting`): a page's own, and for a service worker's, every
///   open page of its site in that profile muted (Chromium's filter wraps `showNotification` in the calling page, which
///   WebKit doesn't name). Then posted; a click shows the page and fires its `onclick` (a service worker gets
///   `notificationclick`); the page's `close()` and its going take the banner off.
///
/// When WebKit lacks a call (`WebKitNotificationSPI.loaded`), nothing is installed and pages are refused as before.
@MainActor
final class WebKitNotifications: NSObject {
  static let shared = WebKitNotifications()

  weak var engine: WebKitBrowserEngine?
  /// Chromium's content setting for notifications at an origin in a profile.
  var setting: (URL, ProfileKind) -> ContentSettingValue = { _, _ in .default }
  /// Keeps an answer as the origin's setting in the profile (Chromium's, as a Chromium page's answer is).
  var keep: (URL, ContentSettingValue, ProfileKind) -> Void = { _, _, _ in }
  let poster = SiteNotificationPoster.shared

  private let spi = WebKitNotificationSPI.loaded.spi
  /// Each persistent profile's pool's manager (its key, `profileKey`).
  private var managers: [String: UnsafeRawPointer] = [:]
  private var serviceWorkerManager: UnsafeRawPointer?
  /// The pools whose manager has the provider, kept: a manager lives as long as its pool, and WebKit's calls on a
  /// freed one crash (macOS 15 made a pool per configuration).
  private var pools: [WKProcessPool] = []
  /// The key of a store's delegate, held by the store itself (`objc_setAssociatedObject`): it lives as long as its
  /// store, and a new store at a freed one's address gets its own (an identity key would skip it).
  private static let delegateKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
  private var reportedMissing = false
  let registry = SiteNotificationRegistry<WebKitSiteNotification>()
  /// What each profile's pool's map holds per origin ("profile|origin"; nil: "default"), and per profile what was pushed
  /// for it (new web processes' seed).
  private var pushed: [String: Bool] = [:]
  private var pushedByProfile: [String: [String: Bool]] = [:]
  /// Every origin pushed per profile, "default" ones too (read again when the default changes).
  private var knownOrigins: [String: Set<String>] = [:]

  // MARK: Setup

  /// Installs the provider on the page's process pool (once per pool) and the data-store delegate on its store.
  func prepare(_ configuration: WKWebViewConfiguration, profile: ProfileKind) {
    guard let spi else {
      if !reportedMissing {
        reportedMissing = true
        NSLog("Dew: WebKit notifications: SPI missing (%@)", WebKitNotificationSPI.loaded.missing ?? "?")
      }
      return
    }
    // A private context's pool: nothing (refused, never pushed, never shown), so nothing keeps it or its manager.
    let pool = configuration.processPool
    if !profile.isIncognito, !pools.contains(where: { $0 === pool }),
       let manager = spi.contextGetNotificationManager(Unmanaged.passUnretained(pool).toOpaque()) {
      pools.append(pool)
      managers[Self.profileKey(profile)] = manager
      install(spi, on: manager)
    }
    if serviceWorkerManager == nil, let manager = spi.sharedServiceWorkerManager() {
      serviceWorkerManager = manager
      install(spi, on: manager)
    }
    let store = configuration.websiteDataStore
    // The store's private `_delegate` property (its setter is `set_delegate:`; there's no `_setDelegate:`).
    let setter = NSSelectorFromString("set_delegate:")
    if objc_getAssociatedObject(store, Self.delegateKey) == nil, store.responds(to: setter) {
      let delegate = StoreDelegate(profile: profile, owner: self)
      objc_setAssociatedObject(store, Self.delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
      store.perform(setter, with: delegate)
    }
  }

  /// The provider's callbacks: WebKit calls them on the main thread; clientInfo is the manager.
  private func install(_ spi: WebKitNotificationSPI, on manager: UnsafeRawPointer) {
    typealias R = UnsafeRawPointer
    let show: @convention(c) (R?, R?, R?) -> Void = { page, notification, info in
      MainActor.assumeIsolated { WebKitNotifications.shared.show(pageRef: page, notification: notification, manager: info) }
    }
    let cancel: @convention(c) (R?, R?) -> Void = { notification, info in
      MainActor.assumeIsolated { WebKitNotifications.shared.cancelled(notification, manager: info) }
    }
    let clear: @convention(c) (R?, R?) -> Void = { ids, info in
      MainActor.assumeIsolated { WebKitNotifications.shared.cleared(ids, manager: info) }
    }
    let nothing: @convention(c) (R?, R?) -> Void = { _, _ in }
    // The pool-wide seed: none (each store's comes from its delegate, per profile).
    let permissions: @convention(c) (R?) -> R? = { _ in nil }
    let provider = WebKitNotificationSPI.makeProvider(
      clientInfo: manager, show: unsafeBitCast(show, to: R.self), cancel: unsafeBitCast(cancel, to: R.self),
      destroy: unsafeBitCast(nothing, to: R.self), permissions: unsafeBitCast(permissions, to: R.self),
      clear: unsafeBitCast(clear, to: R.self), nop: unsafeBitCast(nothing, to: R.self))
    spi.setProvider(manager, provider)
  }

  // MARK: Permission

  /// WebKit's origin string ("https://example.com", "http://localhost:8765"): the key of its permission map.
  static func originString(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
    let defaultPort = scheme == "https" ? 443 : 80
    let host6 = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    if let port = url.port, port != defaultPort { return "\(scheme)://\(host6):\(port)" }
    return "\(scheme)://\(host6)"
  }

  static func profileKey(_ profile: ProfileKind) -> String {
    switch profile {
    case .shared: return "shared"
    case .isolated(let id): return "isolated:" + id
    case .incognito(let id, _): return "incognito:" + id
    }
  }

  /// A page's `Notification.requestPermission()` (WebKit asks only with a user gesture). `decide` is WebKit's handler.
  func requestPermission(from page: WebKitBrowserHandle, origin: URL?, decide: @escaping (Bool) -> Void) {
    guard spi != nil, let origin, let key = Self.originString(origin) else { decide(false); return }
    let profile = page.profile
    switch SiteNotificationPolicy.request(setting: setting(origin, profile), isPrivate: profile.isIncognito) {
    case .allow:
      pushPolicy(key, true, profile: profile)
      decide(true)
    case .deny:
      decide(false)
    case .ask:
      let request = WebKitNotificationPermissionRequest(origin: origin) { [weak self] decision, remember in
        guard let self else { decide(false); return }
        self.answered(decision, remember: remember, origin: origin, key: key, profile: profile, decide: decide)
      }
      page.ask(request)
    }
  }

  private func answered(_ decision: PermissionDecision, remember: Bool, origin: URL, key: String, profile: ProfileKind,
                        decide: (Bool) -> Void) {
    let answer = SiteNotificationPolicy.answer(decision, remember: remember)
    if let value = answer.keep { keep(origin, value, profile) }
    if !answer.forget { pushPolicy(key, answer.granted, profile: profile) }
    decide(answer.granted)
    // WebKit kept the "denied" it just answered in the page's process: the page goes back to "default", as nothing
    // was kept (after the answer, which reaches the page's process first).
    if answer.forget {
      DispatchQueue.main.async { MainActor.assumeIsolated { self.pushPolicy(key, nil, profile: profile, force: true) } }
    }
  }

  /// The origin's setting for the page's profile, brought to WebKit's map before the page's document exists (each
  /// navigation, main frame and frames). A private page's navigation pushes nothing: its requests are refused anyway,
  /// and WebKit's map is shared with the person's other pages.
  func navigating(to url: URL, profile: ProfileKind) {
    guard spi != nil, !profile.isIncognito, let key = Self.originString(url) else { return }
    pushPolicy(key, SiteNotificationPolicy.pageState(setting: setting(url, profile), isPrivate: false), profile: profile)
  }

  /// A site's setting changed through `RoutingEngine` (Website settings): WebKit's pages hear it now. (A Chromium page's
  /// prompt answer is Chromium's alone: an open WebKit page hears it at its next navigation or request.)
  func settingChanged(origin: URL, profile: ProfileKind) { navigating(to: origin, profile: profile) }

  /// The default changed ("From webpages: Never"): every origin WebKit knows is read again.
  func defaultChanged() {
    for (profileKey, origins) in knownOrigins {
      guard let profile = profileForKey(profileKey) else { continue }
      for key in origins { if let url = URL(string: key) { navigating(to: url, profile: profile) } }
    }
  }

  private func profileForKey(_ key: String) -> ProfileKind? {
    if key == "shared" { return .shared }
    if key.hasPrefix("isolated:") { return .isolated(id: String(key.dropFirst("isolated:".count))) }
    return nil
  }

  /// To the profile's own pool only (a private context's never gets one).
  private func pushPolicy(_ key: String, _ allowed: Bool?, profile: ProfileKind, force: Bool = false) {
    guard let spi, !profile.isIncognito else { return }
    let profileKey = Self.profileKey(profile)
    pushedByProfile[profileKey, default: [:]][key] = allowed
    knownOrigins[profileKey, default: []].insert(key)
    let pushedKey = profileKey + "|" + key
    guard force || pushed[pushedKey] != allowed, let manager = managers[profileKey] else { return }
    pushed[pushedKey] = allowed
    if let allowed {
      let origin = spi.origin(key)
      defer { spi.release(origin) }
      spi.didUpdatePolicy(manager, origin, allowed)
    } else {
      spi.withArray([spi.origin(key)]) { spi.didRemovePolicies(manager, $0) }
    }
  }

  /// The account's profiles closed (another account's open next, with its own settings): each pool forgets what was
  /// pushed, and the seeds start empty.
  func accountClosed() {
    guard let spi else { return }
    for (profileKey, origins) in knownOrigins {
      guard let manager = managers[profileKey], !origins.isEmpty else { continue }
      spi.withArray(origins.sorted().map { spi.origin($0) }) { spi.didRemovePolicies(manager, $0) }
    }
    pushed.removeAll()
    pushedByProfile.removeAll()
    knownOrigins.removeAll()
    poster.remove(registry.removeAll { _ in true })
  }

  /// The seed for a store's new web processes (its profile's pushed origins).
  fileprivate func seed(for profile: ProfileKind) -> NSDictionary {
    guard !profile.isIncognito else { return [:] }
    let origins = pushedByProfile[Self.profileKey(profile)] ?? [:]
    return NSDictionary(dictionary: origins.mapValues { NSNumber(value: $0) })
  }

  // MARK: Showing

  fileprivate func show(pageRef: UnsafeRawPointer?, notification: UnsafeRawPointer?, manager: UnsafeRawPointer?) {
    guard let spi, let notification, let manager else { return }
    let id = spi.getID(notification)
    let persistent = spi.getIsPersistent(notification)
    let originKey = spi.string(spi.originCopyToString(spi.getSecurityOrigin(notification))) ?? ""
    let title = spi.string(spi.copyTitle(notification)) ?? ""
    let body = spi.string(spi.copyBody(notification)) ?? ""
    let tag = spi.string(spi.copyTag(notification)) ?? ""
    let icon = spi.string(spi.copyIconURL(notification)).flatMap { $0.isEmpty ? nil : URL(string: $0) }
    let silent = spi.getAlert.map { $0(notification) == 2 } ?? false
    let page = persistent ? nil : engine?.livePages.first { $0.pageRef == pageRef }
    let profile: ProfileKind?
    if let page {
      profile = page.profile
    } else if persistent {
      let store = spi.copyDataStoreIdentifier.flatMap { spi.string($0(notification)) }.flatMap(UUID.init(uuidString:))
      profile = store.flatMap { engine?.profile(forStoreIdentifier: $0) }
    } else {
      profile = nil
    }
    let close = { spi.withArray([spi.uint64Create(id)]) { spi.didClose(manager, $0) } }
    guard let profile, let origin = URL(string: originKey) else { close(); return }
    // Muted: the page's own; a service worker's when every open page of its site in the profile is (none open: shown,
    // as on Chromium, whose filter sees only a page's calls).
    let muted: [WebKitBrowserHandle]
    if let page {
      muted = page.notificationsMuted ? [page] : []
    } else {
      let site = (engine?.livePages ?? []).filter { $0.profile == profile && $0.state.url.flatMap(Self.originString) == originKey }
      muted = !site.isEmpty && site.allSatisfy(\.notificationsMuted) ? site : []
    }
    if !muted.isEmpty {
      for page in muted { page.reportBlockedNotification() }
      close()
      return
    }
    guard SiteNotificationPolicy.mayShow(setting: setting(origin, profile), isPrivate: profile.isIncognito) else { close(); return }
    let note = WebKitSiteNotification(manager: manager, id: id, persistent: persistent, page: page)
    let key = tag.isEmpty ? nil : SiteNotificationRegistry<WebKitSiteNotification>.Key(profile: Self.profileKey(profile), origin: originKey, tag: tag)
    let (identifier, replaced) = registry.add(note, key: key)
    if let replaced { spi.withArray([spi.uint64Create(replaced.id)]) { spi.didClose(replaced.manager, $0) } }
    let content = SiteNotificationPoster.Content(identifier: identifier, title: title, site: origin.host ?? originKey, body: body,
                                                  icon: icon, silent: silent)
    poster.post(content, isCurrent: { [weak self] in self?.registry.payload(for: identifier) === note }) { [weak self] shown in
      guard let self else { return }
      if shown, self.registry.payload(for: identifier) !== note {
        // Closed (or replaced) while macOS was being asked: it doesn't stay up.
        if self.registry.payload(for: identifier) == nil { self.poster.remove([identifier]) }
      } else if shown {
        spi.didShow(manager, id)
      } else if self.registry.payload(for: identifier) === note {
        self.registry.remove(identifier)
        close()
      }
    }
  }

  fileprivate func cancelled(_ notification: UnsafeRawPointer?, manager: UnsafeRawPointer?) {
    guard let spi, let notification else { return }
    take(ids: [spi.getID(notification)], manager: manager)
  }

  /// WebKit forgot these (their page closed or went elsewhere): their banners go.
  fileprivate func cleared(_ array: UnsafeRawPointer?, manager: UnsafeRawPointer?) {
    guard let spi else { return }
    take(ids: spi.ids(in: array), manager: manager)
  }

  private func take(ids: [UInt64], manager: UnsafeRawPointer?) {
    let wanted = Set(ids)
    let identifiers = registry.removeAll { $0.manager == manager && wanted.contains($0.id) }
    poster.remove(identifiers)
  }

  /// A page closed: its notifications go (WebKit also clears them; this covers a WebKit that doesn't).
  func pageClosed(_ page: WebKitBrowserHandle) {
    let identifiers = registry.removeAll { !$0.persistent && ($0.page == nil || $0.page === page) }
    poster.remove(identifiers)
  }

  /// The person clicked a banner (`SiteNotificationPoster`): Dew comes forward, the page shows and hears `click`.
  func clicked(_ identifier: String) {
    AppActivation.activate()
    guard let spi, let note = registry.remove(identifier) else { return }
    if let page = note.page { page.notificationClicked() }
    spi.didClick(note.manager, note.id)
  }

  // MARK: Service workers

  /// `clients.openWindow(url)`: a new page in the store's profile, adopted as a tab.
  fileprivate func openWindow(_ url: URL, profile: ProfileKind) -> WKWebView? {
    guard let engine else { return nil }
    AppActivation.activate()
    return engine.openPageForServiceWorker(url, profile: profile)
  }

  /// The data store's private delegate (one per store): its profile's permission seed and `openWindow`.
  @MainActor
  final class StoreDelegate: NSObject {
    let profile: ProfileKind
    weak var owner: WebKitNotifications?
    init(profile: ProfileKind, owner: WebKitNotifications) { self.profile = profile; self.owner = owner }

    @objc func notificationPermissionsForWebsiteDataStore(_ store: WKWebsiteDataStore) -> NSDictionary {
      owner?.seed(for: profile) ?? [:]
    }

    @objc func websiteDataStore(_ store: WKWebsiteDataStore, openWindow url: URL, fromServiceWorkerOrigin origin: WKSecurityOrigin,
                                completionHandler: @escaping (WKWebView?) -> Void) {
      completionHandler(owner?.openWindow(url, profile: profile))
    }
  }
}

/// A notification on screen: enough to answer its page (or worker) through WebKit.
@MainActor
final class WebKitSiteNotification {
  let manager: UnsafeRawPointer
  let id: UInt64
  let persistent: Bool
  weak var page: WebKitBrowserHandle?
  init(manager: UnsafeRawPointer, id: UInt64, persistent: Bool, page: WebKitBrowserHandle?) {
    self.manager = manager; self.id = id; self.persistent = persistent; self.page = page
  }
}

/// A WebKit page's notification question on Dew's card (as a Chromium page's: "Always allow" / "Not now"). Answered
/// once; a card taken down unanswered (the page went) answers it dismissed.
@MainActor
final class WebKitNotificationPermissionRequest: PermissionRequest {
  let origin: URL?
  var kinds: Set<PermissionKind> { [.notifications] }
  var canAllowOnce: Bool { false }
  private var answer: ((PermissionDecision, Bool) -> Void)?

  init(origin: URL, answer: @escaping (PermissionDecision, Bool) -> Void) {
    self.origin = origin
    self.answer = answer
  }

  var isAnswered: Bool { answer == nil }

  func respond(_ decision: PermissionDecision, remember: Bool) {
    let answer = self.answer
    self.answer = nil
    answer?(decision, remember)
  }
}
