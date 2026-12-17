import Foundation

/// A bookmark or a folder of them on Shelves. One tree in one table (`bookmark`): a shelf is a
/// folder at the top (`parentID` nil), Unsorted is the shelf with the fixed id `unsortedID`, and a shelf's folders keep
/// any depth and their order (`sortKey`). Pages carry when they were added: Unsorted's fade with it (`ShelfAging`).
public struct ShelfItem: Identifiable, Hashable, Sendable {
  public enum Kind: String, Sendable, Hashable { case folder, page }

  /// Unsorted's id: one on every Mac, so they never make two.
  public static let unsortedID = "unsorted"
  public static let unsortedTitle = "Unsorted"
  public static let unsortedIcon = "📥"
  /// A new shelf's icon until the person picks one.
  public static let defaultShelfIcon = "📚"

  public var id: String
  /// Nil for a shelf; else the folder it's in (the shelf itself, or a folder inside it).
  public var parentID: String?
  public var sortKey: Double
  public var kind: Kind
  public var title: String
  /// Pages only.
  public var url: URL?
  /// Shelves only: an emoji.
  public var icon: String?
  public var addedAt: Date
  /// The browser an imported row came from ("chrome", "safari"…); nil for one saved in Dew.
  public var source: String?
  /// That browser's own lasting id for it (`ImportedBookmarkNode`): a re-import finds it by this first, wherever it was
  /// moved and whatever it's called now. Nil for one saved in Dew.
  public var sourceID: String?
  /// Pages: `title` is one the person gave the page (SigmaOS's custom title, or an older import's short bookmark name,
  /// moved from a tag: `TagShelves`), so a visit puts it back on the tab (`TabRuntime.recordHistory`). A page saved with
  /// ⌘S keeps the page's own title and doesn't.
  public var keepsTitle: Bool

  public init(id: String = UUID().uuidString, parentID: String?, sortKey: Double, kind: Kind, title: String, url: URL? = nil,
              icon: String? = nil, addedAt: Date = Date(), source: String? = nil, sourceID: String? = nil, keepsTitle: Bool = false) {
    self.id = id; self.parentID = parentID; self.sortKey = sortKey; self.kind = kind; self.title = title; self.url = url
    self.icon = icon; self.addedAt = addedAt; self.source = source; self.sourceID = sourceID; self.keepsTitle = keepsTitle
  }

  /// How deep rows go: a shelf is 0, its folders and pages 1. Deeper rows load elsewhere (`restoreShelves`: a page to
  /// Unsorted, a folder as a shelf of its own), and the walks over the tree stop there.
  public static let maxDepth = 64
  /// How deep folders go: one less, so the deepest folder can still hold pages. `addShelfFolder` and import
  /// (`ShelfImportPlan`) make none deeper.
  public static let maxFolderDepth = maxDepth - 1

  /// When two addresses are the same page for Shelves: the scheme and host lowercased, the path and query as they are
  /// (a case-sensitive server's /Docs and /docs are two pages), a trailing slash dropped.
  public static func addressKey(_ url: URL) -> String {
    var string: String
    if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      parts.scheme = parts.scheme?.lowercased()
      parts.host = parts.host?.lowercased()
      string = parts.string ?? url.absoluteString
    } else {
      string = url.absoluteString
    }
    if string.hasSuffix("/") { string.removeLast() }
    return string
  }

  public var isShelf: Bool { parentID == nil && kind == .folder }
  public var isUnsorted: Bool { id == Self.unsortedID }
  public var isPage: Bool { kind == .page }

  /// A shelf's icon as shown: its emoji or symbol (Unsorted's tray).
  public var iconSpec: IconSpec {
    let name = icon ?? (isUnsorted ? Self.unsortedIcon : Self.defaultShelfIcon)
    return DewSymbol(rawValue: name).map { .custom($0.rawValue) } ?? .symbol(name)
  }

  /// A page's icon in a row: its site's favicon, else the globe (`LazySearchOptionsBuilder.pageIcon`).
  public var rowIcon: IconSpec { LazySearchOptionsBuilder.pageIcon(favicon: nil, page: url) }

  /// The title shown for a page: its own, else its address without the scheme.
  public var displayTitle: String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    guard let url else { return "" }
    return (url.host ?? "") + (url.path == "/" ? "" : url.path)
  }
}

/// How old an Unsorted page looks: full for its first week, 60% up to 30 days, 35%
/// after ("faded"). Saving it again starts over. Pages on other shelves never fade, and nothing goes on its own.
public enum ShelfAging: Equatable, Sendable {
  case fresh, aging, faded

  public static let freshDays = 7
  public static let agingDays = 30

  public init(addedAt: Date, now: Date) {
    let days = now.timeIntervalSince(addedAt) / 86_400
    self = days <= Double(Self.freshDays) ? .fresh : days <= Double(Self.agingDays) ? .aging : .faded
  }

  public var opacity: Double {
    switch self {
    case .fresh: return 1
    case .aging: return 0.6
    case .faded: return 0.35
    }
  }
}

/// A shelf card's rows (`BrowserLibrary.shelfSections`): its loose pages first, then each folder's pages under a divider,
/// in tree order. A folder right inside the shelf is named by its own name; a deeper one by its path from there
/// ("Docs › API › Webhooks"). Folders without pages of their own make no divider.
public struct ShelfSection: Identifiable, Hashable, Sendable {
  /// The folder's id (the shelf's for its loose pages).
  public var id: String
  /// The folders from the shelf down to this one (empty for the shelf's loose pages).
  public var path: [String]
  public var pages: [ShelfItem]

  public init(id: String, path: [String], pages: [ShelfItem]) {
    self.id = id; self.path = path; self.pages = pages
  }

  /// The divider's name: nil for the shelf's loose pages.
  public var title: String? { path.isEmpty ? nil : path.joined(separator: Self.pathSeparator) }

  public static let pathSeparator = " › "
}

/// A place the shelf picker offers (`BrowserLibrary.shelfPlaces`): Unsorted, a shelf, or a folder inside one.
public struct ShelfPlace: Identifiable, Hashable, Sendable {
  public var id: String
  /// "Recipes", or "Recipes › Baking" for a folder.
  public var path: String
  /// The shelf's emoji (a folder takes its shelf's).
  public var icon: String
  public var isShelf: Bool
  /// Its own name ("Baking"), and the place it's in (nil for a shelf): Lazy Search's ★ steps into it and back out.
  public var name: String
  public var parentID: String?

  public init(id: String, path: String, icon: String, isShelf: Bool, name: String? = nil, parentID: String? = nil) {
    self.id = id; self.path = path; self.icon = icon; self.isShelf = isShelf
    self.name = name ?? path.components(separatedBy: ShelfSection.pathSeparator).last ?? path
    self.parentID = parentID
  }
}

/// A page on Shelves with its place (`BrowserLibrary.shelvedPagesInOrder`): what Lazy Search's ★ finds.
public struct ShelvedPage: Hashable, Sendable {
  public var page: ShelfItem
  /// From its shelf down: ["Recipes", "Baking"]; ["Unsorted"] for Unsorted's.
  public var path: [String]
  /// The shelf and the folders it's in, outermost first: a ★ scope on any of them takes it.
  public var placeIDs: [String]

  public init(page: ShelfItem, path: [String], placeIDs: [String]) { self.page = page; self.path = path; self.placeIDs = placeIDs }

  /// "Recipes › Baking", as the ★ chip and a row's path show it.
  public var pathText: String { path.joined(separator: ShelfSection.pathSeparator) }
  public var isUnsorted: Bool { placeIDs.first == ShelfItem.unsortedID }
}
