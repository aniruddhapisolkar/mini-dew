import Foundation

/// New-tab setup and positioning (tabs are plain in-memory objects).
@MainActor
public struct CreateTabUseCase {
  public init() {}

  /// Where a new page that isn't a subpage goes in its list.
  public enum Placement: Sendable {
    /// After the page it was opened from (`belowTab`, else the page shown in its section) and that page's subpages.
    /// From a page above the hairline (`PinnedSection`), or with no opener in its section: `sectionEdge`, since a new
    /// page isn't pinned.
    case nextToOpener
    /// The section's configured new-page edge (`newPagePosition`, Settings › Pages & Links › "Open new pages at"):
    /// `.top` is first under the hairline in Main / first in Side; `.bottom` is last in Main / last in Side.
    case sectionEdge
    /// Always the first place of its list, right under the New Page button: in Main the first under the hairline, in
    /// the split screen the first side page.
    case sectionTop
    /// After the workspace's last page (a New Page made for a folder, which then goes to that folder's end).
    case end
  }

  public struct Request {
    public var workspace: Workspace
    public var url: URL
    public var title: String
    public var overriddenTitle: String?
    public var displayInSideView: Bool
    public var parent: BrowserTab?
    public var placement: Placement
    /// Settings › Pages & Links › "Open new pages at": where `.sectionEdge` (and `.nextToOpener` fallbacks) land.
    public var newPagePosition: NewPagePosition
    /// "Keep pinned pages on top" (with Classic sidebar on, `PinnedSection.isEnabled` false).
    public var orderedPinnedTabList: Bool
    /// The previously created tab and the tab it was created under (chains sibling tabs under one parent).
    public var lastCreated: BrowserTab?
    public var lastCreatedBy: BrowserTab?
    /// The workspace's entries as they are now (`FolderLayout.entries(of:)`), when the caller has them: a Main page put
    /// `.sectionTop` finds the hairline in them rather than walking the pages again.
    var layout: [FolderLayout.Entry]?

    public init(workspace: Workspace, url: URL, title: String = "", overriddenTitle: String? = nil,
                displayInSideView: Bool = false, parent: BrowserTab? = nil,
                placement: Placement = .nextToOpener, newPagePosition: NewPagePosition = .top,
                orderedPinnedTabList: Bool = false,
                lastCreated: BrowserTab? = nil, lastCreatedBy: BrowserTab? = nil) {
      self.workspace = workspace; self.url = url; self.title = title; self.overriddenTitle = overriddenTitle
      self.displayInSideView = displayInSideView; self.parent = parent
      self.placement = placement; self.newPagePosition = newPagePosition; self.orderedPinnedTabList = orderedPinnedTabList
      self.lastCreated = lastCreated; self.lastCreatedBy = lastCreatedBy
    }
  }

  /// Creates and positions the tab in its workspace.
  @discardableResult
  public func execute(_ request: Request) -> BrowserTab {
    let newTab = BrowserTab(url: request.url, title: request.title)
    newTab.overriddenTitle = request.overriddenTitle
    newTab.displayInSideView = request.displayInSideView

    var belowTab: BrowserTab? = request.parent
    if let parent = request.parent {
      newTab.parent = parent
      var rootParent = parent
      while let grandparent = rootParent.parent { rootParent = grandparent }

      if rootParent == belowTab {
        belowTab = nil
      } else if request.lastCreatedBy == belowTab, let lastCreated = request.lastCreated, lastCreated.parent === rootParent,
                lastCreated.workspace === request.workspace, !lastCreated.liveState.pendingDeletion,
                lastCreated.displayInSideView == request.displayInSideView {
        // After the page it opened last, while that one is still a subpage of the same page (not moved under another
        // page, made a page of its own or closed since): else right after the page it's opened from.
        belowTab = lastCreated
      }

      newTab.parent = rootParent
    }

    let index = Self.insertionIndex(for: newTab, in: request.workspace, belowTab: belowTab, placement: request.placement,
                                    newPagePosition: request.newPagePosition,
                                    orderedPinnedTabList: request.orderedPinnedTabList, layout: request.layout)
    request.workspace.insertIntoTabs(newTab, at: index)
    return newTab
  }

