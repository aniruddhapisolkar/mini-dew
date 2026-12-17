import AppKit
import Foundation
import GRDB

/// Site icons of imported pages, from the browser's own icon store (Chromium's `Favicons`, Firefox's and Zen's
/// `favicons.sqlite`), so imported pages show their icons right away instead of after a visit
/// (`BrowserImportApplier`: a page's `faviconURL`, a history item's, and the icon itself in Dew's `FaviconStore`, so
/// it shows before the network). Best effort: a missing, locked or damaged file, or one past the time cap, gives what
/// was found so far (often nothing), and the import goes on as before.
public struct ImportedPageIcons: Sendable, Equatable {
  /// Icon URL by page (`BrowserImportApplier.pageKey`): the browser's icon for that very page.
  public var byPage: [String: URL] = [:]
  /// Icon URL by site (`siteKey`): the icon most of the site's pages have, for a page the browser has none of its own for.
  public var bySite: [String: URL] = [:]
  /// The icons' images as the browser stored them (PNG, a few KB each), by icon URL.
  public var images: [URL: Data] = [:]

  public init() {}

  public var isEmpty: Bool { byPage.isEmpty && bySite.isEmpty }

  /// The icon for `page`: its own, else its site's; nil when the browser has neither.
  public func iconURL(for page: URL) -> URL? {
    if let own = byPage[BrowserImportApplier.pageKey(page)] { return own }
    return Self.siteKey(page).flatMap { bySite[$0] }
  }

  /// `iconURL(for:)` for a page given as text.
  public func iconURL(for page: String) -> URL? { URL(string: page).flatMap { iconURL(for: $0) } }

  /// A page's site: its host, lowercased, without "www.".
  static func siteKey(_ url: URL) -> String? {
    guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }
}

/// Reads `ImportedPageIcons` for a set of pages from a browser profile (`BrowserImporter.read`, off the main thread).
enum PageIconReader {
  /// Pages looked up at most (the open ones and the bookmarks first, then history), mapping rows read at most, icons
  /// whose images are kept, the largest image kept, and the time the whole read may take.
  static let maxPages = 20_000
  static let maxMappingRows = 400_000
  static let maxImages = 1_000
  static let maxImageBytes = 256 * 1024
  static let timeLimit: TimeInterval = 2
  /// A larger icon file isn't copied (the copy alone would take a while): its pages keep Google's icon until visited.
  static let maxFileBytes = 300 * 1024 * 1024

  /// How one browser keeps its icons.
  struct Source {
    /// The icon database, in the profile folder.
    var file: String
    /// Rows of (page URL, icon id, icon URL, rank): which icon each page has; of several, the highest rank wins.
    var mappingSQL: String
    /// Optional rows of (a URL of the site, icon id, icon URL, rank): icons that stand for a whole site (Firefox keeps
    /// a site's `/favicon.ico` apart from its pages).
    var siteSQL: String?
    /// One row of (image) for the icon id given.
    var imageSQL: String
  }

  static let chromium = Source(
    file: "Favicons",
    // icon_type: 1 favicon, 8 web manifest icon, 2 / 4 touch icons (larger; shown downscaled).
    mappingSQL: """
      SELECT icon_mapping.page_url, favicons.id, favicons.url,
             CASE favicons.icon_type WHEN 1 THEN 3 WHEN 8 THEN 2 ELSE 1 END
      FROM icon_mapping JOIN favicons ON favicons.id = icon_mapping.icon_id
      """,
    siteSQL: nil,
    // The smallest bitmap of at least 32 px, else the largest: what a sidebar row shows best.
    imageSQL: """
      SELECT image_data FROM favicon_bitmaps WHERE icon_id = ? AND length(image_data) > 0
      ORDER BY width >= 32 DESC, CASE WHEN width >= 32 THEN width ELSE -width END LIMIT 1
      """)

  /// Firefox and Zen: one `moz_icons` row per size of an icon; the size nearest 32 px (at least) ranks first.
  static let firefox = Source(
    file: "favicons.sqlite",
    mappingSQL: """
      SELECT moz_pages_w_icons.page_url, moz_icons.id, moz_icons.icon_url,
             CASE WHEN moz_icons.width >= 32 THEN 10000 - moz_icons.width ELSE moz_icons.width END
      FROM moz_icons_to_pages
      JOIN moz_pages_w_icons ON moz_pages_w_icons.id = moz_icons_to_pages.page_id
      JOIN moz_icons ON moz_icons.id = moz_icons_to_pages.icon_id
      """,
    siteSQL: """
      SELECT icon_url, id, icon_url, CASE WHEN width >= 32 THEN 10000 - width ELSE width END
      FROM moz_icons WHERE root = 1
      """,
    imageSQL: "SELECT data FROM moz_icons WHERE id = ? AND length(data) > 0")

  static func source(for browser: ImportBrowser) -> Source? {
    switch browser.family {
    case .chromium: return chromium
    case .firefox: return firefox
    case .safari, .orion, .sigmaOS: return nil
    }
  }

  /// The pages of `payload` an icon is looked for: open pages and favorites first, then bookmarks, then history (most
  /// recent first), each once, at most `maxPages`.
  static func pages(of payload: BrowserImportPayload) -> [URL] {
    var seen = Set<String>()
    var result: [URL] = []
    func add(_ url: URL?) {
      guard result.count < maxPages, let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
      if seen.insert(BrowserImportApplier.pageKey(url)).inserted { result.append(url) }
    }
    for tab in payload.favorites { add(tab.url) }
    for workspace in payload.session { for tab in workspace.tabs { add(tab.url) } }
    if let bookmarks = payload.bookmarks {
      for node in bookmarks.bar + bookmarks.other + bookmarks.readingList {
        for entry in node.flattened() { add(URL(string: entry.bookmark.url)) }
      }
    }
    for visit in payload.history.sorted(by: { $0.date > $1.date }) {
      guard result.count < maxPages else { break }
      add(URL(string: visit.url))
    }
    return result
  }

