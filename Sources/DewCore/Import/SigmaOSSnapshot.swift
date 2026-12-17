import Foundation

// MARK: - SigmaOS snapshot
//
// Plain, flat, UUID-keyed value types describing what `SigmaOSStoreReader` extracted from SigmaOS's
// Core Data store. They hold what SigmaOS saved, already normalized by the
// import's mapping rules, so the importer
// that writes them into the new GRDB store does not need to know anything about Core Data.
//
// Everything here is `Sendable`, `Codable` and `Equatable`, so a snapshot can be produced off the
// main actor, handed to the UI for a preview ("Import 12 workspaces, 340 tabs…"), persisted as JSON
// (it doubles as a test-fixture format), and compared in tests.
//
// URLs are kept as the raw strings Core Data stored (`URI` attributes are VARCHAR): the
// conversion to `URL` is left to the consumer so nothing is lost on odd SigmaOS values.

/// Everything imported from one SigmaOS store, for one `UserData` row (one signed-in account).
public struct SigmaOSSnapshot: Sendable, Codable, Equatable {
  /// `NSStoreUUID` of the source store (`Z_METADATA`), or the cloud session's time: which store this is.
  public var sourceStoreUUID: String?
  /// Backend user UUID (`UserData.userId`). Also the directory name of the user's WebKit data store
  /// (`Documents/DataStores/<userId>/`), which holds the cookies to import.
  public var userID: UUID?
  /// `UserData.currentWorkspace`, if it is one of `workspaces`.
  public var currentWorkspaceID: UUID?
  /// Sidebar order: the ordered `UserData.workspaces` first, then archived workspaces
  /// (`isArchived == true`, most recently archived first, like SigmaOS's Archived Workspaces sheet).
  public var workspaces: [SigmaOSWorkspace]
  /// Most recently visited first; capped (see `SigmaOSStoreReader.read`). URLs are unique.
  public var history: [SigmaOSHistoryItem]
  /// `UserData.allTags`, in the user's tag order.
  public var tags: [SigmaOSTag]
  /// The default preference (`host == nil`) first, then per-host preferences sorted by host.
  public var pagePreferences: [SigmaOSPagePreference]
  /// Chrome Web Store extension IDs pinned in the toolbar globally (`UserData.pinnedExtensionsData`).
  public var globalPinnedExtensionIDs: [String]
  /// Chrome Web Store extension IDs active globally (`UserData.activeExtensionsData`).
  public var globalActiveExtensionIDs: [String]
  public var stats: SigmaOSImportStats
  /// Human-readable notes about skipped or repaired parts. Never contain user data (no URLs,
  /// titles or names), only table/column names and counts, so they are safe to log.
  public var warnings: [String]

  public init(
    sourceStoreUUID: String? = nil,
    userID: UUID? = nil,
    currentWorkspaceID: UUID? = nil,
    workspaces: [SigmaOSWorkspace] = [],
    history: [SigmaOSHistoryItem] = [],
    tags: [SigmaOSTag] = [],
    pagePreferences: [SigmaOSPagePreference] = [],
    globalPinnedExtensionIDs: [String] = [],
    globalActiveExtensionIDs: [String] = [],
    stats: SigmaOSImportStats = SigmaOSImportStats(),
    warnings: [String] = []
  ) {
    self.sourceStoreUUID = sourceStoreUUID
    self.userID = userID
    self.currentWorkspaceID = currentWorkspaceID
    self.workspaces = workspaces
    self.history = history
    self.tags = tags
    self.pagePreferences = pagePreferences
    self.globalPinnedExtensionIDs = globalPinnedExtensionIDs
    self.globalActiveExtensionIDs = globalActiveExtensionIDs
    self.stats = stats
    self.warnings = warnings
  }
}

/// A SigmaOS `Workspace` row with its tabs.
public struct SigmaOSWorkspace: Sendable, Codable, Equatable, Identifiable {
  /// Fixed id of the special "Shared with me" workspace (its `Workspace.id`).
  public static let sharedWithMeID = UUID(uuidString: "7CE2513D-2C5F-4A49-977C-5FB1382DCEA4")!

