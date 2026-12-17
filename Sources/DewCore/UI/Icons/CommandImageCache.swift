import AppKit
import Observation

/// Remote image cache for favicons / extension icons (loads through `CommandContext.image(for:)`, then URLSession).
///
/// Each URL has its own observable entry, so a finished load only invalidates the views showing that URL. Accent
/// colors (Magic color scheme) are extracted off the main actor; views only read cached values. URLs requested with
/// `wantsAccent` get their accent extracted before the image is published, so a row never shows its favicon without
/// its accent.
@MainActor
public final class CommandImageCache {
  @MainActor
  @Observable
  final class Entry {
    fileprivate(set) var image: NSImage?
    /// `nil` = not extracted yet; `.some(nil)` = the image has no accent.
    fileprivate(set) var accent: ThemeAccentColor??
    /// A load ended with no image (a later image replaces it; a retry after `failureRetryInterval` doesn't clear it).
    fileprivate(set) var foundNothing = false
    @ObservationIgnored fileprivate var loading = false
    /// When the last load found nothing: no new try until `failureRetryInterval` has passed (a draw after that tries
    /// again; it was never retried, so icons missed while offline stayed fallbacks until relaunch).
    @ObservationIgnored fileprivate var failedAt: Date?
    @ObservationIgnored fileprivate var wantsAccent = false
    @ObservationIgnored fileprivate var extracting = false
    /// An offline lookup ran (and found nothing): not repeated at every redraw; an online request still loads.
    @ObservationIgnored fileprivate var triedOffline = false
    /// `isOfflineOnly`'s answer for this URL, asked once (nil: not asked yet).
    @ObservationIgnored fileprivate var offlineOnly: Bool?
  }

  private var entries: [URL: Entry] = [:]
  public var loader: ((URL) async -> NSImage?)?
  /// Offline lookups (`image(for:offline:)`): the icons already on this Mac, never the network.
  public var offlineLoader: ((URL) async -> NSImage?)?
  /// Allow direct network loads (favicons from Google's s2 service); disabled for snapshots/tests.
  public var allowsNetwork = true
  /// How long a URL whose load found nothing is left alone before a draw asks for it again.
  var failureRetryInterval: TimeInterval = 60
  var now: () -> Date = Date.init
  /// The app's privacy decision for a URL (a private page's icon, its favicon or its site's from Google:
  /// `FaviconLoader.isPrivateIcon`): true, it is only looked up on this Mac (`offlineLoader`), whatever view asks and
  /// whether or not it asked `offline`; never through `loader` or the fallback session.
  public var isOfflineOnly: ((URL) -> Bool)?

  public init(loader: ((URL) async -> NSImage?)? = nil) { self.loader = loader }

  private func entry(_ url: URL) -> Entry {
    if let entry = entries[url] { return entry }
    let entry = Entry()
    entries[url] = entry
    return entry
  }

  /// The loaded image (starts loading it otherwise). `wantsAccent`: also extract its accent (Magic highlight color)
  /// as soon as it is available. `offline` (Lazy Search in private browsing, `\.commandImagesOffline`): only an image
  /// already loaded or on this Mac (`offlineLoader`), so nothing typed or listed there reaches a server.
  public func image(for url: URL, wantsAccent: Bool = false, offline: Bool = false) -> NSImage? {
    let entry = entry(url)
    if wantsAccent && !entry.wantsAccent {
      entry.wantsAccent = true
      if let image = entry.image, entry.accent == nil { extractAccent(of: image, into: entry) }
    }
    if let image = entry.image { return image }
    if offline { loadOffline(url, into: entry) } else { load(url, into: entry) }
    return nil
  }

  /// Whether `url`'s icon was looked for and not found (not: still loading, or not asked for yet): a page's icon then
  /// shows the Dew mark (`IconGlyph`, `DewMark.symbol`).
  public func foundNothing(for url: URL) -> Bool { entries[url]?.foundNothing == true }

  public func store(_ image: NSImage, for url: URL) {
    let entry = entry(url)
    entry.image = image
    entry.accent = nil
    if entry.wantsAccent { extractAccent(of: image, into: entry) }
  }

