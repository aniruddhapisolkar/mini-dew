import CryptoKit
import Foundation
import GRDB

/// Row types (Sendable value snapshots of the model, written by the write-behind actor).

public struct WorkspaceRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "workspace"
  public var id: String
  public var sortKey: Double
  public var title: String?
  public var icon: String?
  public var iconURL: String?
  public var isPrivate: Bool
  public var autoClosing: Bool
  public var archivedAt: Date?
  public var showBadge: Bool
  // `pinnedExtensionIds` and `activeExtensionIds`, extension places as earlier builds kept them, stay as columns no build reads: a save
  // leaves what earlier builds wrote there (an upsert writes only these fields). Dew's own places are in
  // `ExtensionSettings`.
  public var primaryTabId: String?
  public var secondaryTabId: String?
  public var createdAt: Date
  /// `Workspace.profileID` (nil: Personal).
  public var profileId: String? = nil
  /// `Workspace.theme` as JSON (`CustomTheme.json`; nil: the app's theme).
  public var theme: String? = nil
}

/// A workspace's folder (`PageFolder`). A folder shows where its pages are; `sortKey` keeps the workspace's list of them
/// in its order.
public struct FolderRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "folder"
  public var id: String
  public var workspaceId: String
  public var sortKey: Double
  public var name: String
  public var icon: String?
  public var collapsed: Bool
  /// `FolderAnchor`: where it shows while it has no pages.
  public var anchorBefore: String?
  public var anchorAfter: String?
  /// `PageFolder.isPinned`: in the Pinned section (since `v10-locked-section`).
  public var pinned: Bool = false

  public init(id: String, workspaceId: String, sortKey: Double, name: String, icon: String? = nil, collapsed: Bool = false,
              anchorBefore: String? = nil, anchorAfter: String? = nil, pinned: Bool = false) {
    self.id = id; self.workspaceId = workspaceId; self.sortKey = sortKey; self.name = name; self.icon = icon; self.collapsed = collapsed
    self.anchorBefore = anchorBefore; self.anchorAfter = anchorAfter; self.pinned = pinned
  }
}

/// A folder's divider (`PageDivider`), in its folder's order (`sortKey`).
public struct DividerRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "divider"
  public var id: String
  public var folderId: String
  public var sortKey: Double
  public var name: String
  public var icon: String?
  public var collapsed: Bool
  public var anchorBefore: String?
  public var anchorAfter: String?

  public init(id: String, folderId: String, sortKey: Double, name: String, icon: String? = nil, collapsed: Bool = false,
              anchorBefore: String? = nil, anchorAfter: String? = nil) {
    self.id = id; self.folderId = folderId; self.sortKey = sortKey; self.name = name; self.icon = icon; self.collapsed = collapsed
    self.anchorBefore = anchorBefore; self.anchorAfter = anchorAfter
  }
}

public struct TabRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "tab"
  public var id: String
  public var workspaceId: String
  public var sortKey: Double
  public var parentId: String?
  public var url: String?
  public var title: String?
  public var overriddenTitle: String?
  public var faviconURL: String?
  public var displayInSideView: Bool
  public var pinned: Bool
  public var pinnedURL: String?
  public var collapseChildren: Bool
  public var lastAccessed: Date?
  public var createdAt: Date
  public var dewAgentReport: String? = nil
  /// The folder and divider the page is in (`BrowserTab.membership`).
  public var folderId: String? = nil
  public var dividerId: String? = nil
  /// `BrowserTab.overriddenTitleAddress`.
  public var overriddenTitleAddress: String? = nil
  /// `BrowserTab.overriddenTitleFromVisit` (`v17-tab-title-from-visit`).
  public var overriddenTitleFromVisit: Bool = false
  /// `BrowserTab.attachedToID` (`v26-attached-side-page`).
  public var attachedTo: String? = nil
  /// `BrowserTab.profileID` (`v34-page-profile`).
  public var profileId: String? = nil
  /// `BrowserTab.keepLoaded` (`v38-keep-page-loaded`).
  public var keepLoaded: Bool = false
}