  public var id: UUID
  /// Empty or nil was shown as "Unnamed workspace".
  public var title: String?
  /// Emoji or SF Symbol name (e.g. `n.circle.fill`).
  public var icon: String?
  /// Remote custom icon image URL.
  public var iconURL: String?
  /// Private workspace (non-persistent data store; no cookies to import).
  public var isPrivate: Bool
  /// Own persistent cookie jar (`Documents/DataStores/<userId>/<workspaceId>/`).
  public var separateCookies: Bool
  /// "Ephemeral" workspace, auto-deleted when its last tab closes.
  public var autoClosing: Bool
  /// Came from `UserData.archivedWorkspaces`.
  public var isArchived: Bool
  public var archivedTimestamp: Date?
  /// Unread dot.
  public var showBadge: Bool
  public var pinnedExtensionIDs: [String]
  public var activeExtensionIDs: [String]
  /// Active tab of the main pane (`Workspace.primaryTab`), if it was imported.
  public var primaryTabID: UUID?
  /// Active tab of the side pane (`Workspace.secondaryTab`), if it was imported.
  public var secondaryTabID: UUID?
  /// `id == SigmaOSWorkspace.sharedWithMeID`.
  public var isSharedWithMe: Bool
  /// `Workspace.tabs` order (the single source of order for all four lists), repaired so every
  /// child sits contiguously after its parent.
  public var tabs: [SigmaOSTab]

  public init(
    id: UUID,
    title: String? = nil,
    icon: String? = nil,
    iconURL: String? = nil,
    isPrivate: Bool = false,
    separateCookies: Bool = false,
    autoClosing: Bool = false,
    isArchived: Bool = false,
    archivedTimestamp: Date? = nil,
    showBadge: Bool = false,
    pinnedExtensionIDs: [String] = [],
    activeExtensionIDs: [String] = [],
    primaryTabID: UUID? = nil,
    secondaryTabID: UUID? = nil,
    isSharedWithMe: Bool? = nil,
    tabs: [SigmaOSTab] = []
  ) {
    self.id = id
    self.title = title
    self.icon = icon
    self.iconURL = iconURL
    self.isPrivate = isPrivate
    self.separateCookies = separateCookies
    self.autoClosing = autoClosing
    self.isArchived = isArchived
    self.archivedTimestamp = archivedTimestamp
    self.showBadge = showBadge
    self.pinnedExtensionIDs = pinnedExtensionIDs
    self.activeExtensionIDs = activeExtensionIDs
    self.primaryTabID = primaryTabID
    self.secondaryTabID = secondaryTabID
    self.isSharedWithMe = isSharedWithMe ?? (id == Self.sharedWithMeID)
    self.tabs = tabs
  }
}

/// Which sidebar list a SigmaOS page belongs to. SigmaOS saved every list of a workspace in one ordered
/// `Workspace.tabs` set, with flags on each page.
/// Precedence when several flags apply: shared, then side, then primary. A snoozed SigmaOS tab is an ordinary page here
/// (Dew has no snooze): in its list, in its place.
public enum SigmaOSTabList: String, Sendable, Codable, CaseIterable {
  /// Not in the side view, not shared.
  case primary
  /// `displayInSideView` (secondary pane).
  case side
  /// `isShared` (collaborative workspace's shared section). Becomes a regular tab after import.
  case shared
}

/// A SigmaOS `BrowserTab` row.
public struct SigmaOSTab: Sendable, Codable, Equatable, Identifiable {
  public var id: UUID
  /// Current URL. History-restore wrappers (`sigmaos-history://…`) are already unwrapped, and SigmaOS's New Page is
  /// Dew's `dew://newpage` (`SigmaOSTabMapping`).
  public var url: String?
  /// Title from the engine.
  public var title: String?
  /// User or AI ("magic rename") title; takes precedence over `title`.
  public var overriddenTitle: String?
  public var faviconURL: String?
  public var displayInSideView: Bool
  public var isShared: Bool
  /// Pinned ("pinned") page.
  public var pinned: Bool
  /// Home URL of a pinned page.
  public var pinnedURL: String?
  /// Subtree collapsed in the sidebar.
  public var collapseChildren: Bool
  /// Parent tab in the same workspace and the same list; depth is at most 1 (a parent never has a
  /// parent), and the parent always precedes the child in `SigmaOSWorkspace.tabs`.
  public var parentID: UUID?
  public var list: SigmaOSTabList