  /// Resolves `.nextToOpener` when its opener can't hold the new page next to it (above the hairline, in another
  /// section/workspace, or none): falls back to `.sectionEdge`, since a new page isn't pinned.
  static func effectivePlacement(for newTab: BrowserTab, in workspace: Workspace, belowTab: BrowserTab?,
                                 placement: Placement) -> Placement {
    guard placement == .nextToOpener, newTab.parent == nil else { return placement }
    let opener = belowTab ?? (newTab.displayInSideView ? workspace.secondaryTab : workspace.primaryTab)
    guard let opener, opener.workspace === workspace, opener.displayInSideView == newTab.displayInSideView else {
      return .sectionEdge
    }
    if !newTab.displayInSideView, PinnedSection.contains(opener) { return .sectionEdge }
    return .nextToOpener
  }

  /// Index at which a freshly created `newTab` (parent already set, not yet in the list) is inserted.
  public static func insertionIndex(for newTab: BrowserTab, in workspace: Workspace, belowTab: BrowserTab?,
                                    placement: Placement = .nextToOpener, newPagePosition: NewPagePosition = .top,
                                    orderedPinnedTabList: Bool = false) -> Int {
    insertionIndex(for: newTab, in: workspace, belowTab: belowTab, placement: placement, newPagePosition: newPagePosition,
                   orderedPinnedTabList: orderedPinnedTabList, layout: nil)
  }

  /// `insertionIndex`, `.sectionTop` in Main finding the hairline in `layout` when given (`Request.layout`).
  static func insertionIndex(for newTab: BrowserTab, in workspace: Workspace, belowTab: BrowserTab?, placement: Placement,
                             newPagePosition: NewPagePosition, orderedPinnedTabList: Bool,
                             layout: [FolderLayout.Entry]?) -> Int {
    guard PinnedSection.isEnabled else {
      return classicSidebarIndex(for: newTab, in: workspace, belowTab: belowTab, createLastTab: placement != .nextToOpener,
                            orderedPinnedTabList: orderedPinnedTabList)
    }
    var index: Int
    let tabsArray = workspace.tabsArray
    if let parent = newTab.parent {
      if let belowTab, let rootIndex = tabsArray.firstIndex(of: belowTab) {
        index = rootIndex + 1
      } else if tabsArray.contains(parent), let end = tabsArray.firstIndex(of: workspace.runEnd(of: parent, excluding: newTab)) {
        // After its run's last page (by identity: a count from the parent's index assumed nothing else sat in it).
        index = end + 1
      } else {
        index = 0
      }
    } else {
      let opener = belowTab ?? (newTab.displayInSideView ? workspace.secondaryTab : workspace.primaryTab)
      let effective = effectivePlacement(for: newTab, in: workspace, belowTab: belowTab, placement: placement)
      switch effective {
      case .sectionTop:
        if let layout, !newTab.displayInSideView {
          index = PinnedSection.boundaryIndex(in: workspace, entries: layout)
        } else {
          index = sectionTopIndex(inSide: newTab.displayInSideView, in: workspace)
        }
      case .sectionEdge:
        index = sectionEdgeIndex(inSide: newTab.displayInSideView, position: newPagePosition, in: workspace)
      case .nextToOpener, .end:
        var rootTab: BrowserTab? = effective == .end ? tabsArray.last : opener
        while let parent = rootTab?.parent { rootTab = parent }
        if let rootTab, tabsArray.contains(rootTab), let end = tabsArray.firstIndex(of: workspace.runEnd(of: rootTab)) {
          index = end + 1
        } else {
          index = 0
        }
      }
    }
    return min(index, tabsArray.count)
  }