/// A profile (`BrowserProfile`), Personal's included, in order (`sortKey`).
public struct ProfileRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "profile"
  public var id: String
  public var sortKey: Double
  public var name: String
  /// `ProfileColor`'s raw value.
  public var color: String
  public var createdAt: Date
  /// `BrowserProfile.sites` (JSON array; nil: none).
  public var sites: String?
}

/// A deleted profile's id (`BrowserLibrary.deletedProfileIDs`): it never comes back.
public struct DeletedProfileRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "deletedProfile"
  public var id: String
}

/// An "always open in" rule (`LinkRule`), in the list's order (`sortKey`).
public struct LinkRuleRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "linkRule"
  public var id: String
  public var sortKey: Double
  /// `LinkRule.Match`'s raw value.
  public var match: String
  public var text: String
  public var workspaceId: String
}

/// A tweak (`Tweak`), in Settings › Tweaks' order (`sortKey`). The recipe and versions as JSON, as live sync sends them.
public struct TweakRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "tweak"
  public var id: String
  public var sortKey: Double
  /// `TweakRecipe.value`.
  public var recipe: String
  public var isOn: Bool
  public var version: Int
  /// `[TweakVersion.value]`, newest first.
  public var versions: String
  /// `TweakSource.value`.
  public var source: String
  /// Seconds since 1970, in whole milliseconds (`Tweak.instant`).
  public var createdAt: Double
  public var updatedAt: Double
}

/// A drawn symbol (`DrawnSymbol`), its source as written.
public struct DrawnSymbolRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "drawnSymbol"
  public var id: String
  public var name: String
  public var svg: String
  public var format: Int
  public var by: String
  /// Seconds since 1970, in whole milliseconds.
  public var createdAt: Double
}

/// A row of Shelves (`ShelfItem`): a shelf (a folder at the top), a folder or a page, in its
/// folder's order (`sortKey`).
public struct BookmarkRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "bookmark"
  public var id: String
  public var parentId: String?
  public var sortKey: Double
  /// `ShelfItem.Kind`: "folder" or "page".
  public var kind: String
  public var title: String
  public var url: String?
  public var icon: String?
  public var addedAt: Date
  public var source: String?
  /// `ShelfItem.sourceID` (`v13-bookmark-source-id`).
  public var sourceId: String? = nil
  /// `ShelfItem.keepsTitle` (`v14-bookmark-keeps-title`).
  public var keepsTitle: Bool = false
}

/// An agent's thread (`AgentThread`, the Agents workspace), oldest first (`createdAt`). Its
/// waiting request as JSON (`AgentThread.PendingRequest`), its chat as JSON.
public struct AgentThreadRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "agentThread"
  public var id: String
  /// `AgentThread.Kind`.
  public var agentKind: String
  public var agentName: String
  public var title: String?
  public var sourceWorkspaceId: String?
  public var sourceProfileId: String?
  /// `AgentThread.Surface`.
  public var surface: String
  public var tabId: String?
  public var folderId: String?
  public var sessionId: String?
  public var externalConversationId: String?
  public var executionMacId: String?
  public var createdAt: Date
  public var lastMessageAt: Date?
  public var lastActivityAt: Date?
  public var readAt: Date?
  public var archivedAt: Date?
  /// `AgentThread.State`.
  public var state: String
  public var runId: String?
  public var pendingRequest: String?
  public var transcript: String?
  /// `AgentThread.TitleSource` (`v19-agent-thread-title-source`).
  public var titleSource: String? = nil
  /// `AgentThread.usedAt` (`v20-agent-thread-used-at`).
  public var usedAt: Date? = nil
  /// `AgentThread.executionMacName`, `sourceIsPrivate`, `isRemote` (`v24-agent-thread-sync`).
  public var executionMacName: String? = nil
  public var sourceIsPrivate: Bool? = nil
  public var remote: Bool? = nil
  /// `AgentThread.leadID` (`v27-agent-thread-lead`).
  public var leadId: String? = nil
}

