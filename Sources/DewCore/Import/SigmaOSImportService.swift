import Foundation
import GRDB

/// Maps a `SigmaOSSnapshot` (a SigmaOS Core Data store) into Dew's model + history.
///
/// Best-effort and idempotent: UUIDs are preserved, workspaces/tabs that already exist are skipped, and history visits
/// already here aren't added again, so a re-run doesn't duplicate. The special "Shared with me" workspace is imported only when it
/// has pages (as Dew's inbox). Cookies are handled separately (engine `setCookies`).
@MainActor
public struct SigmaOSImportService {
  /// What an import brings (setup's rows tick them apart): the workspaces with their pages and SigmaOS's site settings,
  /// its tags as Shelves, its history.
  public struct Parts: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let workspaces = Parts(rawValue: 1 << 0)
    public static let tags = Parts(rawValue: 1 << 1)
    public static let history = Parts(rawValue: 1 << 2)
    public static let all: Parts = [.workspaces, .tags, .history]

    /// What an import of the `ticked` kinds brings (`session`: workspaces, `bookmarks`: tags, `history`), plus every part
    /// whose kind counted none: it still runs, so a store's site settings and link rules (with the workspaces part) come
    /// over even when it has no pages to tick.
    public static func forImport(ticked: Set<ImportDataType>, counts: [ImportDataType: Int]) -> Parts {
      let kinds: [(ImportDataType, Parts)] = [(.session, .workspaces), (.bookmarks, .tags), (.history, .history)]
      var parts: Parts = []
      for (type, part) in kinds where ticked.contains(type) || counts[type] == 0 { parts.insert(part) }
      return parts
    }
  }

  public struct Summary: Equatable, Sendable {
    public var workspaces = 0
    public var archivedWorkspaces = 0
    public var tabs = 0
    /// Of `tabs`: pinned, and opened as Side Pages.
    public var pinnedPages = 0
    public var sidePages = 0
    /// Shelves its tags made or added to.
    public var shelves = 0
    public var historyItems = 0
    public var visits = 0
    public var pagePreferences = 0
    public var skippedExisting = 0
    /// Where SigmaOS had its extensions on and pinned, for this Mac's extensions to take
    /// (`ExtensionsModel.takeSigmaOSPlaces`): with the workspaces, under the ids this import gave them.
    public var extensions = SigmaOSExtensionPlaces()
  }

  public let library: BrowserLibrary
  public let database: AppDatabase

  public init(library: BrowserLibrary, database: AppDatabase) {
    self.library = library
    self.database = database
  }

  /// A SigmaOS workspace's pages not already here, in its order, with their subpages under them (not yet in a
  /// workspace).
  private static func tabs(of lw: SigmaOSWorkspace, skipping existing: Set<UUID>) -> (all: [BrowserTab], byID: [UUID: BrowserTab]) {
    var all: [BrowserTab] = []
    var byID: [UUID: BrowserTab] = [:]
    for lt in lw.tabs where !existing.contains(lt.id) {
      let tab = BrowserTab(id: lt.id, url: lt.url.flatMap(URL.init(string:)), title: lt.title)
      tab.overriddenTitle = lt.overriddenTitle
      tab.faviconURL = lt.faviconURL.flatMap(URL.init(string:))
      tab.displayInSideView = lt.displayInSideView
      // A side page comes unpinned (`PinnedSection.canPin`).
      tab.pinned = lt.pinned && !lt.displayInSideView
      tab.pinnedURL = tab.pinned ? lt.pinnedURL.flatMap(URL.init(string:)) : nil
      tab.collapseChildren = lt.collapseChildren
      tab.parent = lt.parentID.flatMap { byID[$0] }
      byID[lt.id] = tab
      all.append(tab)
    }
    return (all, byID)
  }

  /// SigmaOS's quick workspaces are ordinary workspaces now, except an unused one no site names: the "+" a window was
  /// left on, which goes.
  nonisolated static func dropsUnusedQuickWorkspace(_ lw: SigmaOSWorkspace, snapshot: SigmaOSSnapshot) -> Bool {
    lw.autoClosing && !lw.isPrivate && !lw.isArchived && lw.tabs.allSatisfy { ($0.url ?? "").hasPrefix(BrowserTab.newPageURLPrefix) }
      && !snapshot.pagePreferences.contains { $0.openIn == lw.id.uuidString }
  }

  /// Applies the snapshot. `parts`: what to bring (all of it by default).
  @discardableResult
  public func apply(_ snapshot: SigmaOSSnapshot, parts: Parts = .all) throws -> Summary {
    var summary = Summary()

    let existingTabIDs = Set(library.allTabs.map(\.id) + library.archivedWorkspaces.flatMap(\.tabs).map(\.id) + library.allFavorites.map(\.id))
    // Where SigmaOS's Shared with me went: Junk drawer, or the id an incognito one got (for the window it was left on).
    var sharedWithMeWentTo = Workspace.quickWorkspaceId
    // The workspaces this import made, with their extension places (`extensionPlaces` adds the ones already here).
    var extensionPlaces: [SigmaOSExtensionPlaces.Workspace] = []
    for lw in parts.contains(.workspaces) ? snapshot.workspaces : [] {
      // SigmaOS's Shared with me: its pages go to the top of Junk drawer, where links from other apps land. An
      // incognito one (it can't go there) comes in as an ordinary incognito workspace, below.
      if lw.isSharedWithMe, !lw.isPrivate {
        // Empty and not the one SigmaOS was left on: nothing to bring. Left on it: Junk drawer is made to open on.
        guard !lw.tabs.isEmpty || snapshot.currentWorkspaceID == lw.id else { continue }
        let quick = library.ensureQuick()
        let pages = Self.tabs(of: lw, skipping: existingTabIDs)
        let kept = pages.all.filter { !$0.isFreshNewPage }
        quick.insertIntoTabs(kept, at: 0)
        summary.sidePages += kept.filter(\.displayInSideView).count
        // Its panes only when Junk drawer shows none; a Side page only beside the main page it's attached to.
        if quick.primaryTab == nil, quick.secondaryTab == nil {
          let main = lw.primaryTabID.flatMap { pages.byID[$0] }.flatMap { $0.workspace === quick ? $0 : nil }
          quick.primaryTab = main
          quick.secondaryTab = lw.secondaryTabID.flatMap { pages.byID[$0] }.flatMap { side in
            side.workspace === quick && (quick.attachedMain(of: side).map { $0 === main } ?? true) ? side : nil
          }
        }
        summary.tabs += kept.count
        continue
      }
      if library.workspace(withID: lw.id) != nil { summary.skippedExisting += 1; continue }
      if lw.isSharedWithMe && lw.tabs.isEmpty { continue }
      if Self.dropsUnusedQuickWorkspace(lw, snapshot: snapshot) { continue }
      // An incognito Shared with me gets an id of its own: External links' old one means Junk drawer now.
      let ws = Workspace(id: lw.isSharedWithMe ? UUID() : lw.id, title: lw.title, icon: lw.icon)
      if lw.isSharedWithMe { sharedWithMeWentTo = ws.id }
      ws.iconURL = lw.iconURL.flatMap(URL.init(string:))
      ws.isPrivate = lw.isPrivate
      // A SigmaOS workspace with cookies of its own (`separateCookies`): a profile of its own, keyed by the workspace's id (its Chromium profile's).
      if !lw.isPrivate && lw.separateCookies { ws.profileID = ws.id }
      ws.closesWhenEmpty = lw.autoClosing && lw.isPrivate
      ws.showBadge = lw.showBadge
      extensionPlaces.append(.init(id: ws.id, active: lw.activeExtensionIDs, pinned: lw.pinnedExtensionIDs))
      if lw.isArchived {
        library.addToArchivedWorkspaces(ws)
        ws.archivedTimestamp = lw.archivedTimestamp ?? Date()
        summary.archivedWorkspaces += 1
      } else {
        library.insertIntoWorkspaces(ws, at: CreateWorkspaceUseCase.insertionIndex(in: library))
        summary.workspaces += 1
      }
      let pages = Self.tabs(of: lw, skipping: existingTabIDs)
      for tab in pages.all { ws.addToTabs(tab) }
      summary.tabs += pages.all.count
      summary.pinnedPages += pages.all.filter(\.pinned).count
      summary.sidePages += pages.all.filter(\.displayInSideView).count
      ws.primaryTab = lw.primaryTabID.flatMap { pages.byID[$0] }
      ws.secondaryTab = lw.secondaryTabID.flatMap { pages.byID[$0] }
    }
    summary.extensions = Self.extensionPlaces(snapshot, made: extensionPlaces, in: library)
    // SigmaOS left on Shared with me: where its pages went.
    if parts.contains(.workspaces), let saved = snapshot.currentWorkspaceID, case let currentID = saved == SigmaOSWorkspace.sharedWithMeID ? sharedWithMeWentTo : saved,
       let current = library.workspaces.first(where: { $0.id == currentID }),
       library.currentWorkspace == nil || library.currentWorkspace?.tabs.isEmpty == true {
      library.currentWorkspace = current
    }

    for lp in parts.contains(.workspaces) ? snapshot.pagePreferences : [] {
      guard let host = lp.host else {
        // The default row (Settings › Pages & Links, Websites › Default), unless it was already changed here.
        let current = library.defaultPagePreference
        guard SitePreferenceRules.matchesDefault(current, defaultPreference: current) else { continue }
        Self.applyDefault(lp, to: current)
        continue
      }
      if library.pagePreferences.contains(where: { PagePreference.normalizedHost($0.host) == PagePreference.normalizedHost(host) }) { continue }
      let p = PagePreference(id: lp.id ?? UUID(), host: host)
      p.camera = lp.camera.flatMap(PagePreference.Permission.init(rawValue:))
      p.microphone = lp.microphone.flatMap(PagePreference.Permission.init(rawValue:))
      p.location = lp.location.flatMap(PagePreference.Permission.init(rawValue:))
      p.notifications = lp.notifications.flatMap(PagePreference.Permission.init(rawValue:))
      p.autoPlay = lp.autoplay.flatMap(PagePreference.Permission.init(rawValue:))
      p.adBlockSetting = lp.adBlocker.map { $0 == 1 ? .on : .off }
      p.zoomFactor = lp.zoomFactor
      p.userAgent = lp.userAgent
      p.openInWorkspace = PagePreference.OpenInWorkspace(stringValue: lp.openIn)
      library.addPagePreference(p)
      summary.pagePreferences += 1
    }
    // SigmaOS's "Add to workspace" rows become "always open in" rules, and its "Preview links" switch the preview mode.
    if parts.contains(.workspaces) {
      library.adoptLegacyLinkRules()
      if library.defaultPagePreference.popOutSetting == .off, library.linkPreviewMode == .always { library.linkPreviewMode = .never }
    }

    let history = snapshot.history
    let tags = snapshot.tags
    let counts = try database.writer.write { db -> (Int, Int) in
      var items = 0, visits = 0
      let now = Date()
      for h in parts.contains(.history) ? history : [] {
        let stored = try HistoryItemRecord.filter(Column("url") == h.url).fetchOne(db)
        var item = stored
          ?? HistoryItemRecord(id: nil, url: h.url, title: nil, overriddenTitle: nil, faviconURL: nil, visitCountScore: 0, visitCount: 0, lastVisitAt: nil)
        // The visits to bring: a time a corrupt store can't have is left out, and so is a visit already here (the same
        // history brought before: the cloud session after the local store or the other way round, an import run again).
        var known = Set<String>()
        if let id = stored?.id {
          let rows = try Row.fetchCursor(db, sql: "SELECT visitedAt FROM historyVisit WHERE itemId = ?", arguments: [id])
          while let row = try rows.next() { known.insert(BrowserImportApplier.visitKey(h.url, stored: row["visitedAt"])) }
        }
        let timed = h.visits.map { (visit: $0, time: $0.time ?? h.lastVisitTime ?? now) }
          .filter { BrowserImportApplier.isPlausibleVisitDate($0.time, now: now) }
        let fresh = timed.filter { !known.contains(BrowserImportApplier.visitKey(h.url, $0.time)) }
        // The counts come with the visits: an item seen before adds only the new visits' share of them, and nothing when
        // it brings no visits (the store's visits unreadable): its counts can't be told apart from the ones already here.
        let share = stored == nil ? 1 : (h.visits.isEmpty ? 0 : Double(fresh.count) / Double(h.visits.count))
        item.overriddenTitle = item.overriddenTitle ?? h.overriddenTitle
        item.faviconURL = item.faviconURL ?? h.faviconURL
        item.title = item.title ?? h.visits.last(where: { $0.title?.isEmpty == false })?.title
        item.visitCountScore += h.visitCountScore * share
        item.visitCount += Int((Double(h.visitCount) * share).rounded())
        let lastVisit = h.lastVisitTime.flatMap { BrowserImportApplier.isPlausibleVisitDate($0, now: now) ? $0 : nil }
        if let lastVisit { item.lastVisitAt = max(item.lastVisitAt ?? .distantPast, lastVisit) }
        try item.save(db)
        items += 1
        for v in fresh {
          var visit = HistoryVisitRecord(id: nil, itemId: item.id!, visitedAt: v.time, title: v.visit.title, score: v.visit.score,
                                         workspaceId: nil, tabId: nil)
          try visit.insert(db)
          visits += 1
        }
      }
      return (items, visits)
    }
    summary.historyItems = counts.0
    summary.visits = counts.1
    // Its tags go on Shelves, as this Mac's own did (`TagShelves`), in the old order (the reader's).
    if parts.contains(.tags) { summary.shelves = library.shelveTags(Self.tagShelfSource(tags: tags, history: history)).shelves }
    return summary
  }

  /// SigmaOS's extension places (`Summary.extensions`): `made`, the workspaces this import made, then each one an
  /// earlier import made that's still here under its SigmaOS id (archived too). Not SigmaOS's Shared with me: its pages
  /// went to Junk drawer, or, incognito, to a workspace with a new id each time.
  public static func extensionPlaces(_ snapshot: SigmaOSSnapshot, made: [SigmaOSExtensionPlaces.Workspace] = [],
                                     in library: BrowserLibrary) -> SigmaOSExtensionPlaces {
    var workspaces = made
    let madeIDs = Set(made.map(\.id))
    for lw in snapshot.workspaces where !lw.isSharedWithMe && !madeIDs.contains(lw.id) && library.workspace(withID: lw.id) != nil {
      workspaces.append(.init(id: lw.id, active: lw.activeExtensionIDs, pinned: lw.pinnedExtensionIDs, made: false))
    }
    return SigmaOSExtensionPlaces(globalActive: snapshot.globalActiveExtensionIDs, globalPinned: snapshot.globalPinnedExtensionIDs,
                                  workspaces: workspaces)
  }

  /// SigmaOS's tags and tagged pages for `BrowserLibrary.shelveTags`.
  nonisolated static func tagShelfSource(tags: [SigmaOSTag], history: [SigmaOSHistoryItem]) -> TagShelves.Source {
    let known = Set(tags.map(\.id))
    return TagShelves.Source(
      tags: tags.enumerated().map { index, tag in
        TagShelves.Tag(id: tag.id.uuidString, name: tag.name ?? "Tag", color: tag.color ?? "quick", sortKey: Double(index))
      },
      pages: history.compactMap { h in
        let tagIDs = h.tagIDs.filter(known.contains).map(\.uuidString)
        guard !tagIDs.isEmpty else { return nil }
        let title = h.overriddenTitle ?? h.visits.last(where: { $0.title?.isEmpty == false })?.title ?? ""
        return TagShelves.Page(url: h.url, title: title, keepsTitle: h.overriddenTitle != nil, lastVisit: h.lastVisitTime, tagIDs: tagIDs)
      })
  }

  /// The imported default row onto the library's: the settings it sets replace the base defaults, the ones it leaves
  /// unset ("inherit", i.e. the base default) stay.
  private static func applyDefault(_ lp: SigmaOSPagePreference, to p: PagePreference) {
    if let v = lp.camera.flatMap(PagePreference.Permission.init(rawValue:)) { p.camera = v }
    if let v = lp.microphone.flatMap(PagePreference.Permission.init(rawValue:)) { p.microphone = v }
    if let v = lp.location.flatMap(PagePreference.Permission.init(rawValue:)) { p.location = v }
    if let v = lp.notifications.flatMap(PagePreference.Permission.init(rawValue:)) { p.notifications = v }
    if let v = lp.autoplay.flatMap(PagePreference.Permission.init(rawValue:)) { p.autoPlay = v }
    if let v = lp.adBlocker { p.adBlockSetting = v == 1 ? .on : .off }
    if let v = lp.popOutsEnabled { p.popOutSetting = v ? .on : .off }
    if let v = lp.zoomFactor { p.zoomFactor = v }
    if let v = lp.userAgent { p.userAgent = v }
    if let v = PagePreference.OpenInWorkspace(stringValue: lp.openIn) { p.openInWorkspace = v }
  }
}