  /// The configured edge of Main or Side (`newPagePosition`), where a new page goes with the Pinned section on:
  /// `.top` is first under the hairline in Main / before the first side page in Side; `.bottom` is right after the
  /// last page of that section (and its subpages). Leaving out `excluded` (a page being moved, `BrowserActions.newPage`).
  static func sectionEdgeIndex(inSide: Bool, position: NewPagePosition, in workspace: Workspace,
                               excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Int {
    switch position {
    case .top:
      return sectionTopIndex(inSide: inSide, in: workspace, excluding: excluded)
    case .bottom:
      return sectionBottomIndex(inSide: inSide, in: workspace, excluding: excluded)
    }
  }

  /// The top of Main or Side, where a new page goes with the Pinned section on: first under the hairline in Main;
  /// right under the New Side Page button in Side, before its first page (the split screen has no line), else at the
  /// list's end. Leaving out `excluded` (a page being put back, `Workspace.put`).
  static func sectionTopIndex(inSide: Bool, in workspace: Workspace,
                              excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Int {
    let tabsArray = workspace.tabsArray
    guard inSide else { return PinnedSection.boundaryIndex(in: workspace, excluding: excluded) }
    let side = tabsArray.indices.filter { tabsArray[$0].displayInSideView && !excluded(tabsArray[$0]) }
    return side.first ?? tabsArray.count
  }

  /// The bottom of Main or Side, where a new page goes when "Open new pages at" is Bottom: right after the last page
  /// of that section (including its subpages), else at the list's end.
  static func sectionBottomIndex(inSide: Bool, in workspace: Workspace,
                                 excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Int {
    let tabsArray = workspace.tabsArray
    if inSide {
      let side = tabsArray.indices.filter { tabsArray[$0].displayInSideView && !excluded(tabsArray[$0]) }
      return side.last.map { $0 + 1 } ?? tabsArray.count
    }
    let entries = FolderLayout.entries(of: workspace, excluding: excluded)
    if let last = entries.last(where: { !$0.families.isEmpty })?.families.last?.tabs.last,
       let index = tabsArray.firstIndex(where: { $0 === last }) {
      return index + 1
    }
    return tabsArray.count
  }

  /// Where a new page goes with Classic sidebar on, as before the Pinned section: a New Page (`createLastTab`) after the
  /// workspace's last page, any other after the page it was opened from, or after the last pinned page when it's
  /// pinned and "Keep pinned pages on top" is on.
  static func classicSidebarIndex(for newTab: BrowserTab, in workspace: Workspace, belowTab: BrowserTab?, createLastTab: Bool,
                             orderedPinnedTabList: Bool) -> Int {
    var index: Int
    let tabsArray = workspace.tabsArray
    if let parent = newTab.parent {
      if let belowTab,
         let rootTab = belowTab.pinned && orderedPinnedTabList
          ? tabsArray.last(where: { $0.parent == belowTab.parent && $0.pinned })
          : belowTab,
         let rootIndex = tabsArray.firstIndex(of: rootTab) {
        index = rootIndex + 1
      } else if tabsArray.contains(parent), let end = tabsArray.firstIndex(of: workspace.runEnd(of: parent, excluding: newTab)) {
        // After its run's last page (by identity: a count from the parent's index assumed nothing else sat in it).
        index = end + 1
      } else {
        index = 0
      }
    } else if createLastTab {
      index = tabsArray.count
    } else if let topTab = belowTab ?? workspace.primaryTab {
      var rootTab: BrowserTab? = topTab.pinned && orderedPinnedTabList
        ? tabsArray.last { $0.parent == nil && $0.pinned }
        : topTab
      while let parent = rootTab?.parent { rootTab = parent }
      if let rootTab, tabsArray.contains(rootTab), let end = tabsArray.firstIndex(of: workspace.runEnd(of: rootTab)) {
        index = end + 1
      } else {
        index = 0
      }
    } else {
      index = 0
    }
    return min(index, tabsArray.count)
  }
}

/// Workspace creation and positioning (after the last regular visible workspace).
@MainActor
public struct CreateWorkspaceUseCase {
  public init() {}

  public struct Request {
    public var library: BrowserLibrary
    public var title: String
    public var tabs: [BrowserTab]
    public var icon: String
    public var iconURL: URL?
    /// A profile of its own (keyed by the workspace's id) instead of the default one.
    public var ownProfile: Bool
    /// Its profile; nil: the default one (`BrowserLibrary.defaultProfileID`). `BrowserProfile.personalID` for Personal.
    public var profileID: UUID?
    public var isPrivate: Bool
    /// Incognito only: it closes once its last page goes (`Workspace.closesWhenEmpty`).
    public var closesWhenEmpty: Bool
    public init(library: BrowserLibrary, title: String, tabs: [BrowserTab] = [], icon: String, iconURL: URL? = nil,
                ownProfile: Bool = false, profileID: UUID? = nil, isPrivate: Bool = false, closesWhenEmpty: Bool = false) {
      self.library = library; self.title = title; self.tabs = tabs; self.icon = icon; self.iconURL = iconURL
      self.ownProfile = ownProfile; self.profileID = profileID; self.isPrivate = isPrivate; self.closesWhenEmpty = closesWhenEmpty
    }
  }

  /// A new workspace is on the profile asked for, else on the profile of the pages it's made with (moved there, dropped on
  /// "+": they keep their sign-ins), else on the default one (an incognito one too: its profile once Incognito is off).
  @discardableResult
  public func execute(_ request: Request) -> Workspace {
    let ws = Workspace(title: request.title, icon: request.icon)
    ws.iconURL = request.iconURL
    let source = request.tabs.first?.workspace.flatMap { $0.isPrivate ? nil : $0 }
    ws.profileID = request.profileID ?? source.map { $0.profileID ?? BrowserProfile.personalID } ?? request.library.defaultProfile.id
    if !request.isPrivate && request.ownProfile && ws.profileID == nil { ws.profileID = ws.id }
    ws.isPrivate = request.isPrivate
    ws.closesWhenEmpty = request.isPrivate && request.closesWhenEmpty
    request.library.insertIntoWorkspaces(ws, at: Self.insertionIndex(in: request.library))
    if !request.tabs.isEmpty { ws.insertIntoTabs(request.tabs, at: 0) }
    return ws
  }

  public static func insertionIndex(in library: BrowserLibrary) -> Int {
    library.regularVisibleWorkspaces.last.flatMap { library.workspacesArray.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
  }
}

/// Workspace reorder index math.
@MainActor
public enum MoveWorkspaceUseCase {
  /// ⌥⌘↑ / ⌥⌘↓ step past the tiles the active window draws (`SidebarWorkspaces`): another window's "+" placeholder isn't
  /// one of them, or the key would swap with a tile the window doesn't show and seem to do nothing.
  static func regularTiles(in library: BrowserLibrary) -> [Workspace] {
    SidebarWorkspaces.shown(in: library, window: library.currentWorkspace).filter { !$0.isSpecial }
  }

  public static func targetIndexMovingUp(_ workspace: Workspace, in library: BrowserLibrary) -> Int? {
    let list = regularTiles(in: library)
    guard let oldIndexInList = list.firstIndex(of: workspace) else { return nil }
    guard let other = list[..<oldIndexInList].last else { return nil }
    return library.workspacesArray.firstIndex(of: other)
  }

  public static func targetIndexMovingDown(_ workspace: Workspace, in library: BrowserLibrary) -> Int? {
    let list = regularTiles(in: library)
    guard let oldIndexInList = list.firstIndex(of: workspace) else { return nil }
    guard let other = list[(oldIndexInList + 1)...].first else { return nil }
    return library.workspacesArray.firstIndex(of: other)
  }

  public static func adjustedIndex(moving workspace: Workspace, relativeTo other: Workspace, isAbove: Bool,
                                   in library: BrowserLibrary) -> (oldIndex: Int, newIndex: Int)? {
    guard workspace != other else { return nil }
    let list = library.workspacesArray
    guard let oldIndex = list.firstIndex(of: workspace), var newIndex = list.firstIndex(of: other) else { return nil }
    if isAbove {
      if newIndex > oldIndex { newIndex -= 1 }
    } else {
      if newIndex < oldIndex { newIndex += 1 }
    }
    return (oldIndex, newIndex)
  }
}

/// Archive / unarchive / delete graph mutations and undo index math.
@MainActor
public enum WorkspaceArchivalUseCase {
  /// The rows that opened pages in `workspace` open them nowhere in particular now; returns those rows, for an Undo to
  /// point back (`reattach`).
  @discardableResult
  public static func detachPagePreferences(for workspace: Workspace, in library: BrowserLibrary) -> [PagePreference] {
    var detached: [PagePreference] = []
    for pref in library.pagePreferencesArray + [library.defaultPagePreference] {
      if case .workspace(let workspaceId) = pref.openInWorkspace, UUID(uuidString: workspaceId) == workspace.id {
        pref.openInWorkspace = nil
        detached.append(pref)
      }
    }
    return detached
  }

  /// Undo of a delete or archive: the rows `detachPagePreferences` let go of open pages in `workspace` again, unless
  /// they were pointed somewhere else meanwhile.
  public static func reattach(_ prefs: [PagePreference], to workspace: Workspace) {
    for pref in prefs where pref.openInWorkspace == nil { pref.openInWorkspace = .workspace(workspaceId: workspace.id.uuidString) }
  }

  /// Where the window goes when its workspace is archived or deleted and nothing else fits: Junk drawer.
  public static func fallbackCurrentWorkspace(in library: BrowserLibrary) -> Workspace? {
    library.specialWorkspaces.first { $0.isQuick }
  }

  public static func archive(_ workspace: Workspace, in library: BrowserLibrary, timestamp: Date = Date()) {
    library.removeFromWorkspaces(workspace)
    library.addToArchivedWorkspaces(workspace)
    workspace.archivedTimestamp = timestamp
    library.onWorkspaceLeft?(workspace.id)
  }

  public static func unarchive(_ workspace: Workspace, in library: BrowserLibrary) {
    workspace.archivedTimestamp = nil
    library.removeFromArchivedWorkspaces(workspace)
    library.insertIntoWorkspaces(workspace, at: library.regularVisibleWorkspaces.count)
  }

  public static func remove(_ workspace: Workspace, from library: BrowserLibrary) {
    if workspace.archivedTimestamp != nil {
      library.removeFromArchivedWorkspaces(workspace)
    } else {
      library.removeFromWorkspaces(workspace)
    }
    library.onWorkspaceLeft?(workspace.id)
  }

  public static func restoreIndex(forOriginalIndex originalIndex: Int, in library: BrowserLibrary) -> Int {
    min(originalIndex, library.regularVisibleWorkspaces.count)
  }

  public static func restoreArchived(_ workspace: Workspace, in library: BrowserLibrary, originalIndex: Int) {
    workspace.archivedTimestamp = nil
    library.removeFromArchivedWorkspaces(workspace)
    library.insertIntoWorkspaces(workspace, at: restoreIndex(forOriginalIndex: originalIndex, in: library))
  }
}

/// Where a link from another app opens (Air Traffic): the workspace of the rule it follows (`BrowserLibrary.linkRule(for:)`),
/// else Waypoints' "Other links open in" (the default row's; Junk drawer by default and when its workspace is gone; with
/// "Current workspace", the active window's, `currentWorkspaceTarget`), and whether it previews in the mini-window first
/// (`BrowserLibrary.linkPreviewMode`).
@MainActor
public enum OpenInWorkspaceUseCase {
  public struct Plan {
    /// Skip the mini-window: open in the main window, in `targetWorkspace`.
    public let closePopOut: Bool
    public let targetWorkspace: Workspace?
    /// The rule the link follows (nil: none, it goes to the preferred workspace).
    public var rule: LinkRule? = nil
  }

  public static func externalLinkPlan(for url: URL?, in library: BrowserLibrary?) -> Plan {
    let mode = library?.linkPreviewMode ?? .always
    if let match = library?.linkRule(for: url) {
      return Plan(closePopOut: !mode.previews(hasRule: true), targetWorkspace: match.workspace, rule: match.rule)
    }
    let defaultRow = library?.defaultPagePreference ?? PagePreference.makeBaseDefault()
    var target = library?.workspacesArray.first { $0.isQuick }
    if defaultRow.openInWorkspace == .currentWorkspace, let current = library.flatMap({ currentWorkspaceTarget(in: $0) }) {
      target = current
    } else if let uuid = defaultRow.openInWorkspace?.workspaceID, let existing = library?.workspacesArray.first(where: { $0.id == uuid }) {
      target = existing
    }
    return Plan(closePopOut: !mode.previews(hasRule: false), targetWorkspace: target)
  }

  /// "Current workspace"'s workspace: the one the active window (the one last made key) shows, which is still the one
  /// the last window showed once every window is closed (a new window opens on it). Only a workspace "Other links open
  /// in" could name itself, or Junk drawer: an incognito one, Agents (the agents' hub) and the tour's Playground give
  /// nil, as does no workspace at all, and the link goes to Junk drawer. A workspace on another profile is fine: the
  /// link opens there, in that profile, as a waypoint's link would.
  static func currentWorkspaceTarget(in library: BrowserLibrary) -> Workspace? {
    guard let current = library.currentWorkspace, library.workspacesArray.contains(where: { $0 === current }),
          !current.isPrivate, current.isQuick || !current.isBuiltIn else { return nil }
    return current
  }
}