  /// Accent key color of a loaded image, used by the Magic color scheme. `nil`
  /// until the image is loaded and its accent extracted (off the main actor). `offline`: as in `image(for:offline:)`.
  public func accentColor(for url: URL, offline: Bool = false) -> ThemeAccentColor? {
    let entry = entry(url)
    if !entry.wantsAccent { entry.wantsAccent = true }
    guard let image = entry.image else {
      if offline { loadOffline(url, into: entry) } else { load(url, into: entry) }
      return nil
    }
    if let accent = entry.accent { return accent }
    extractAccent(of: image, into: entry)
    return nil
  }

  /// `KeyColorExtraction` (CIKMeans) off the main actor.
  nonisolated static func accent(of image: CGImage) async -> RGBA? {
    await Task.detached(priority: .userInitiated) { KeyColorExtraction.colors(of: image, precision: .low).accent }.value
  }

  private func extractAccent(of image: NSImage, into entry: Entry) {
    guard !entry.extracting else { return }
    guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
      entry.accent = .some(nil)
      return
    }
    entry.extracting = true
    Task { @MainActor [weak self] in
      let accent = await Self.accent(of: cgImage)
      entry.extracting = false
      guard entry.image === image else {
        // `store` replaced the image meanwhile: extract the new one.
        if let current = entry.image, entry.accent == nil { self?.extractAccent(of: current, into: entry) }
        return
      }
      entry.accent = .some(accent.map(makeThemeAccentColor))
    }
  }

  /// Direct loads when `loader` found nothing (tests swap it).
  var fallbackSession = URLSession(configuration: .ephemeral)

  /// Whether a load may start: none running, and no failure within `failureRetryInterval` (an older one is let go).
  private func mayLoad(_ entry: Entry) -> Bool {
    guard !entry.loading else { return false }
    if let failedAt = entry.failedAt {
      guard now().timeIntervalSince(failedAt) >= failureRetryInterval else { return false }
      entry.failedAt = nil
    }
    return true
  }

  private func load(_ url: URL, into entry: Entry) {
    guard mayLoad(entry) else { return }
    if entry.offlineOnly == nil { entry.offlineOnly = isOfflineOnly?(url) == true }
    if entry.offlineOnly == true { return loadOffline(url, into: entry) }
    entry.loading = true
    Task { @MainActor [weak self] in
      var image = url.isFileURL ? NSImage(contentsOf: url) : nil
      if image == nil { image = await self?.loader?(url) }
      // (Asked again: the URL may have become a private page's icon while the loader looked.) Not Google's fallback
      // service: the loader asked it, and its "unknown site" 404 is no icon (`FaviconFetch.isGoogleFallback`).
      if image == nil, self?.allowsNetwork == true, self?.isOfflineOnly?(url) != true, url.scheme == "https" || url.scheme == "http",
         !FaviconFetch.isGoogleFallback(url) {
        // Ephemeral: the loader (shared HTTP cache) already failed for this URL, and it may be a private page's icon.
        if let session = self?.fallbackSession, let (data, response) = try? await session.data(from: url),
           (response as? HTTPURLResponse)?.statusCode == 200 {
          image = NSImage(data: data)
        }
      }
      entry.loading = false
      guard let image else {
        entry.failedAt = self?.now() ?? Date()
        entry.foundNothing = true
        return
      }
      await Self.publish(image, into: entry)
    }
  }

  /// One lookup on this Mac: a file, else `offlineLoader` (the favicon cache's memory and disk). Nothing is marked failed,
  /// so the same icon still loads where the network is allowed.
  private func loadOffline(_ url: URL, into entry: Entry) {
    guard !entry.triedOffline, mayLoad(entry) else { return }
    entry.triedOffline = true
    entry.loading = true
    Task { @MainActor [weak self] in
      var image = url.isFileURL ? NSImage(contentsOf: url) : nil
      if image == nil { image = await self?.offlineLoader?(url) }
      entry.loading = false
      guard let image else {
        entry.foundNothing = true
        return
      }
      await Self.publish(image, into: entry)
    }
  }

  /// Publishes a loaded image together with its accent when a highlight color needs it.
  private static func publish(_ image: NSImage, into entry: Entry) async {
    if entry.wantsAccent, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      let accent = await Self.accent(of: cgImage)
      if entry.image == nil { entry.accent = .some(accent.map(makeThemeAccentColor)) }
    }
    if entry.image == nil { entry.image = image }
  }
}