/// Where SigmaOS had its extensions on and pinned (its `UserData`'s and each workspace's active and pinned lists), as an
/// import brings them (`SigmaOSImportService.extensionPlaces`): each workspace under the id it has in Dew, the ones this
/// import made and the ones an earlier import made (`made` false). SigmaOS kept the ids Chrome gives (a Web Store
/// extension's, the same in Dew; an unpacked one's from its key or its folder). SigmaOS's rule, as Dew's: one on
/// everywhere is pinned in the everywhere list, else in the workspace's; one pinned everywhere showed pinned in every
/// workspace it was on in.
public struct SigmaOSExtensionPlaces: Equatable, Sendable {
  public struct Workspace: Equatable, Sendable {
    public var id: UUID
    public var active: [String]
    public var pinned: [String]
    /// Made by this import; false for one an earlier import made, found again by its id.
    public var made: Bool

    public init(id: UUID, active: [String], pinned: [String], made: Bool = true) {
      self.id = id
      self.active = active
      self.pinned = pinned
      self.made = made
    }
  }

  public var globalActive: [String]
  public var globalPinned: [String]
  public var workspaces: [Workspace]

  public init(globalActive: [String] = [], globalPinned: [String] = [], workspaces: [Workspace] = []) {
    self.globalActive = globalActive
    self.globalPinned = globalPinned
    self.workspaces = workspaces
  }

