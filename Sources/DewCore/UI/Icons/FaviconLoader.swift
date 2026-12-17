import AppKit
import Network
import Observation

/// Shared favicon/image cache: one observable entry per URL, decoded off the main
/// thread at ≤ 96 px (`IconDecoding`) and kept on disk (`FaviconStore`, the profile's `Favicons` folder) so icons show
/// at launch, before their pages load and without the network. Rows prefer the engine-provided `liveState.faviconImage`,
/// which `store` keeps too.
///
/// In memory, the icons the sidebar's pages draw (`keptPages`) stay as long as their pages are there, the way a
/// browser keeps an open tab's icon on the tab; everything else (icons the engine stored for pages since gone or whose
/// favicon changed, archived workspaces' rows, workspace icons, Set Up's and the favorite picker's previews) shares 500
/// entries, the one looked up longest ago going first. Lazy Search and the command bar keep their own (`image(for:)`).
///
/// An entry loads from, in order: a `data:` URL's own bytes, a `file:` URL, the disk cache, the network. A network
/// failure that may pass is tried again (`FaviconFetch.Retry`), at last whenever the network changes; `failed` is set
/// meanwhile so views can show a fallback (`TabFaviconView`: Google's favicon service for the site).
///
/// Nothing of a private page goes through here to the network or the disk (`rowImage`): its row shows the engine's image
/// (fetched by Chromium in the page's own off-the-record profile, kept in memory) or an icon already on this Mac, and the
/// app doesn't `store` its engine icons.
@MainActor
@Observable
public final class FaviconLoader {
  @MainActor
  @Observable
  public final class Entry {
    public internal(set) var image: NSImage?
    /// No image: the last try failed. A failure that may pass is still being retried; a later success clears it.
    public internal(set) var failed = false
    /// What loads from the network may be written to the disk cache (`entry(for:persist:)`).
    @ObservationIgnored var persist = false
    /// Loads without the network (`offlineEntry(for:)`) until a caller asks for it with `entry(for:persist:)`.
    @ObservationIgnored var offline = false
    /// The image is in the disk cache (read from it, or written).
    @ObservationIgnored var onDisk = false
    /// A final miss is remembered on disk (`FaviconStore.saveMiss`), and a remembered one isn't asked for: a favorite's
    /// own `/favicon.ico`, which many sites answer with 404 or a page.
    @ObservationIgnored var remembersMiss = false
    @ObservationIgnored var loading = false
    @ObservationIgnored var attempts = 0
    /// Failed in a way that may pass: tried again when the network changes.
    @ObservationIgnored var awaitingNetwork = false
    @ObservationIgnored var retry: Task<Void, Never>?
    /// Bumped by `store`: a load that started before is stale.
    @ObservationIgnored var generation = 0
    /// The account data the entry was made for (`FaviconLoader.dataEpoch`): one from before `forgetAll()` writes
    /// nothing, wherever its load ends.
    @ObservationIgnored var dataEpoch = 0
    /// When it was last looked up (`FaviconLoader.useClock`): past the limit, the one looked up longest ago goes.
    @ObservationIgnored var used = 0
    init() {}
  }

  /// One try at an icon.
  enum Outcome: Sendable {
    case image(NSImage, fromDisk: Bool)
    case failed(FaviconFetch.Retry)
    /// Google's fallback service answered 404 (its "unknown site" globe): no icon, final (`.failed(.never)` otherwise).
    /// Apart from other final failures (a canceled request, a 200 that isn't an image) only for `image(for:)`'s
    /// `googleMisses`.
    case unknownToGoogle
    /// A final miss remembered on disk (`Entry.remembersMiss`): no icon, final, nothing asked.
    case rememberedMiss
    /// The server answered with no icon (404, a page, not an image): final. Only for a fetch that `remembersMiss`
    /// (`.failed(.never)` otherwise), which remembers it; a connection that failed (a certificate a captive Wi-Fi page
    /// answers with, a bad response) is `.failed` and isn't remembered.
    case answeredWithoutIcon
  }