/// An event in an outside agent's thread (`AgentThreadEvent`), oldest first per thread (`createdAt`, `id`). Goes with
/// its thread (`ON DELETE CASCADE`).
public struct AgentThreadEventRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "agentThreadEvent"
  public var id: String
  public var threadId: String
  /// `AgentThreadEvent.Kind`, `Author`.
  public var kind: String
  public var author: String
  public var text: String
  public var requestId: String?
  public var createdAt: Date
  public var claimedAt: Date?
  /// `AgentThreadEvent.Delivery`.
  public var delivery: String?
  public var deliveryNote: String?
  public var fromMac: String?
  /// `AgentThreadEvent.dispatchedAt` (`v24-agent-thread-sync`).
  public var dispatchedAt: Date? = nil
  /// `AgentThreadEvent.attachments` as JSON (`v29-agent-thread-attachments`); nil without any.
  public var attachments: String? = nil
}

/// A setting the library keeps (`SettingKey`): its value as JSON.
public struct SettingRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "setting"
  public var key: String
  public var value: String?
}

/// The settings the library keeps in `setting` (the Mac's own state is in `appState`).
public enum SettingKey {
  public static let defaultProfileId = "defaultProfileId"
  public static let linkPreviewMode = "linkPreviewMode"
  /// Pinned extensions as earlier builds kept them: written by the storage move ("v5-dew-storage"), read by no
  /// build (Dew's pins are in `ExtensionSettings`), so not among `all`.
  public static let globalPinnedExtensionIds = "globalPinnedExtensionIds"
  /// `BrowserLibrary.tweaksOff`.
  public static let tweaksOff = "tweaksOff"
  /// `BrowserLibrary.retiredAgentThreads`: agents' threads deleted or turned private, by id, with when (seconds), and
  /// which were turned private (`privatelyRetiredAgentThreads`): `RetiredAgentThreadsSetting`.
  public static let retiredAgentThreads = "retiredAgentThreads"
  public static let all = [defaultProfileId, linkPreviewMode, tweaksOff, retiredAgentThreads]
}

/// The setting `SettingKey.retiredAgentThreads` holds.
struct RetiredAgentThreadsSetting: Codable, Sendable {
  /// By id, when (seconds).
  var at: [String: Double]
  /// Those taken back because their source turned private.
  var sourcePrivate: [String]?
}

public struct AppStateRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "appState"
  public var key: String
  public var value: String?
}

/// A site's settings (`PagePreference`), keyed by its normalized host (`SiteRecord.defaultHost` for the default row).
/// Values by name (`SiteRecord.Value`), nil: the default's.
public struct SiteRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "site"
  /// The default row's key.
  public static let defaultHost = ""
  public var host: String
  public var camera: String?
  public var microphone: String?
  public var location: String?
  public var notifications: String?
  public var autoPlay: String?
  /// "on" / "off".
  public var adBlock: String?
  public var popOuts: String?
  public var zoomFactor: Double?
  public var userAgent: String?
  public var openIn: String?
  /// "chromium" / "webkit" (`PageEngine`): the engine the person chose for the site. Not synced.
  public var engine: String? = nil
}

extension SiteRecord {
  public static let on = "on"
  public static let off = "off"

  /// A row's key: its host without "www.", lowercased; the default row's (no host) is `defaultHost`. Nil for a host
  /// that is nothing without its "www." (it would be taken for the default row): such a row isn't stored.
  public static func key(for host: String?) -> String? {
    guard let host else { return defaultHost }
    guard let key = PagePreference.normalizedHost(host)?.lowercased(), !key.isEmpty else { return nil }
    return key
  }
}

extension PagePreference.Permission {
  /// As stored (`SiteRecord`).
  public var storageName: String {
    switch self {
    case .deny: "deny"
    case .always: "always"
    case .ask: "ask"
    case .denyWithSound: "denyWithSound"
    }
  }

  public init?(storageName: String?) {
    guard let match = Self.allCases.first(where: { $0.storageName == storageName }) else { return nil }
    self = match
  }
}

public struct HistoryItemRecord: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
  public static let databaseTableName = "historyItem"
  public var id: Int64?
  public var url: String
  public var title: String?
  public var overriddenTitle: String?
  public var faviconURL: String?
  public var visitCountScore: Double
  public var visitCount: Int
  public var lastVisitAt: Date?

  public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