  public init(
    id: UUID,
    url: String? = nil,
    title: String? = nil,
    overriddenTitle: String? = nil,
    faviconURL: String? = nil,
    displayInSideView: Bool = false,
    isShared: Bool = false,
    pinned: Bool = false,
    pinnedURL: String? = nil,
    collapseChildren: Bool = false,
    parentID: UUID? = nil,
    list: SigmaOSTabList = .primary
  ) {
    self.id = id
    self.url = url
    self.title = title
    self.overriddenTitle = overriddenTitle
    self.faviconURL = faviconURL
    self.displayInSideView = displayInSideView
    self.isShared = isShared
    self.pinned = pinned
    self.pinnedURL = pinnedURL
    self.collapseChildren = collapseChildren
    self.parentID = parentID
    self.list = list
  }

  // The keys in a SigmaOS export: a property renamed in code keeps its key.
  enum CodingKeys: String, CodingKey {
    case id, url, title, overriddenTitle, faviconURL, displayInSideView, isShared, collapseChildren, parentID, list
    case pinned = "locked"
    case pinnedURL = "lockedURL"
  }
}

/// A SigmaOS `HistoryItem` (one per URL) with its visits.
public struct SigmaOSHistoryItem: Sendable, Codable, Equatable {
  public var id: UUID?
  public var url: String
  /// Title carried over from a tagged tab.
  public var overriddenTitle: String?
  public var faviconURL: String?
  /// Frecency input: `100 × visitCount` when the item has visits (recomputed), otherwise the stored value (0 for
  /// bookmark-imported items).
  public var visitCountScore: Double
  /// Total number of visits in the store (may exceed `visits.count`, which is capped).
  public var visitCount: Int
  public var lastVisitTime: Date?
  /// Chronological (oldest first); the most recent visits when capped.
  public var visits: [SigmaOSVisit]
  /// Tags attach to URLs, not tabs. In the item's tag order.
  public var tagIDs: [UUID]

  public init(
    id: UUID? = nil,
    url: String,
    overriddenTitle: String? = nil,
    faviconURL: String? = nil,
    visitCountScore: Double = 0,
    visitCount: Int = 0,
    lastVisitTime: Date? = nil,
    visits: [SigmaOSVisit] = [],
    tagIDs: [UUID] = []
  ) {
    self.id = id
    self.url = url
    self.overriddenTitle = overriddenTitle
    self.faviconURL = faviconURL
    self.visitCountScore = visitCountScore
    self.visitCount = visitCount
    self.lastVisitTime = lastVisitTime
    self.visits = visits
    self.tagIDs = tagIDs
  }
}

/// A SigmaOS `HistoryVisit`.
public struct SigmaOSVisit: Sendable, Codable, Equatable {
  public var time: Date?
  /// Page title at visit time (history search matched on it).
  public var title: String?
  /// Always 100 when created by navigation.
  public var score: Double

  public init(time: Date?, title: String? = nil, score: Double = 100) {
    self.time = time
    self.title = title
    self.score = score
  }
}

/// A SigmaOS `Tag`.
public struct SigmaOSTag: Sendable, Codable, Equatable, Identifiable {
  public var id: UUID
  public var name: String?
  /// One of `red, orange, yellow, green, teal, blue, purple, pink, quick`.
  public var color: String?

  public init(id: UUID, name: String? = nil, color: String? = nil) {
    self.id = id
    self.name = name
    self.color = color
  }
}