  /// The icons of `pages` in `profile`'s icon store; empty when there's none or it can't be read.
  static func read(_ source: Source, profile: URL, pages: [URL], now: () -> Date = Date.init) -> ImportedPageIcons {
    guard !pages.isEmpty else { return ImportedPageIcons() }
    let deadline = now().addingTimeInterval(timeLimit)
    let file = profile.appendingPathComponent(source.file)
    guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int,
          size <= maxFileBytes else { return ImportedPageIcons() }
    return (try? ImportFileAccess.withDatabaseCopy(of: file) { db in
      try read(source, in: db, pages: pages, deadline: deadline, now: now)
    }) ?? ImportedPageIcons()
  }

  /// An icon found for a page or a site.
  private struct Found {
    var id: Int64
    var url: URL
    var rank: Int64
  }

  static func read(_ source: Source, in db: Database, pages: [URL], deadline: Date, now: () -> Date = Date.init) throws -> ImportedPageIcons {
    let wantedPages = Set(pages.map(BrowserImportApplier.pageKey))
    let wantedSites = Set(pages.compactMap(ImportedPageIcons.siteKey))
    var byPage: [String: Found] = [:]
    // Per site: how many of its pages have each icon (by icon URL), and that icon's best row.
    var siteVotes: [String: [URL: (count: Int, best: Found)]] = [:]
    var siteIcons: [String: Found] = [:]

    func iconURL(_ text: String?) -> URL? {
      guard let text, let url = URL(string: text), FaviconStore.isStorable(url) else { return nil }
      return url
    }

    var rows = 0
    let cursor = try Row.fetchCursor(db, sql: source.mappingSQL)
    while let row = try cursor.next() {
      rows += 1
      if rows > maxMappingRows || (rows % 2_000 == 0 && now() > deadline) { break }
      guard let pageText: String = row[0], let page = URL(string: pageText), let id: Int64 = row[1],
            let icon = iconURL(row[2]) else { continue }
      let found = Found(id: id, url: icon, rank: (row[3] as Int64?) ?? 0)
      let key = BrowserImportApplier.pageKey(page)
      if wantedPages.contains(key), found.rank > byPage[key]?.rank ?? .min { byPage[key] = found }
      if let site = ImportedPageIcons.siteKey(page), wantedSites.contains(site) {
        if let current = siteVotes[site]?[icon] {
          siteVotes[site]?[icon] = (current.count + 1, found.rank > current.best.rank ? found : current.best)
        } else {
          siteVotes[site, default: [:]][icon] = (1, found)
        }
      }
    }
    if let siteSQL = source.siteSQL, now() <= deadline {
      let cursor = try Row.fetchCursor(db, sql: siteSQL)
      while let row = try cursor.next() {
        guard let siteText: String = row[0], let site = URL(string: siteText).flatMap(ImportedPageIcons.siteKey),
              wantedSites.contains(site), let id: Int64 = row[1], let icon = iconURL(row[2]) else { continue }
        let found = Found(id: id, url: icon, rank: (row[3] as Int64?) ?? 0)
        if found.rank > siteIcons[site]?.rank ?? .min { siteIcons[site] = found }
      }
    }

    var result = ImportedPageIcons()
    for (key, found) in byPage { result.byPage[key] = found.url }
    var bySite: [String: Found] = [:]
    for site in wantedSites {
      // The site's own icon (Firefox's root favicon), else the one most of its pages have (a tie: the first URL in order).
      if let own = siteIcons[site] {
        bySite[site] = own
      } else if let votes = siteVotes[site] {
        let top = votes.sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key.absoluteString < $1.key.absoluteString }
        if let first = top.first { bySite[site] = first.value.best }
      }
    }
    for (site, found) in bySite { result.bySite[site] = found.url }

    // Images: for the pages in order (open pages first), each icon once, until the caps.
    var ids: [URL: Int64] = [:]
    for found in byPage.values { ids[found.url] = ids[found.url] ?? found.id }
    for found in bySite.values { ids[found.url] = ids[found.url] ?? found.id }
    var wanted: [(URL, Int64)] = []
    var queued = Set<URL>()
    for page in pages {
      guard wanted.count < maxImages else { break }
      guard let icon = result.iconURL(for: page), let id = ids[icon], queued.insert(icon).inserted else { continue }
      wanted.append((icon, id))
    }
    let statement = try db.makeStatement(sql: source.imageSQL)
    for (icon, id) in wanted {
      guard now() <= deadline else { break }
      guard let data = try Data.fetchOne(statement, arguments: [id]), !data.isEmpty, data.count <= maxImageBytes else { continue }
      result.images[icon] = data
    }
    return result
  }
}

extension BrowserImportApplier {
  /// Puts the browser's icon images in Dew's icon store (`FaviconStore`, the profile's `Favicons` folder) for the icons
  /// imported pages point at, so their rows show them at once and offline. An icon Dew already has is left as it is
  /// (the engine's, from a visit, is newer). Off the main thread. Returns how many it stored.
  @discardableResult
  nonisolated static func storeIconImages(_ icons: ImportedPageIcons, in store: FaviconStore) -> Int {
    var stored = 0
    for (url, data) in icons.images where FaviconStore.isStorable(url) {
      guard !FileManager.default.fileExists(atPath: store.fileURL(for: url).path),
            let image = IconDecoding.image(from: data), store.save(image, for: url) else { continue }
      stored += 1
    }
    return stored
  }
}