public struct HistoryVisitRecord: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
  public static let databaseTableName = "historyVisit"
  public var id: Int64?
  public var itemId: Int64
  public var visitedAt: Date
  public var title: String?
  public var score: Double
  public var workspaceId: String?
  public var tabId: String?
  /// The visit's own id, the same on every Mac (rows are numbered on each Mac). Empty until it's inserted: then the
  /// visit's url and time make it (`syncID`), so a visit two Macs both have (each imported the same history) is one visit.
  public var uuid: String = ""
  /// Live sync sent it, or it came from another Mac.
  public var synced = false

  public mutating func willInsert(_ db: Database) throws {
    guard uuid.isEmpty else { return }
    guard let url = try String.fetchOne(db, sql: "SELECT url FROM historyItem WHERE id = ?", arguments: [itemId]) else {
      uuid = UUID().uuidString
      return
    }
    var occurrence = 0
    repeat {
      uuid = Self.syncID(url: url, visitedAt: visitedAt, occurrence: occurrence)
      occurrence += 1
    } while try Self.filter(Column("uuid") == uuid).fetchCount(db) > 0
  }

  public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }

  /// A visit's id from its url and time (to the millisecond), the same on every Mac: a name-based UUID (SHA-1, RFC 4122
  /// version 5). `occurrence` tells apart visits of one url at the same millisecond.
  public static func syncID(url: String, visitedAt: Date, occurrence: Int = 0) -> String {
    let ms = milliseconds(visitedAt)
    var name = Array(visitNamespace) + Array("\(url)\n\(ms)".utf8)
    if occurrence > 0 { name += Array("\n\(occurrence)".utf8) }
    var bytes = Array(Insecure.SHA1.hash(data: name).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10],
                       bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString
  }

  /// A visit time to the millisecond, for its id. A time that isn't a number (NaN) counts as 0 and one past what 64 bits
  /// hold as the nearest end: converting it as it is would stop the app, wherever the visit came from (an import, a sync).
  static func milliseconds(_ date: Date) -> Int64 {
    let ms = (date.timeIntervalSince1970 * 1000).rounded()
    guard !ms.isNaN else { return 0 }
    if ms >= Double(Int64.max) { return .max }
    if ms <= Double(Int64.min) { return .min }
    return Int64(ms)
  }

  private static let visitNamespace: [UInt8] = {
    let u = UUID(uuidString: "6E3B5C1A-9F2D-4E7B-8A41-2C9D0F6B7E15")!.uuid
    return [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
  }()
}

public struct TagRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "tag"
  public var id: String
  public var name: String
  public var color: String
  public var sortKey: Double
  public init(id: String, name: String, color: String, sortKey: Double) {
    self.id = id; self.name = name; self.color = color; self.sortKey = sortKey
  }
}

public struct HistoryItemTagRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "historyItemTag"
  public var itemId: Int64
  public var tagId: String
}

/// One coalesced write (produced on the main actor from the change log, applied off-main): the rows of the items that
/// changed, and the ids of the ones that went.
public struct ChangeBatch: Sendable, Equatable {
  public var upsertWorkspaces: [WorkspaceRecord] = []
  public var deleteWorkspaceIds: [String] = []
  public var upsertTabs: [TabRecord] = []
  public var deleteTabIds: [String] = []
  public var upsertFolders: [FolderRecord] = []
  public var deleteFolderIds: [String] = []
  public var upsertDividers: [DividerRecord] = []
  public var deleteDividerIds: [String] = []
  public var upsertFavorites: [FavoriteRecord] = []
  public var deleteFavoriteIds: [String] = []
  public var upsertProfiles: [ProfileRecord] = []
  public var deleteProfileIds: [String] = []
  public var deletedProfiles: [DeletedProfileRecord] = []
  public var upsertSites: [SiteRecord] = []
  public var deleteSiteHosts: [String] = []
  public var upsertLinkRules: [LinkRuleRecord] = []
  public var deleteLinkRuleIds: [String] = []
  public var upsertTweaks: [TweakRecord] = []
  public var deleteTweakIds: [String] = []
  public var upsertDrawnSymbols: [DrawnSymbolRecord] = []
  public var deleteDrawnSymbolIds: [String] = []
  public var upsertBookmarks: [BookmarkRecord] = []
  public var deleteBookmarkIds: [String] = []
  public var upsertAgentThreads: [AgentThreadRecord] = []
  public var deleteAgentThreadIds: [String] = []
  public var upsertAgentThreadEvents: [AgentThreadEventRecord] = []
  public var deleteAgentThreadEventIds: [String] = []
  public var settings: [SettingRecord] = []
  public var appState: [AppStateRecord] = []
  /// When non-nil, replaces every row the library holds besides the workspaces' (`ModelChangeLog.touchLibrary`).
  public var libraryRows: LibraryRows?
  /// Live sync's state that changed with these items (`LiveSyncLedger`).
  public var live: LiveStateWrites?