/// A SigmaOS `PagePreference` (per-host site settings) with the `-1` "inherit"
/// sentinels translated to `nil` and the inverted pop-out encoding undone.
public struct SigmaOSPagePreference: Sendable, Codable, Equatable {
  /// Permission values as SigmaOS saved them.
  public enum Permission {
    public static let deny = 0
    public static let always = 1
    public static let ask = 2
    /// Autoplay only.
    public static let denyWithSound = 3
  }

  public var id: UUID?
  /// Exact host (SigmaOS compared after stripping `www.`). `nil` = the default preference.
  public var host: String?
  /// `Permission` raw values (0 deny, 1 always, 2 ask, 3 deny-with-sound for autoplay); nil = inherit.
  public var camera: Int?
  public var microphone: Int?
  public var location: Int?
  public var notifications: Int?
  public var autoplay: Int?
  /// 0 = off, 1 = on, nil = inherit.
  public var adBlocker: Int?
  /// Already un-inverted (SigmaOS stored 0 = on, 1 = off). nil = inherit.
  public var popOutsEnabled: Bool?
  /// 1.0 = 100 %. nil = inherit.
  public var zoomFactor: Double?
  /// The name of the user agent SigmaOS saved for the site. nil = no override.
  public var userAgent: String?
  /// Workspace UUID string or `"sharedWithMe"` (SigmaOS's older `"quickSearch"` is normalized). Links to
  /// this host were moved into that workspace.
  public var openIn: String?

  public var isDefault: Bool { host == nil }

  /// Chromium zoom level for `zoomFactor` (log base 1.2 of the factor; 1.0 → 0).
  public var chromiumZoomLevel: Double? {
    guard let zoomFactor, zoomFactor > 0 else { return nil }
    return log(zoomFactor) / log(1.2)
  }

  public init(
    id: UUID? = nil,
    host: String? = nil,
    camera: Int? = nil,
    microphone: Int? = nil,
    location: Int? = nil,
    notifications: Int? = nil,
    autoplay: Int? = nil,
    adBlocker: Int? = nil,
    popOutsEnabled: Bool? = nil,
    zoomFactor: Double? = nil,
    userAgent: String? = nil,
    openIn: String? = nil
  ) {
    self.id = id
    self.host = host
    self.camera = camera
    self.microphone = microphone
    self.location = location
    self.notifications = notifications
    self.autoplay = autoplay
    self.adBlocker = adBlocker
    self.popOutsEnabled = popOutsEnabled
    self.zoomFactor = zoomFactor
    self.userAgent = userAgent
    self.openIn = openIn
  }
}

/// Counts describing what the reader did. Safe to log (no user data).
public struct SigmaOSImportStats: Sendable, Codable, Equatable {
  /// `ZUSERDATA` rows in the store (one is imported).
  public var userDataRows = 0
  /// Regular (non-archived) workspaces imported.
  public var workspaces = 0
  public var archivedWorkspaces = 0
  /// Tabs imported, across all workspaces.
  public var tabs = 0
  /// `sigma://newpage…` tabs without report data.
  public var skippedFreshNewPages = 0
  /// History-restore tabs whose real URL could not be recovered.
  public var skippedUnresolvableTabs = 0
  /// `sigmaos-history://…` URLs replaced by the page they restore.
  public var unwrappedHistoryRestoreURLs = 0
  /// Children whose parent was missing, skipped, in another list or part of a cycle.
  public var detachedChildren = 0
  /// Grandchildren re-attached to their root ancestor (depth ≤ 1).
  public var flattenedChildren = 0
  /// Children moved so they sit contiguously after their parent.
  public var reorderedChildren = 0
  /// History items (with a URL) owned by the imported user.
  public var historyItemsInStore = 0
  /// History items in the snapshot (after the cap and URL de-duplication).
  public var historyItems = 0
  /// Items with the same URL merged into one.
  public var mergedDuplicateHistoryItems = 0
  /// Visits in the snapshot (after the per-item cap).
  public var visits = 0
  public var tags = 0
  public var pagePreferences = 0
  /// Rows without a (unique) UUID that received a deterministic synthesized one.
  public var synthesizedIDs = 0

  public init() {}
}