  @ObservationIgnored private var entries: [URL: Entry] = [:]
  /// Entries kept besides the kept pages' (`keptPages`).
  @ObservationIgnored let limit = 500
  /// Counts lookups (`Entry.used`).
  @ObservationIgnored private var useClock = 0
  /// Past this many entries, `trim` runs: `limit` plus the kept pages' entries the last one found.
  @ObservationIgnored private var trimAt = 500
  @ObservationIgnored private var trimQueued = false
  /// Runs a trim on a later main-thread turn (tests run it themselves): not inside the lookup that went past the limit,
  /// often a row's, inside its observation, which would then track every page the trim reads, and mid-frame.
  @ObservationIgnored var scheduleTrim: (@escaping @MainActor @Sendable () -> Void) -> Void = { work in
    DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
  }
  /// The pages whose rows' icons are never let go of while they're here: every workspace's pages and the favorites
  /// (the app hands it its library's; an account switch, its next library's). Read only when the cache is past its
  /// limit, so pages closed, moved or archived since, and favicons changed, count as they are then.
  @ObservationIgnored public var keptPages: @MainActor () -> [BrowserTab] = { [] }
  @ObservationIgnored private let session: URLSession
  @ObservationIgnored public private(set) var diskCache: FaviconStore?
  @ObservationIgnored var retryDelays = FaviconFetch.retryDelays
  /// Tries that came back, kept or not (tests: a load's end, even one that goes nowhere).
  @ObservationIgnored private(set) var loadsFinished = 0
  /// Misses kept on disk (`rememberMiss`; tests: decided when a load finishes, before the write lands).
  @ObservationIgnored private(set) var missesRemembered = 0
  @ObservationIgnored private var pathMonitor: NWPathMonitor?
  @ObservationIgnored private var lastNetworkPath: (online: Bool, interfaces: [String])?
  @ObservationIgnored private var networkRetry: Task<Void, Never>?
  @ObservationIgnored private var pruneTask: Task<Void, Never>?
  /// Bumped by `forgetAll()` (an account switch): what was asked for the last account's data writes nothing.
  @ObservationIgnored private var dataEpoch = 0
  /// Google-fallback URLs `image(for:)` got Google's "unknown site" 404 for: final, not asked again (`forgetAll` clears
  /// them). A miss while offline isn't kept, so it's tried again.
  @ObservationIgnored private var googleMisses: Set<URL> = []
  /// `image(for:)`'s network (tests swap it).
  @ObservationIgnored var otherCachesSession = URLSession.shared