  public struct LibraryRows: Sendable, Equatable {
    public var favorites: [FavoriteRecord]
    public var profiles: [ProfileRecord]
    public var deletedProfiles: [DeletedProfileRecord]
    public var sites: [SiteRecord]
    public var linkRules: [LinkRuleRecord]
    public var tweaks: [TweakRecord]
    public var drawnSymbols: [DrawnSymbolRecord]
    public var settings: [SettingRecord]

    public func replace(_ db: Database) throws {
      _ = try FavoriteRecord.deleteAll(db)
      _ = try ProfileRecord.deleteAll(db)
      _ = try DeletedProfileRecord.deleteAll(db)
      _ = try SiteRecord.deleteAll(db)
      _ = try LinkRuleRecord.deleteAll(db)
      _ = try TweakRecord.deleteAll(db)
      _ = try DrawnSymbolRecord.deleteAll(db)
      _ = try SettingRecord.deleteAll(db)
      for row in favorites { try row.insert(db) }
      for row in profiles { try row.insert(db) }
      for row in deletedProfiles { try row.insert(db) }
      for row in sites { try row.insert(db) }
      for row in linkRules { try row.insert(db) }
      for row in tweaks { try row.insert(db) }
      for row in drawnSymbols { try row.insert(db) }
      for row in settings { try row.insert(db) }
    }
  }

  public init() {}
  public var isEmpty: Bool { self == ChangeBatch() }

  /// Applies the batch in one transaction (deletes first so cascades never remove re-homed rows; a workspace's folders
  /// go with it, a folder's dividers with it).
  public func apply(_ db: Database) throws {
    for id in deleteWorkspaceIds { _ = try WorkspaceRecord.deleteOne(db, key: id) }
    for id in deleteTabIds { _ = try TabRecord.deleteOne(db, key: id) }
    for id in deleteFolderIds { _ = try FolderRecord.deleteOne(db, key: id) }
    for id in deleteDividerIds { _ = try DividerRecord.deleteOne(db, key: id) }
    for id in deleteFavoriteIds { _ = try FavoriteRecord.deleteOne(db, key: id) }
    for id in deleteProfileIds { _ = try ProfileRecord.deleteOne(db, key: id) }
    for host in deleteSiteHosts { _ = try SiteRecord.deleteOne(db, key: host) }
    for id in deleteLinkRuleIds { _ = try LinkRuleRecord.deleteOne(db, key: id) }
    for id in deleteTweakIds { _ = try TweakRecord.deleteOne(db, key: id) }
    for id in deleteDrawnSymbolIds { _ = try DrawnSymbolRecord.deleteOne(db, key: id) }
    for id in deleteBookmarkIds { _ = try BookmarkRecord.deleteOne(db, key: id) }
    for id in deleteAgentThreadEventIds { _ = try AgentThreadEventRecord.deleteOne(db, key: id) }
    for id in deleteAgentThreadIds {
      _ = try AgentThreadRecord.deleteOne(db, key: id)
      // Its run's journal goes with it, and its cut runs' records and written steps.
      for table in AgentTables.byThread {
        try db.execute(sql: "DELETE FROM \(table) WHERE threadId = ?", arguments: [id])
      }
    }
    for ws in upsertWorkspaces { try ws.upsert(db) }
    for tab in upsertTabs { try tab.upsert(db) }
    for folder in upsertFolders { try folder.upsert(db) }
    for divider in upsertDividers { try divider.upsert(db) }
    for favorite in upsertFavorites { try favorite.upsert(db) }
    for profile in upsertProfiles { try profile.upsert(db) }
    for profile in deletedProfiles { try profile.upsert(db) }
    for site in upsertSites { try site.upsert(db) }
    for rule in upsertLinkRules { try rule.upsert(db) }
    for tweak in upsertTweaks { try tweak.upsert(db) }
    for symbol in upsertDrawnSymbols { try symbol.upsert(db) }
    for bookmark in upsertBookmarks { try bookmark.upsert(db) }
    for thread in upsertAgentThreads { try thread.upsert(db) }
    // After their threads: an event's thread row is there first.
    for event in upsertAgentThreadEvents { try event.upsert(db) }
    for setting in settings { try setting.upsert(db) }
    for s in appState { try s.upsert(db) }
    try libraryRows?.replace(db)
    try live?.apply(db)
  }
}

