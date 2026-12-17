import AppKit
import DewCore
import Observation
import QuartzCore

// A page row's fields as the sidebar list's feed takes them (`SidebarRowFeed`, TabListTable.swift), and the rows'
// render counters (`UISidebarRowUpdateTests`), for the page rows (TabRow) and the shared list.

/// What a page's row shows of the fields its loads change: its title, address, favicon and whether it's loaded.
/// Read from the page when the list gives the row its cell, and then once per display frame at
/// most, as the page changes (`SidebarRowFeed`): a page sending its address, title, favicon and load start in four run
/// loop turns of one frame draws its row once, with what it sent last. Each field is set only when it changed, so only
/// what reads it draws again. A row not in the list's tables isn't read at all until it's shown again.
/// `DEW_ROW_UPDATES_EACH=1` (or an earlier switch of the lane): none, the rows read their pages as before.
@MainActor @Observable
final class RowShownFields {
  /// The page's fields, as read at once (`init(_:)` under the feed's observation).
  struct Values: Equatable {
    var title: String
    var fullTitle: String
    var overriddenTitle: String?
    var url: URL?
    var isNativePage: Bool
    var isNewPage: Bool
    var isBlank: Bool
    var faviconURL: URL?
    var faviconImage: NSImage?
    var notLoaded: Bool
    var isLiveLoading: Bool
    var isPrivate: Bool

    @MainActor init(_ tab: BrowserTab) {
      title = tab.drawnRowTitle
      fullTitle = tab.title ?? tab.urlString
      overriddenTitle = tab.overriddenTitle
      url = tab.url
      isNativePage = tab.isNativePage
      isNewPage = tab.isNewPage
      isBlank = tab.urlString == "about:blank"
      faviconURL = tab.faviconURL
      faviconImage = tab.liveState.faviconImage
      // The stored flags (`TabLiveState.updateLoadDisplay`), not `loadState`/`loadPhase`: keeps the offline-only
      // favicon guard through the navigation's first full load while ignoring later subframe loads.
      notLoaded = tab.liveState.isNotLoaded
      isLiveLoading = tab.liveState.hasBrowser && tab.liveState.isInitialLoadActive
      isPrivate = tab.isPrivatePage
    }

    /// The fields that differ from `other`'s (tests).
    func differences(from other: Values) -> [String] {
      var out: [String] = []
      if title != other.title { out.append("title") }
      if fullTitle != other.fullTitle { out.append("full title") }
      if overriddenTitle != other.overriddenTitle { out.append("own name") }
      if url != other.url { out.append("address") }
      if isNativePage != other.isNativePage || isNewPage != other.isNewPage || isBlank != other.isBlank { out.append("kind") }
      if faviconURL != other.faviconURL { out.append("favicon address") }
      if faviconImage !== other.faviconImage { out.append("favicon") }
      if notLoaded != other.notLoaded { out.append("loaded") }
      if isPrivate != other.isPrivate { out.append("private") }
      return out
    }
  }

  @ObservationIgnored let tabID: UUID
  @ObservationIgnored private(set) weak var tab: BrowserTab?
  /// The values last taken.
  @ObservationIgnored private(set) var taken: Values

  private(set) var title: String
  private(set) var fullTitle: String
  private(set) var overriddenTitle: String?
  private(set) var url: URL?
  private(set) var isNativePage: Bool
  private(set) var isNewPage: Bool
  private(set) var isBlank: Bool
  private(set) var faviconURL: URL?
  private(set) var faviconImage: NSImage?
  private(set) var notLoaded: Bool
  private(set) var isLiveLoading: Bool
  private(set) var isPrivate: Bool

  init(_ tab: BrowserTab, _ v: Values) {
    tabID = tab.id
    self.tab = tab
    taken = v
    title = v.title
    fullTitle = v.fullTitle
    overriddenTitle = v.overriddenTitle
    url = v.url
    isNativePage = v.isNativePage
    isNewPage = v.isNewPage
    isBlank = v.isBlank
    faviconURL = v.faviconURL
    faviconImage = v.faviconImage
    notLoaded = v.notLoaded
    isLiveLoading = v.isLiveLoading
    isPrivate = v.isPrivate
  }

  /// Takes the page's fields as read now: only those that changed are set (only what reads them draws again). Whether
  /// any did.
  @discardableResult
  func take(_ v: Values) -> Bool {
    guard v != taken else { return false }
    taken = v
    if title != v.title { title = v.title }
    if fullTitle != v.fullTitle { fullTitle = v.fullTitle }
    if overriddenTitle != v.overriddenTitle { overriddenTitle = v.overriddenTitle }
    if url != v.url { url = v.url }
    if isNativePage != v.isNativePage { isNativePage = v.isNativePage }
    if isNewPage != v.isNewPage { isNewPage = v.isNewPage }
    if isBlank != v.isBlank { isBlank = v.isBlank }
    if faviconURL != v.faviconURL { faviconURL = v.faviconURL }
    if faviconImage !== v.faviconImage { faviconImage = v.faviconImage }
    if notLoaded != v.notLoaded { notLoaded = v.notLoaded }
    if isLiveLoading != v.isLiveLoading { isLiveLoading = v.isLiveLoading }
    if isPrivate != v.isPrivate { isPrivate = v.isPrivate }
    return true
  }
}

/// How often each page row, its title and its favicon worked out their views, by display frame (`UISidebarRowUpdateTests`).
/// Off (nil rate, one check each) unless a run starts it.
@MainActor enum SidebarRowRenderCounters {
  enum Part: Hashable { case row, title, icon, favicon }
  private struct Key: Hashable { let id: UUID; let part: Part }
  private static var rate: Double?
  private static var last: [Key: (frame: Int, count: Int)] = [:]
  /// Renders since `start`, by part.
  private(set) static var renders: [Part: Int] = [:]
  /// The most renders one row's part had in one display frame (frames counted at the display's rate from
  /// `CACurrentMediaTime`, so a frame here may straddle two of the display's by its phase), by part.
  private(set) static var mostInOneFrame: [Part: Int] = [:]
  /// Row bodies since `start`, by page.
  private(set) static var rowsByPage: [UUID: Int] = [:]

  static func start(frameRate: Double) {
    rate = max(1, frameRate)
    last = [:]
    renders = [:]
    mostInOneFrame = [:]
    rowsByPage = [:]
  }

  static func stop() { rate = nil }

  static func note(_ part: Part, _ id: UUID) {
    guard let rate else { return }
    renders[part, default: 0] += 1
    if part == .row { rowsByPage[id, default: 0] += 1 }
    let frame = Int(CACurrentMediaTime() * rate)
    let key = Key(id: id, part: part)
    let count = last[key].map { $0.frame == frame ? $0.count + 1 : 1 } ?? 1
    last[key] = (frame, count)
    if count > mostInOneFrame[part, default: 0] { mostInOneFrame[part] = count }
  }
}