  public nonisolated static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.urlCache = nil   // the decoded icons are the cache (memory + `FaviconStore`); raw responses (some several MB) aren't kept
    return URLSession(configuration: config)
  }

  public nonisolated init(session: URLSession = FaviconLoader.makeSession()) {
    self.session = session
  }

  /// The instance the environment hands out by default.
  public nonisolated static let shared = FaviconLoader()

  /// Another account's data opens in this process: no icon of the last one's is kept (memory or folder).
  public func forgetAll() {
    dataEpoch += 1
    for entry in entries.values { entry.retry?.cancel() }
    entries = [:]
    trimAt = limit
    googleMisses = []
    diskCache = nil
    pruneTask?.cancel()
    pruneTask = nil
    networkRetry?.cancel()
    networkRetry = nil
  }

  /// Keeps icons in `directory` (the profile's `Favicons` folder) and prunes it in the background after launch settles.
  public func useDiskCache(at directory: URL) {
    let store = FaviconStore(directory: directory)
    diskCache = store
    pruneTask?.cancel()
    pruneTask = Task.detached(priority: .background) {
      // Wait 4 min so disk enumeration/pruning never lands inside initial browsing or settled-idle windows.
      try? await Task.sleep(for: .seconds(240))
      guard !Task.isCancelled else { return }
      store.prune()
    }
  }

  /// The addresses with an entry (tests).
  var entryURLs: Set<URL> { Set(entries.keys) }

  /// Diagnostics (counts and sizes only): cached entries, entries with an image, and the pixels of those images'
  /// largest representations.
  public var memorySummary: (entries: Int, images: Int, pixels: Int) {
    let images = entries.values.compactMap(\.image)
    let pixels = images.reduce(0) { sum, image in
      sum + (image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0)
    }
    return (entries.count, images.count, pixels)
  }

  /// The observable entry for `url`, starting its load the first time. `persist`: what loads from the network may be
  /// written to the disk cache. Callers that can't tell whether the icon belongs to a private workspace leave it false;
  /// any caller asking with true allows it.
  public func entry(for url: URL, persist: Bool = false) -> Entry { entry(for: url, persist: persist, remembersMiss: false) }

  /// `entry(for:persist:)`; `remembersMiss`: its final miss is kept on disk (`Entry.remembersMiss`).
  func entry(for url: URL, persist: Bool, remembersMiss: Bool) -> Entry {
    if let e = entries[url] {
      touch(e)
      if remembersMiss { e.remembersMiss = true }
      if persist && !e.persist {
        e.persist = true
        if let image = e.image, !e.onDisk { save(image, for: url, entry: e) }
      }
      if e.offline {
        // Asked for offline first (a private page's icon, or a live loading page): this caller may use the network.
        // Clear any offline-miss failure state so callers don't fall back to Google S2 while the online fetch runs.
        e.offline = false
        if e.image == nil {
          e.failed = false
          e.attempts = 0
          if !e.loading { load(url, into: e) }
        }
      }
      return e
    }
    let e = insert(url)
    e.persist = persist
    e.remembersMiss = remembersMiss
    load(url, into: e)
    return e
  }

  /// The entry for `url` without the network, for a private page's icon (the site may see its own
  /// icon fetched by the page's off-the-record profile, but the app never fetches it over its own network stack): this
  /// cache's image, a `data:` URL's, a file's or the disk cache's; else it stays empty, never retried. Nothing is
  /// written. A later `entry(for:persist:)` for the same URL (a normal page's) loads it as usual.
  public func offlineEntry(for url: URL) -> Entry {
    if let e = entries[url] {
      touch(e)
      return e
    }
    let e = insert(url)
    e.offline = true
    load(url, into: e)
    return e
  }

  /// A page row's icon (`TabFaviconView`): the engine's (`liveState.faviconImage`), else its favicon URL's (a `data:`
  /// URL, the disk cache, the network: shown at launch before the page loads), else
  /// Google's S2 service for the site, for a page without a favicon URL or one whose icon failed. A private page
  /// (`isPrivate`) asks no server: the engine's image or an icon already on this Mac (`offlineEntry`), else none (the
  /// row's fallback); its site isn't sent to Google, and nothing of it is written.
  /// When `preferOffline` is true (a live browser is actively loading and Chromium is about to deliver the real icon),
  /// only memory/disk cache entries are consulted so the app never fires speculative `URLSession` requests to Google S2
  /// or `faviconURL` racing Chromium's own fetch.
  public func rowImage(engineImage: NSImage?, faviconURL: URL?, pageURL: URL?, isPrivate: Bool,
                       preferOffline: Bool = false) -> NSImage? {
    rowIcon(engineImage: engineImage, faviconURL: faviconURL, pageURL: pageURL, isPrivate: isPrivate,
            preferOffline: preferOffline).image
  }

  /// A page row's icon as `rowImage` finds it, or why there's none yet.
  public enum RowIcon: Equatable {
    case image(NSImage)
    /// Still looking (the disk cache, the network): the row keeps a quiet placeholder, not the Dew mark, so a site's
    /// row doesn't flash it at every launch.
    case loading
    /// Settled with no icon: one of Dew's pages, a page that isn't http(s), a private page with none on this Mac, or
    /// every source failed (a failure that may pass is still retried, and its image replaces this). The row shows the
    /// Dew mark.
    case none

    public var image: NSImage? { if case .image(let image) = self { image } else { nil } }
  }

  /// `rowImage`, telling "still loading" apart from "no icon".
  ///
  /// `favorite`: the icon is a favorite's. Before its page has given an icon (one Set Up added is never
  /// loaded) it asks, in order: the site's own `/favicon.ico` (where Chromium looks for a page that names none), counted
  /// only when it's big enough for the tile (`favoriteIconCounts`), its miss remembered on disk for a week; the icon Set
  /// Up's preview shows for a well-known site (`bundledIcon`); Google's service; and last a site icon too small to count.
  /// Google's service has only its own "G" for Google's apps (Gmail, Calendar), which the favorite would otherwise show.
  /// Every place showing a favorite (its tile, the top bar, a drag's preview) shows the same icon.
  public func rowIcon(engineImage: NSImage?, faviconURL: URL?, pageURL: URL?, isPrivate: Bool,
                      preferOffline: Bool = false, favorite: Bool = false) -> RowIcon {
    func state(_ entry: Entry) -> RowIcon {
      if let image = entry.image { return .image(image) }
      return entry.failed ? .none : .loading
    }
    if let engineImage { return .image(engineImage) }
    if isPrivate { return faviconURL.map { state(offlineEntry(for: $0)) } ?? .none }
    if preferOffline {
      if let faviconURL, let image = offlineEntry(for: faviconURL).image { return .image(image) }
      if let pageURL, Self.supportsPublicSiteFavicon(pageURL), let site = Self.faviconURL(forSite: pageURL) {
        if favorite {
          if let ownURL = Self.ownFaviconURL(forSite: pageURL) {
            let own = offlineEntry(for: ownURL)
            if own.image == nil, !own.failed { return .loading }   // still read from the disk: not Set Up's icon first
            if let image = own.image, Self.favoriteIconCounts(image) { return .image(image) }
          }
          if let image = bundledIcon(pageURL) { return .image(image) }
        }
        if let image = offlineEntry(for: site).image { return .image(image) }
      }
      return .loading
    }
    if let faviconURL {
      let own = state(entry(for: faviconURL, persist: true))
      guard own == .none else { return own }
    }
    guard let pageURL, Self.supportsPublicSiteFavicon(pageURL), let site = Self.faviconURL(forSite: pageURL) else { return .none }
    guard favorite, let ownURL = Self.ownFaviconURL(forSite: pageURL) else { return state(entry(for: site, persist: true)) }
    let own = entry(for: ownURL, persist: true, remembersMiss: true)
    if own.image == nil, !own.failed { return .loading }
    if let image = own.image, Self.favoriteIconCounts(image) { return .image(image) }
    if let image = bundledIcon(pageURL) { return .image(image) }
    let google = state(entry(for: site, persist: true))
    if google == .none, let small = own.image { return .image(small) }
    return google
  }

  /// The icon Set Up's preview shows for a well-known site's address (`SetupPreviewSpec.bundledFavicon`, the app's
  /// `signin-fav-<name>` assets), nil for any other. Tests swap it.
  @ObservationIgnored public var bundledIcon: @MainActor (URL) -> NSImage? = { url in
    SetupPreviewSpec.bundledFavicon(for: url).flatMap { NSImage(named: "signin-fav-\($0)") }
  }

  /// A site's own icon where browsers look when a page names none: `/favicon.ico` at its origin.
  nonisolated static func ownFaviconURL(forSite site: URL) -> URL? {
    guard var components = URLComponents(url: site, resolvingAgainstBaseURL: false) else { return nil }
    components.path = "/favicon.ico"
    components.query = nil
    components.fragment = nil
    components.user = nil
    components.password = nil
    return components.url
  }

  /// The favorite tile's icon, in points (`Favorites`): a favorite's own icon is judged at it wherever it's drawn.
  public nonisolated static let favoriteTileIconSize: CGFloat = 18

  /// A site's own icon counts for a favorite when it has at least ¾ of the pixels its tile's icon has on a Retina
  /// screen: for the 18 pt icon (36 px) a 32 px one counts, a 16 px one (scaled up more than 2×, blurry) doesn't.
  nonisolated static func favoriteIconCounts(_ image: NSImage) -> Bool {
    let pixels = image.representations.map { min($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
    return CGFloat(pixels) >= (favoriteTileIconSize * 2 * 0.75).rounded(.up)
  }

  /// True for public http(s) hosts that Google's S2 favicon service can resolve (skips loopback/local-only hosts and the
  /// local names Lazy Search opens as addresses: `String.isLocalName`).
  private nonisolated static func supportsPublicSiteFavicon(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = url.host()?.lowercased(), !host.isEmpty else { return false }
    if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0" {
      return false
    }
    return !host.isLocalName
  }

  /// The engine's favicon for a page that isn't private, the image of `url` as Chromium fetched it (with the page's
  /// cookies): replaces the entry's image and the disk cache's, so the next launch shows it before the page loads.
  /// `data:` URLs are left out: they carry their image, and Slack's changes with every unread count.
  public func store(_ image: NSImage, for url: URL) {
    guard FaviconStore.isStorable(url) else { return }
    let e = entries[url] ?? insert(url)
    touch(e)
    e.generation += 1
    e.retry?.cancel()
    e.retry = nil
    e.loading = false
    e.awaitingNetwork = false
    e.attempts = 0
    e.image = image
    e.failed = false
    e.persist = true
    save(image, for: url, entry: e)
  }

  /// An icon for another cache (`CommandImageCache`, which keeps its own copy): this cache's image if it has one, else
  /// one try of its own that stays out of this cache and off the disk: a `data:` URL, a file, the disk cache, then the
  /// network through `URLSession.shared` (whose HTTP cache the command bar's icons always used). Never for a private
  /// page's icon: `cachedImage(for:)`.
  /// Google's fallback service's "unknown site" 404 is final here too (`googleMisses`): the command bar's cache asks again
  /// a minute after a miss, and that's no request.
  public func image(for url: URL) async -> NSImage? {
    if let image = entries[url]?.image { return image }
    if googleMisses.contains(url) { return nil }
    let store = diskCache, session = otherCachesSession, epoch = dataEpoch
    let outcome = await Task.detached(priority: .userInitiated) { await Self.fetch(url, store: store, session: session) }.value
    switch outcome {
    case .image(let image, _):
      return image
    case .unknownToGoogle:
      // Not into the next account's list when `forgetAll` ran meanwhile.
      guard epoch == dataEpoch else { return nil }
      if googleMisses.count >= limit { googleMisses = [] }
      googleMisses.insert(url)
      return nil
    case .failed, .rememberedMiss, .answeredWithoutIcon:
      return nil
    }
  }

  /// `image(for:)` without the network (Lazy Search in private browsing): this cache's image, a `data:` URL's, a file's
  /// or the disk cache's; nil when the icon isn't on this Mac.
  public func cachedImage(for url: URL) async -> NSImage? {
    if let image = entries[url]?.image { return image }
    let store = diskCache
    return await Task.detached(priority: .userInitiated) { () -> NSImage? in
      switch url.scheme?.lowercased() {
      case "data": return FaviconFetch.payload(ofDataURL: url).flatMap { IconDecoding.image(from: $0) }
      case "file": return (try? Data(contentsOf: url)).flatMap { IconDecoding.image(from: $0) }
      case "http", "https": return store?.load(url)?.image
      default: return nil
      }
    }.value
  }

  /// The icon at `url` is a private page's among `pages` (open, archived and closed ones: wherever a private page can be
  /// listed), its favicon or its site's from Google's service (both forms: `faviconURL(forSite:)`, `FaviconURL.forPage`).
  /// Such an icon is only looked up on this Mac (`offlineImage`), never fetched.
  public static func isPrivateIcon(_ url: URL, among pages: [BrowserTab], isPrivate: (BrowserTab) -> Bool) -> Bool {
    pages.contains { page in
      guard isPrivate(page) else { return false }
      if page.faviconURL == url { return true }
      guard let site = page.url else { return false }
      return faviconURL(forSite: site) == url || FaviconURL.forPage(site) == url
    }
  }

  /// An icon without the network: the engine's image of a page with that favicon in memory (a private page's is kept
  /// nowhere else), else this cache's, a `data:` URL's, a file's or the disk cache's (`cachedImage`).
  public func offlineImage(for url: URL, among pages: [BrowserTab]) async -> NSImage? {
    if let image = pages.lazy.compactMap({ $0.faviconURL == url ? $0.liveState.faviconImage : nil }).first { return image }
    return await cachedImage(for: url)
  }

  /// Google's S2 favicon service URL for a site.
  public nonisolated static func faviconURL(forSite site: URL, size: Int = 64) -> URL? {
    guard let host = site.host() else { return nil }
    return URL(string: "https://www.google.com/s2/favicons?sz=\(size)&domain=\(host)")
  }

  // MARK: Loading

  /// A new entry for `url`; past `trimAt`, a trim on a later turn (`scheduleTrim`): until then the cache holds a few more.
  private func insert(_ url: URL) -> Entry {
    let e = Entry()
    e.dataEpoch = dataEpoch
    entries[url] = e
    touch(e)
    if entries.count > trimAt, !trimQueued {
      trimQueued = true
      scheduleTrim { [weak self] in
        guard let self else { return }
        trimQueued = false
        if entries.count > trimAt { trim() }
      }
    }
    return e
  }

  private func touch(_ e: Entry) {
    useClock += 1
    e.used = useClock
  }

  /// Lets go of the entries looked up longest ago, down to 90% of `limit` (so the kept pages are read once every 50 new
  /// icons or more, not at each), never one a kept page's row looks up (`keptPages`, `rowIconURLs`).
  private func trim() {
    let kept = Set(keptPages().flatMap(Self.rowIconURLs(of:)))
    let others = entries.filter { !kept.contains($0.key) }.sorted { $0.value.used < $1.value.used }
    let stay = limit * 9 / 10
    for (url, e) in others.dropLast(stay) {
      e.retry?.cancel()
      entries[url] = nil
    }
    trimAt = entries.count - min(others.count, stay) + limit
  }

  /// Every icon `rowIcon` may look up for `page`'s row: its favicon's, Google's service's for its site, and a
  /// favorite's site's own `/favicon.ico`. One it never asks for isn't in the cache, so naming it costs nothing.
  static func rowIconURLs(of page: BrowserTab) -> [URL] {
    var urls: [URL] = []
    if let faviconURL = page.faviconURL { urls.append(faviconURL) }
    if let site = page.url, supportsPublicSiteFavicon(site) {
      if let google = faviconURL(forSite: site) { urls.append(google) }
      if page.isFavorite, let own = ownFaviconURL(forSite: site) { urls.append(own) }
    }
    return urls
  }

  func load(_ url: URL, into e: Entry) {
    guard !e.loading else { return }
    e.loading = true
    e.attempts += 1
    e.retry?.cancel()
    e.retry = nil
    let offline = e.offline
    let store = diskCache, session = offline ? nil : self.session, generation = e.generation, remembersMiss = e.remembersMiss
    Task.detached(priority: .userInitiated) { [weak self] in
      let outcome = await Self.fetch(url, store: store, session: session, remembersMiss: remembersMiss)
      await self?.finish(outcome, url: url, entry: e, generation: generation, offline: offline)
    }
  }

  private func finish(_ outcome: Outcome, url: URL, entry e: Entry, generation: Int, offline: Bool = false) {
    loadsFinished += 1
    guard e.generation == generation else { return }   // the engine's image arrived meanwhile (memory and disk)
    // Started for another account's data (an account switch since): its icon goes nowhere, not into this data's folder.
    guard e.dataEpoch == dataEpoch else { return }
    e.loading = false
    if case .failed = outcome, offline, !e.offline {
      // An offline try that missed, asked for meanwhile by a caller that may use the network.
      e.attempts = 0
      return load(url, into: e)
    }
    switch outcome {
    case .image(let image, let fromDisk):
      e.image = image
      e.failed = false
      e.onDisk = fromDisk
      e.attempts = 0
      e.awaitingNetwork = false
      if !fromDisk && e.persist { save(image, for: url, entry: e) }
    case .failed, .unknownToGoogle, .rememberedMiss, .answeredWithoutIcon:
      let retry: FaviconFetch.Retry = if case .failed(let retry) = outcome { retry } else { .never }
      if e.image == nil { e.failed = true }
      if case .answeredWithoutIcon = outcome, e.remembersMiss { rememberMiss(url, entry: e) }
      guard retry != .never else {
        e.awaitingNetwork = false
        return
      }
      e.awaitingNetwork = true
      watchNetwork()
      let tries = retry == .brief ? min(FaviconFetch.briefRetries, retryDelays.count) : retryDelays.count
      guard e.attempts <= tries else { return }   // next: when the network changes
      let delay = retryDelays[e.attempts - 1]
      e.retry = Task { [weak self, weak e] in
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, let self, let e, self.entries[url] === e else { return }
        self.load(url, into: e)
      }
    }
  }

  /// Written from the main actor, after the generation check: a slower load can't replace the engine's icon on disk.
  private func save(_ image: NSImage, for url: URL, entry e: Entry) {
    guard e.dataEpoch == dataEpoch, let store = diskCache, FaviconStore.isStorable(url) else { return }
    e.onDisk = true
    Task.detached(priority: .utility) { store.save(image, for: url) }
  }

  /// A final miss of an entry that `remembersMiss`, kept on disk: written from the main actor for this account's data.
  private func rememberMiss(_ url: URL, entry e: Entry) {
    guard e.dataEpoch == dataEpoch, let store = diskCache else { return }
    missesRemembered += 1
    Task.detached(priority: .utility) { store.saveMiss(for: url) }
  }

  /// One try at `url`: a `data:` URL's bytes, a file, the disk cache (`store`), then the network (none without a
  /// `session`). `remembersMiss`: a miss the disk cache remembers (`FaviconStore.knownMissing`) asks nothing, and the
  /// server's answer with no icon is `.answeredWithoutIcon`. Writes nothing.
  nonisolated static func fetch(_ url: URL, store: FaviconStore?, session: URLSession?, remembersMiss: Bool = false) async -> Outcome {
    switch url.scheme?.lowercased() {
    case "data":
      let image = FaviconFetch.payload(ofDataURL: url).flatMap { IconDecoding.image(from: $0) }
      return image.map { .image($0, fromDisk: false) } ?? .failed(.never)
    case "file":
      let image = (try? Data(contentsOf: url)).flatMap { IconDecoding.image(from: $0) }
      return image.map { .image($0, fromDisk: false) } ?? .failed(.never)
    case "http", "https":
      break
    default:
      return .failed(.never)
    }
    if let (image, _) = store?.load(url) { return .image(image, fromDisk: true) }
    if remembersMiss, store?.knownMissing(url) == true { return .rememberedMiss }
    guard let session else { return .failed(.never) }
    do {
      let (data, response) = try await session.data(from: url)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 200
      // Google's service answers a site it has no icon for with 404 and a globe: that's no icon, for good, and the row
      // shows the Dew mark. Any other image counts, whatever the status (a site's own icon served with an odd one).
      if status == 404, FaviconFetch.isGoogleFallback(url) { return .unknownToGoogle }
      // Decoded once here, off the main thread, at ≤ 96 px (IconDecoding): sites serve icons up to thousands of pixels.
      guard let image = IconDecoding.image(from: data) else {
        let retry = FaviconFetch.retry(afterStatus: status)
        return remembersMiss && retry == .never ? .answeredWithoutIcon : .failed(retry)
      }
      return .image(image, fromDisk: false)
    } catch {
      return .failed(FaviconFetch.retry(after: error))
    }
  }

  // MARK: Network changes

  /// Started at the first failure that may pass: when the Mac comes online, or its interfaces change while online
  /// (another network, a VPN), those icons are tried again. The monitor's first update, the network as it is, and
  /// updates of other details (cost, constraints) are no change.
  private func watchNetwork() {
    guard pathMonitor == nil else { return }
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied, interfaces = path.availableInterfaces.map(\.name).sorted()
      Task { @MainActor in self?.networkPathUpdated(online: online, interfaces: interfaces) }
    }
    monitor.start(queue: DispatchQueue(label: "com.dewbrowser.macos.favicons.network", qos: .utility))
    pathMonitor = monitor
  }

  private func networkPathUpdated(online: Bool, interfaces: [String]) {
    let previous = lastNetworkPath
    lastNetworkPath = (online, interfaces)
    guard online, let previous, !previous.online || previous.interfaces != interfaces else { return }
    // A reconnect comes as a burst of updates: one retry, a second after the last.
    networkRetry?.cancel()
    networkRetry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else { return }
      self?.networkDidChange()
    }
  }

  func networkDidChange() {
    for (url, e) in entries where e.awaitingNetwork && !e.loading {
      e.attempts = 0
      load(url, into: e)
    }
  }
}