  /// No extension in it (workspaces without any).
  public var isEmpty: Bool {
    globalActive.isEmpty && globalPinned.isEmpty && workspaces.allSatisfy { $0.active.isEmpty && $0.pinned.isEmpty }
  }

  /// Every extension it names.
  public var ids: Set<String> {
    Set(globalActive + globalPinned + workspaces.flatMap { $0.active + $0.pinned })
  }

  /// Only the workspaces this import made (the global lists with them).
  public var madeNow: SigmaOSExtensionPlaces {
    SigmaOSExtensionPlaces(globalActive: globalActive, globalPinned: globalPinned, workspaces: workspaces.filter(\.made))
  }

  /// Only what names `ids` (`keep`), or all but it.
  public func filtered(_ ids: Set<String>, keep: Bool = true) -> SigmaOSExtensionPlaces {
    func pick(_ list: [String]) -> [String] { list.filter { ids.contains($0) == keep } }
    return SigmaOSExtensionPlaces(globalActive: pick(globalActive), globalPinned: pick(globalPinned), workspaces: workspaces.map {
      Workspace(id: $0.id, active: pick($0.active), pinned: pick($0.pinned), made: $0.made)
    })
  }

  /// `other`'s added: its lists after these, a workspace in both once.
  public func merging(_ other: SigmaOSExtensionPlaces) -> SigmaOSExtensionPlaces {
    func add(_ a: [String], _ b: [String]) -> [String] { a + b.filter { !a.contains($0) } }
    var result = SigmaOSExtensionPlaces(globalActive: add(globalActive, other.globalActive), globalPinned: add(globalPinned, other.globalPinned),
                                        workspaces: workspaces)
    for place in other.workspaces {
      if let i = result.workspaces.firstIndex(where: { $0.id == place.id }) {
        result.workspaces[i].active = add(result.workspaces[i].active, place.active)
        result.workspaces[i].pinned = add(result.workspaces[i].pinned, place.pinned)
      } else {
        result.workspaces.append(place)
      }
    }
    return result
  }
}