/// This Mac's own state, kept in `appState` (the library's settings are in `setting`, `SettingKey`).
public enum AppStateKey {
  public static let currentWorkspaceId = "currentWorkspaceId"
  /// The id an incognito External links workspace got when External links went into Junk drawer
  /// (`SessionStore.mergeLegacyExternalLinks`): a window saved on External links reopens on it.
  public static let legacyExternalLinksPrivateId = "legacyExternalLinks.privateWorkspaceId"
  public static let didSeedDefaultWorkspace = "didSeedDefaultWorkspace"
  /// Set once this Mac's data has been put right for the Pinned section (`BrowserActions.repairPinnedSections`).
  public static let didMigratePinnedSection = "didMigrateLockedSection"
  /// Set once this Mac's tags have been put on Shelves (`TagShelves`, `AppServices.settleTagShelves`).
  public static let didShelveTags = "didShelveTags"
}

/// A favorite (`BrowserLibrary.favorites(in:)`): favorites belong to no workspace, so they have no `tab` row. In its set's
/// order (`sortKey`).
public struct FavoriteRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "favorite"
  public var id: String
  /// `FavoriteScope.storageKey`: nil for the shared set, else the id of the profile whose set it is in.
  public var scope: String?
  public var sortKey: Double
  public var url: String?
  public var title: String?
  public var overriddenTitle: String?
  public var faviconURL: String?
  public var lastAccessed: Date?
  public var createdAt: Date
  /// `FavoriteOrigin`: the workspace it was pinned from and the page it followed there; a subpage's parent and the subpage
  /// it followed.
  public var originWorkspaceId: String?
  public var originPreviousTabId: String?
  public var originParentTabId: String?
  public var originPreviousSiblingId: String?
  /// A pinned page keeps its lock (and pinned URL) for when it's unpinned.
  public var pinned: Bool
  public var pinnedURL: String?
  public var dewAgentReport: String?
  /// `BrowserTab.overriddenTitleAddress` and `overriddenTitleFromVisit` (`v17-tab-title-from-visit`).
  public var overriddenTitleAddress: String? = nil
  public var overriddenTitleFromVisit: Bool = false

  public init(id: String, scope: String? = nil, sortKey: Double = 0, url: String?, title: String?, overriddenTitle: String? = nil,
              faviconURL: String? = nil, lastAccessed: Date? = nil, createdAt: Date, originWorkspaceId: String? = nil,
              originPreviousTabId: String? = nil, originParentTabId: String? = nil, originPreviousSiblingId: String? = nil,
              pinned: Bool = false, pinnedURL: String? = nil, dewAgentReport: String? = nil, overriddenTitleAddress: String? = nil,
              overriddenTitleFromVisit: Bool = false) {
    self.id = id; self.scope = scope; self.sortKey = sortKey; self.url = url; self.title = title; self.overriddenTitle = overriddenTitle
    self.faviconURL = faviconURL; self.lastAccessed = lastAccessed; self.createdAt = createdAt
    self.originWorkspaceId = originWorkspaceId; self.originPreviousTabId = originPreviousTabId
    self.originParentTabId = originParentTabId; self.originPreviousSiblingId = originPreviousSiblingId
    self.pinned = pinned; self.pinnedURL = pinnedURL; self.dewAgentReport = dewAgentReport
    self.overriddenTitleAddress = overriddenTitleAddress; self.overriddenTitleFromVisit = overriddenTitleFromVisit
  }
}
