import Foundation

/// One row of the sidebar tab list (data source of the list view).
public struct SidebarRow: Identifiable, Equatable {
  public enum Kind: Equatable {
    /// Section label: "Main", "Side": without them the list is hard to follow.
    case header(TabListSection)
    /// The workspace's hairline with Tidy and Clear (`WorkspaceActionsRow`), under the Pinned section: what's above it
    /// they leave alone (`PinnedSection`). Not in a workspace without pages or folders. While a page
    /// is dragged it's a drop target with the area above it: the Pinned section's end.
    case actions
    /// "Drop here to lock", right above the hairline while a page that isn't above it is dragged (the line could say
    /// where to drop, but the drop area stays): the Pinned section's end.
    /// `taken`: the drag's slot is in Main's Pinned section, which shows where the page lands, so the area gives its
    /// place to it. The row is then only the room the area has past a page's row, drawn empty: the hairline and every
    /// row under it stay put, the pointer finding the same targets.
    case pinDropArea(taken: Bool)
    /// A page row. `section` is where it is rendered (the dragged row may be projected into another section).
    case tab(BrowserTab, section: TabListSection)
    /// "New Page" (or "New Main Page" next to a Side section) / "New Side Page" button, the first row of its pages,
    /// right under the hairline in Main, anchored to the top of the page list; also a drop
    /// target: the top of its list. Nothing makes `nil`.
    case createPage(TabListSection?)
    /// "Drop a page here …" area shown while dragging or when a section is empty. An empty Side section's is the size of
    /// Main's during a drag, and once Main fills the list it sits on the list's bottom edge with the split screen's icon
    /// above its text (`SideSectionPlacement`).
    case emptyDropArea(TabListSection)
    /// A folder of Main pages (`PageFolder`): its pages follow it on a card, unless it's closed.
    case folder(PageFolder)
    /// A divider in a folder (`PageDivider`): its pages follow it, unless it's closed. Dragged by its row, it shows where
    /// it lands, outside folders too (no card there).
    case divider(PageDivider, folder: PageFolder)
    /// An open folder without pages: "Drop pages here" on its card (a drop target: into the folder).
    case folderDropArea(PageFolder)
    /// Agents (the hub) only: "New chat", its first row; the hub has no New Page.
    case newChat
    /// Agents only: "Agents at work", above New chat: the live wall (`dew://agents/live`). Always there, and the same:
    /// no scanned names or counts on it.
    case liveWall
    /// Agents only: a section's label (Chats, Working, Archived; `AgentHubSection`), with its thread count (Archived
    /// shows it; a click there opens or folds it).
    case hubHeader(AgentHubSection, count: Int)

    public static func == (a: Kind, b: Kind) -> Bool {
      switch (a, b) {
      case (.header(let x), .header(let y)): return x == y
      case (.actions, .actions): return true
      case (.pinDropArea(let x), .pinDropArea(let y)): return x == y
      case (.tab(let t, let s), .tab(let u, let r)): return t === u && s == r
      case (.createPage(let x), .createPage(let y)): return x == y
      case (.emptyDropArea(let x), .emptyDropArea(let y)): return x == y
      case (.folder(let f), .folder(let g)): return f === g
      case (.divider(let d, let f), .divider(let e, let g)): return d === e && f === g
      case (.folderDropArea(let f), .folderDropArea(let g)): return f === g
      case (.newChat, .newChat), (.liveWall, .liveWall): return true
      case (.hubHeader(let x, let n), .hubHeader(let y, let m)): return x == y && n == m
      default: return false
      }
    }
  }

  /// Cheap stable identity (no string building per rebuild). Tab rows are keyed by (tab id, section): moving
  /// between sections is a new identity. Folder rows by the
  /// folder's id, divider rows by the divider's.
  public struct RowID: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: UInt8, Sendable { case header, tab, create, empty, folder, divider, folderEmpty, actions, pinDrop, pinRoom, newChat, hubHeader, liveWall }
    public var kind: Kind
    /// The page's, folder's or divider's id.
    public var tabID: UUID?
    public var section: TabListSection?
    /// A hub section label's section (its count isn't part of who it is: the row keeps its view as threads come and go).
    public var hub: AgentHubSection? = nil
    public var description: String {
      switch kind {
      case .header: return "header.\(section?.rawValue ?? "")"
      case .tab: return "tab.\(tabID?.uuidString ?? "").\(section?.rawValue ?? "")"
      case .create: return "create.\(section?.rawValue ?? "empty")"
      case .empty: return "empty.\(section?.rawValue ?? "")"
      case .folder: return "folder.\(tabID?.uuidString ?? "")"
      case .divider: return "divider.\(tabID?.uuidString ?? "")"
      case .folderEmpty: return "folderEmpty.\(tabID?.uuidString ?? "")"
      case .actions: return "actions"
      case .pinDrop: return "lockDrop"
      case .pinRoom: return "lockRoom"
      case .newChat: return "newChat"
      case .liveWall: return "liveWall"
      case .hubHeader: return "hubHeader.\(hub?.rawValue ?? "")"
      }
    }
  }

  /// A row on a folder's card (its pages, dividers and drop area): which ends of the card it draws. Not part of the
  /// row's identity: a row keeps its view when a page comes or goes next to it (`TabListController` re-reads it).
  public struct CardEdges: Hashable, Sendable {
    public var top: Bool
    public var bottom: Bool
    /// The card's tint shows only while the folder is expanded: not under the page peeking out of a closed folder,
    /// which is only indented.
    public var tinted: Bool
    /// The row is a divider's or one of its pages (a divider is a box of pages); the box's first row
    /// (the divider's) and its last: where its box rounds (`DividerBoxMark`).
    public var inDivider: Bool
    public var dividerStart: Bool
    public var dividerEnd: Bool
    /// How much further in than a folder's the card sits (the new page's search well, drawn with a card's look); 0 for
    /// every folder and hub chat's card.
    public var shift: CGFloat
    public init(top: Bool, bottom: Bool, tinted: Bool = true, inDivider: Bool = false, dividerStart: Bool = false,
                dividerEnd: Bool = false, shift: CGFloat = 0) {
      self.shift = shift
      self.top = top
      self.bottom = bottom
      self.tinted = tinted
      self.inDivider = inDivider
      self.dividerStart = dividerStart
      self.dividerEnd = dividerEnd
    }
  }

  public var kind: Kind
  public var id: RowID
  /// Set on the rows of a folder's card.
  public var card: CardEdges?

  public init(kind: Kind, card: CardEdges? = nil) {
    self.kind = kind
    self.card = card
    switch kind {
    case .header(let s): id = RowID(kind: .header, tabID: nil, section: s)
    case .actions: id = RowID(kind: .actions, tabID: nil, section: nil)
    case .pinDropArea(let taken): id = RowID(kind: taken ? .pinRoom : .pinDrop, tabID: nil, section: nil)
    case .tab(let t, let s): id = RowID(kind: .tab, tabID: t.id, section: s)
    case .createPage(let s): id = RowID(kind: .create, tabID: nil, section: s)
    case .emptyDropArea(let s): id = RowID(kind: .empty, tabID: nil, section: s)
    case .folder(let f): id = RowID(kind: .folder, tabID: f.id, section: .main)
    case .divider(let d, _): id = RowID(kind: .divider, tabID: d.id, section: .main)
    case .folderDropArea(let f): id = RowID(kind: .folderEmpty, tabID: f.id, section: .main)
    case .newChat: id = RowID(kind: .newChat, tabID: nil, section: nil)
    case .liveWall: id = RowID(kind: .liveWall, tabID: nil, section: nil)
    case .hubHeader(let h, _): id = RowID(kind: .hubHeader, tabID: nil, section: nil, hub: h)
    }
  }

  /// Readable identity for tests / logs ("header.side", "actions", "tab.<uuid>.side", "create.main", "empty.side",
  /// "folder.<uuid>").
  public var debugID: String { id.description }

  public var tab: BrowserTab? { if case .tab(let t, _) = kind { return t } else { return nil } }

  /// On a folder's card: pages, dividers and the empty folder's drop area, indented one step.
  public var isInFolder: Bool { card != nil }

  public static func == (a: SidebarRow, b: SidebarRow) -> Bool { a.id == b.id }
}

/// Builds the visible rows for a workspace, applying the drag projection.
@MainActor
public enum SidebarRowsBuilder {
  /// Everything the rows depend on in the MODEL (the section lists with collapsed sub-pages removed). A drag never
  /// mutates the model, so the list keeps one `Base` for a whole drag and only re-projects it per move. The folders'
  /// names, pages and closed state are read when the rows are made (`rows(from:drag:)`), which the list observes too.
  public struct Base {
    /// The person hid the New Page row (`ButtonLayout.Part.newPageRow`): no New Page rows (the tour's step keeps its own).
    public var hidesCreatePage = false
    public var primary: [BrowserTab] = []
    public var secondary: [BrowserTab] = []
    /// Main / the split screen has pages (subpages hidden under a closed page too).
    public var hasPrimaryTabs = false
    public var hasSecondaryTabs = false
    /// The Main section's folders (`PageFolder`).
    public var folders: [PageFolder] = []
    /// The parts are shown with their drop areas though nothing is dragged (`WorkspaceLiveState.showsSections`).
    public var showsSections = false
    public weak var workspace: Workspace?
    /// Agents (the hub): its rows are its threads' (`hubRows`), not Main and Side.
    public var hub: HubBase?
  }

  /// What the hub's rows depend on: its threads by section, newest first (`AgentThread.latestAt`, independently of
  /// page order), and its pages in no thread's folder.
  public struct HubBase {
    public var chats: [AgentThread] = []
    public var working: [AgentThread] = []
    public var archived: [AgentThread] = []
    public var archivedOpen = false
    /// Pages of the hub that are no thread's (a page the person moved in, a folder they removed): listed under Chats.
    public var loose: [BrowserTab] = []
  }

  public static func base(for workspace: Workspace) -> Base {
    var base = Base()
    base.workspace = workspace
    if workspace.isAgents {
      base.hub = hubBase(for: workspace)
      return base
    }
    func expanded(_ list: [BrowserTab]) -> [BrowserTab] { list.filter { $0.parent?.collapseChildren != true } }
    let primary = workspace.primaryTabs
    // A side page attached to a main page shows in that page's row, beside it (`TabRow`), not
    // in the Side section.
    let secondary = workspace.secondaryTabs
    base.primary = expanded(primary)
    base.secondary = expanded(secondary)
    base.hasPrimaryTabs = !primary.isEmpty
    base.hasSecondaryTabs = !secondary.isEmpty
    base.folders = workspace.folders
    base.showsSections = workspace.liveState.showsSections
    return base
  }

  public static func rows(for workspace: Workspace, drag: TabDragSession?, revealPinDropArea: Bool = false,
                          hidesCreatePage: Bool = false) -> [SidebarRow] {
    var base = Self.base(for: workspace)
    base.hidesCreatePage = hidesCreatePage
    return rows(from: base, drag: drag, revealPinDropArea: revealPinDropArea)
  }

  /// The rows of `base` with the drag projection applied (reads only the drag session, and the folders), less the New
  /// Page rows when the person hid them (not in the tour's step, whose rows are its lesson).
  public static func rows(from base: Base, drag: TabDragSession?, revealPinDropArea: Bool = false) -> [SidebarRow] {
    let rows = allRows(from: base, drag: drag, revealPinDropArea: revealPinDropArea)
    guard base.hidesCreatePage, !(base.showsSections && drag == nil) else { return rows }
    return rows.filter { if case .createPage = $0.kind { return false } else { return true } }
  }

  private static func allRows(from base: Base, drag: TabDragSession?, revealPinDropArea: Bool) -> [SidebarRow] {
    if let hub = base.hub, let workspace = base.workspace { return hubRows(hub, in: workspace, drag: drag) }
    let dragging = drag != nil

    func project(_ list: [BrowserTab], _ section: TabListSection) -> [BrowserTab] { projected(list, section, drag: drag) }

    let primary = project(base.primary, .main)
    let secondary = project(base.secondary, .side)
    let main = self.mainRows(primary, base: base, drag: drag)
    guard PinnedSection.isEnabled else { return classicSidebarRows(main.pinned + main.rest, secondary, base: base, drag: drag) }

    // Main, top to bottom: its label (next to a Side section, and while a page is dragged), the
    // Pinned section, the hairline, the New Page button, the rest (`PinnedSection`). The hairline and the button are
    // there in a drag too: a row that came and went with the page's slot moved every row under the pointer. A workspace
    // without pages or folders has only the button: an empty workspace doesn't need the line.
    let hasMain = base.hasPrimaryTabs || !base.folders.isEmpty
    let isEmpty = !hasMain && !base.hasSecondaryTabs
    // The tour's sidebar step: the parts alone, empty, each as its drop area with a line saying what it's for
    // (`WorkspaceLiveState.showsSections`). The pages are still there, and back in the list when the step is over.
    if base.showsSections, !dragging, base.workspace?.isQuick != true {
      return [.init(kind: .pinDropArea(taken: false)), .init(kind: .actions), .init(kind: .createPage(.main)), .init(kind: .emptyDropArea(.main)),
              .init(kind: .header(.side)), .init(kind: .emptyDropArea(.side))]
    }
    // An empty workspace's New Page, unused (its Lazy Search open): the button turns into it, the one row in its place,
    // so a click on New Page doesn't show a second New Page row. Used, or with anything else in the workspace, the
    // button is back above it.
    if !dragging, let page = base.workspace.flatMap(Self.loneFreshNewPage(in:)) { return [.init(kind: .tab(page, section: .main))] }
    var rows: [SidebarRow] = []
    if base.hasSecondaryTabs && hasMain {
      rows.append(.init(kind: .header(.main)))
    }
    rows += main.pinned
    // (Not for a New Page, which can't be pinned: `PinnedSection.canPin`.)
    let swapsActionsForPin = drag.map {
      !startsAboveHairline($0) && base.workspace?.isQuick != true && !(base.workspace?.isSpecial ?? false)
        && PinnedSection.canPin($0)
    } ?? false
    if !isEmpty {
      if swapsActionsForPin {
        // Replaces the hairline (and shares the resting band with New Page) in-place so dragging never shifts pages.
        rows.append(.init(kind: .pinDropArea(taken: false)))
      } else {
        // Nothing pinned yet: revealed on hover between the workspace title and the divider (zero empty gap at rest).
        if drag == nil, revealPinDropArea, main.pinned.isEmpty, base.workspace?.isQuick != true, !(base.workspace?.isSpecial ?? false) {
          rows.append(.init(kind: .pinDropArea(taken: false)))
        }
        rows.append(.init(kind: .actions))
      }
    }
    rows.append(.init(kind: .createPage(.main)))
    // Quick with nothing in it says what it's for, under its New Page button, and takes a page dropped there.
    if isEmpty && !dragging && base.workspace?.isQuick == true { rows.append(.init(kind: .emptyDropArea(.main))) }
    // No page under the hairline but the dragged ones, shown elsewhere: Main's drop area stands for them.
    if main.rest.isEmpty && dragging { rows.append(.init(kind: .emptyDropArea(.main))) }
    rows += main.rest

    // The Side section: its label, its New Side Page button, then its pages. Nothing is pinned there
    // (`PinnedSection.canPin`), so it has no line. While a page is dragged
    // an empty Side section is its label and its drop area (growing to fit the split screen's icon over Main's last
    // pages once Main fills the list, `SideSectionPlacement`).
    if !secondary.isEmpty || dragging {
      rows.append(.init(kind: .header(.side)))
      if secondary.isEmpty {
        rows.append(.init(kind: .emptyDropArea(.side)))
      } else {
        rows.append(.init(kind: .createPage(.side)))
        rows += secondary.map { .init(kind: .tab($0, section: .side)) }
      }
    }
    return rows
  }

  /// `list` with the drag projection applied: the dragged page shown at its slot (or in its place), the other dragged
  /// pages left out.
  static func projected(_ list: [BrowserTab], _ section: TabListSection, drag: TabDragSession?) -> [BrowserTab] {
    guard let drag else { return list }
    var out: [BrowserTab] = []
    out.reserveCapacity(list.count + 1)
    let position = drag.draggedPosition
    // With no slot the dragged page is in its place, except while its own section's empty area is the target: the area
    // is there because the page was shown elsewhere, and putting the page back would take the area (and the rows under
    // it) from under the pointer, the target flipping at each move. The same while the pointer is on that section's
    // label standing for Main's end (`keptEmpty`).
    let inPlace = position == nil && drag.hoveredTarget != .emptyArea(section) && drag.keptEmpty != section
    for tab in list {
      // A slot on a dragged page itself (no other page to place them by, `TabDragSession.intoEnd`): the page shown there.
      if let pos = position, pos.tab === tab, drag.isSelected(tab), let dragged = drag.draggingTab {
        out.append(dragged)
        continue
      }
      let visible = !drag.isSelected(tab) || (inPlace && tab === drag.draggingTab)
      guard visible else { continue }
      // (A folder without pages has no page to show at its slot: `mainRows` shows it by the slot's anchor.)
      if let pos = position, pos.tab === tab, let dragged = drag.draggingTab {
        if pos.above { out.append(dragged); out.append(tab) } else { out.append(tab); out.append(dragged) }
        continue
      }
      out.append(tab)
    }
    return out
  }

  /// The list of `workspace` is just its unused New Page, in the button's place (with the Pinned section; the title keeps
  /// the empty workspace's room above it).
  public static func showsLoneFreshNewPage(_ workspace: Workspace) -> Bool {
    PinnedSection.isEnabled && loneFreshNewPage(in: workspace) != nil
  }

  /// The workspace's only page, when it's a fresh New Page in Main: no folder, not in the split screen, and not pinned
  /// (one pinned on an earlier build stays above the hairline, with the button under it). Read from the workspace,
  /// without its rows: the column asks on every redraw, whatever the workspace holds.
  static func loneFreshNewPage(in workspace: Workspace) -> BrowserTab? {
    guard workspace.folders.isEmpty, workspace.tabs.count == 1, let page = workspace.tabs.first,
          !page.displayInSideView, page.isFreshNewPage, !PinnedSection.contains(page) else { return nil }
    return page
  }

  /// The rows with Classic sidebar on, without the Pinned section: Main's label next to a Side
  /// section (and while a page is dragged), its pages, its New Page button last (pinned on the list's bottom edge while
  /// it's below it); the Side section the same. An empty workspace has its own New Page row; the hairline is a view
  /// above the list (`TabColumnView`).
  static func classicSidebarRows(_ mainRows: [SidebarRow], _ secondary: [BrowserTab], base: Base, drag: TabDragSession?) -> [SidebarRow] {
    let dragging = drag != nil
    // The tour's sidebar step (`WorkspaceLiveState.showsSections`), as with the Pinned section but without it: Main's
    // New Page button and drop area, then Side's label and drop area.
    if base.showsSections, !dragging, base.workspace?.isQuick != true {
      return [.init(kind: .createPage(.main)), .init(kind: .emptyDropArea(.main)), .init(kind: .header(.side)), .init(kind: .emptyDropArea(.side))]
    }
    var rows: [SidebarRow] = []
    // Not while a page is dragged: Main's header and drop area stand for an empty Main then, and a row at the top that
    // comes and goes with the page's slot moved every row under the pointer (the targets flipping at each move).
    if mainRows.isEmpty && !dragging {
      rows.append(.init(kind: .createPage(nil)))
    }
    let hasMain = base.hasPrimaryTabs || !base.folders.isEmpty
    if base.hasSecondaryTabs && hasMain {
      rows.append(.init(kind: .header(.main)))
    }
    if mainRows.isEmpty && dragging { rows.append(.init(kind: .emptyDropArea(.main))) }
    rows += mainRows
    if !mainRows.isEmpty { rows.append(.init(kind: .createPage(.main))) }
    if !secondary.isEmpty || dragging {
      rows.append(.init(kind: .header(.side)))
      if secondary.isEmpty && dragging { rows.append(.init(kind: .emptyDropArea(.side))) }
      rows += secondary.map { .init(kind: .tab($0, section: .side)) }
      if !secondary.isEmpty { rows.append(.init(kind: .createPage(.side))) }
    }
    return rows
  }

  /// The drag's slot is in Main's Pinned section: the page shows above the hairline, where it lands (a page right under
  /// the area's place, or in a pinned folder). Not with no slot: the area is then where the page goes.
  public static func slotIsInPinnedSection(_ drag: TabDragSession) -> Bool {
    guard let slot = drag.draggedPosition, slot.pinned else { return false }
    return FolderLayout.isMain(slot.tab)
  }

  /// Whether what's dragged is above Main's hairline already (as it is in the model, the same for the whole drag): a
  /// pinned folder, a divider of one, or a page of the Pinned section. Main shows "Drop here to lock" for the others.
  public static func startsAboveHairline(_ drag: TabDragSession) -> Bool {
    if let folder = drag.draggedFolder { return folder.isPinned }
    if let divider = drag.draggedDivider { return divider.folder?.isPinned ?? false }
    guard let tab = drag.draggingTab else { return false }
    return FolderLayout.isMain(tab) && PinnedSection.contains(tab)
  }

  /// The Main section's rows: pages outside folders where they are, each folder with its card (`FolderLayout.entries`).
  /// A closed folder (or divider) shows only the page shown in the main pane, peeking out. The dragged page shows in
  /// the section of its slot, as a subpage of the row above when it's indented.
  /// `pinned`: the rows above the hairline (`PinnedSection`); `rest`: the ones under the New Page button.
  static func mainRows(_ primary: [BrowserTab], base: Base, drag: TabDragSession?) -> (pinned: [SidebarRow], rest: [SidebarRow]) {
    guard let workspace = base.workspace else {
      return ([], primary.map { .init(kind: .tab($0, section: .main)) })
    }
    let dragged = drag?.draggedPosition != nil ? drag?.draggingTab : nil
    // The dragged page (or folder, or divider, shown as its first page's row) is on the side of its slot.
    let slotPinned = drag?.draggedPosition?.pinned
    // A dragged folder or divider shows as its row where its first page lands, its pages hidden
    // (`TabDragSession.draggedFolder`, `draggedDivider`).
    let draggedFolder = drag?.draggedFolder
    let draggedDivider = drag?.draggedDivider
    // A dragged folder without pages, with a slot: no page carries it (`TabDragSession.draggingTab`). Outside folders it
    // shows where its drop puts it, by the slot's anchor (`FolderLayout.anchor(at:)`), on the slot's side of the hairline;
    // in another folder, as its row right at the slot (where it becomes a divider). Its row only, as a carried one's.
    let emptyDragged = drag?.draggingTab == nil ? draggedFolder : nil
    let emptySlot = emptyDragged != nil ? drag?.draggedPosition : nil
    let emptyLoose = emptySlot.flatMap { $0.membership == nil ? $0 : nil }
    let emptyInCard = emptySlot.flatMap { $0.membership == nil ? nil : $0 }
    let folders = draggedFolder.map { moving in
      emptyDragged != nil && emptyInCard == nil ? base.folders : base.folders.filter { $0 !== moving }
    } ?? base.folders
    func kind(_ tab: BrowserTab) -> SidebarRow.Kind {
      if tab === drag?.draggingTab {
        if let draggedFolder { return .folder(draggedFolder) }
        if let draggedDivider, let folder = draggedDivider.folder { return .divider(draggedDivider, folder: folder) }
      }
      return .tab(tab, section: .main)
    }
    let entries = FolderLayout.entries(
      primary, folders: folders,
      isRoot: { tab in
        if let dragged, tab === dragged { return !(drag?.draggedIsSubTab ?? tab.isSubTab) }
        return tab.parent == nil
      },
      pinnedRoot: { root in
        if let dragged, root === dragged, let slotPinned { return slotPinned }
        return root.pinned
      },
      pinnedFolder: { folder in
        if let emptyLoose, folder === emptyDragged { return emptyLoose.pinned }
        return folder.isPinned
      },
      anchor: { folder in
        if let emptyLoose, folder === emptyDragged { return FolderLayout.anchor(at: emptyLoose) }
        return folder.anchor
      },
      // A folder without pages next to the dragged pages stays where it is, as their drop leaves it (`FolderLayout`,
      // `TabDropResolver.dropPages`). Only with a slot: without one the page shows in its own place, and the folder
      // too (over its "Drop pages here" it moved out from under the pointer). (A dragged folder or divider: as before.)
      away: drag.flatMap { d in
        guard let slot = d.draggedPosition, !d.movesGroup else { return nil }
        return FolderLayout.Away(pages: Set(d.selectedTabs.map(\.id)), aboveSlot: slot.above)
      } ?? .empty,
      membership: { root in
        if let dragged, root === dragged { return drag?.draggedPosition?.membership }
        return FolderLayout.resolve(root.membership, in: workspace)
      })
    // Only read with a closed folder or divider: page switches don't rebuild the rows otherwise.
    let anyClosed = folders.contains { $0.isCollapsed || $0.dividers.contains(where: \.isCollapsed) }
    let shown = anyClosed ? workspace.primaryTab : nil

    var pinnedRows: [SidebarRow] = [], rest: [SidebarRow] = []
    // (With Classic sidebar on, nothing is above a line: every entry is in `rest`, in the list's order.)
    let sections = PinnedSection.isEnabled
    for entry in entries {
      var rows: [SidebarRow] = []
      let above: Bool
      switch entry {
      case .page(let family):
        above = family.root === dragged ? slotPinned ?? family.root.pinned : family.root.pinned
        rows += family.tabs.map { .init(kind: kind($0)) }
      case .folder(let folder, let sections):
        // The dragged folder without pages: its row only, as a carried one's (its pages hidden), in its place or where it
        // lands.
        if let emptyDragged, folder === emptyDragged {
          above = emptyLoose?.pinned ?? folder.isPinned
          rows.append(.init(kind: .folder(folder)))
          break
        }
        above = folder.isPinned
        rows.append(.init(kind: .folder(folder)))
        var card: [SidebarRow.Kind] = []
        let inCard = emptyInCard.flatMap { $0.membership?.folderID == folder.id ? $0 : nil }
        /// The card's rows of each divider (its row and its pages shown).
        var boxes: [Range<Int>] = []
        func pages(_ families: [FolderLayout.Family], closed: Bool) {
          for family in families {
            if let inCard, let emptyDragged, inCard.above, family.root === inCard.tab { card.append(.folder(emptyDragged)) }
            defer {
              if let inCard, let emptyDragged, !inCard.above, family.tabs.contains(where: { $0 === inCard.tab }) {
                card.append(.folder(emptyDragged))
              }
            }
            if !closed {
              card += family.tabs.map(kind)
            } else if family.root === dragged {
              // The dragged page (or folder) shows where it lands, a closed section's end too (only its own row).
              card.append(kind(family.root))
            } else if let shown, family.tabs.contains(shown) {
              card.append(.tab(shown, section: .main))
            }
          }
        }
        if folder.isCollapsed {
          pages(sections.flatMap(\.families), closed: true)
        } else {
          for section in sections {
            if let divider = section.divider {
              // The dragged divider's row is its first page's: here until the drag has a slot, then where that is.
              guard divider !== draggedDivider else {
                pages(section.families, closed: false)
                continue
              }
              let start = card.count
              card.append(.divider(divider, folder: folder))
              pages(section.families, closed: divider.isCollapsed)
              boxes.append(start..<card.count)
            } else {
              pages(section.families, closed: false)
            }
          }
          // Without pages, or none but the dragged one's when it had none (the area stays under the pointer then; a page
          // picked up from it doesn't bring it).
          if sections.allSatisfy({ $0.families.isEmpty })
              || sections.allSatisfy({ $0.families.allSatisfy { $0.root === dragged } }) && FolderLayout.pages(in: folder).isEmpty {
            // "Drop pages here" first, above any dividers it has.
            card.insert(.folderDropArea(folder), at: 0)
            boxes = boxes.map { $0.lowerBound + 1..<$0.upperBound + 1 }
          }
        }
        for (i, kind) in card.enumerated() {
          let box = boxes.first { $0.contains(i) }
          rows.append(.init(kind: kind, card: .init(top: i == 0, bottom: i == card.count - 1, tinted: !folder.isCollapsed,
                                                    inDivider: box != nil, dividerStart: box?.first == i, dividerEnd: box?.last == i)))
        }
      }
      if above && sections { pinnedRows += rows } else { rest += rows }
    }
    return (pinnedRows, rest)
  }

  /// The index of the Side section's first row in `rows` (its label; in Agents, Working's or Archived's): from there on
  /// the rows are the Side section's (`SideSectionPlacement`), or nil without one.
  public static func sideSectionStart(in rows: [SidebarRow]) -> Int? {
    rows.firstIndex { row in
      switch row.kind {
      case .header(.side): return true
      // The hub's lower part (Working in the lower half, Archived at the very bottom): placed as
      // the Side section is, on the list's bottom edge once Chats fill it (`SideSectionPlacement`).
      case .hubHeader(.working, _), .hubHeader(.archived, _): return true
      default: return false
      }
    }
  }
}

/// Where the Side section sits in the tab list, with the window's height split in ten and mark 8 the highest it goes.
/// It follows the Main section, right under its last row. Once Main reaches the bottom of the list, the Side section
/// sits on the list's bottom edge, as tall as its pages, and grows up as pages are added until it reaches 70 % of the
/// window's height. Main scrolls above it, and past the mark the Side section scrolls on its own. While a page is
/// dragged an empty Side section shows its drop area, the size of Main's, and only once Main fills the list does it
/// grow over Main's pages: on the list's bottom edge, as tall as the split screen's icon and its text need, not up to
/// the mark. A Side section with pages shows no drop area, as Main.
public enum SideSectionPlacement {
  /// The highest the Side section grows under a long Main, as a fraction of the window's height from its top edge: the
  /// top of the eighth tenth (mark 8, 791 pt in a 1130 pt window).
  public static let markFractionOfWindow: CGFloat = 0.7
  /// Room the Main section keeps above a Side section stopped at the mark in a short window: two rows.
  public static let minimumMainHeight: CGFloat = 80
  /// Room the Side section keeps at the bottom of a short list: its New Side Page button and one row.
  public static let minimumSideHeight: CGFloat = 80
  /// The room a grown drop area adds above its text for the split screen's icon (`EmptyTabsDropAreaView`): the 24 pt
  /// symbol and the 10 pt under it.
  public static let dropAreaIconRoom: CGFloat = 34

  /// The Side section's top, from the list's top edge.
  /// - Parameters:
  ///   - mainHeight: the rows above the Side section (Main's), laid out in full.
  ///   - sideHeight: the Side section's rows, laid out in full; with its drop area, the height its text needs.
  ///   - dragging: a page is dragged and the Side section shows its drop area (it's empty). Once Main fills the list
  ///     (`dropAreaGrows`), the drop area is `dropAreaIconRoom` taller.
  ///   - listTop: the list's top edge, from the window's top edge.
  ///   - listHeight: the list's height.
  ///   - windowHeight: the window's height.
  public static func top(mainHeight: CGFloat, sideHeight: CGFloat, dragging: Bool = false, listTop: CGFloat,
                         listHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
    let grows = dragging && dropAreaGrows(mainHeight: mainHeight, sideHeight: sideHeight, listHeight: listHeight)
    return top(under: mainHeight, mainHeight: mainHeight, sideHeight: sideHeight, grows: grows, listTop: listTop,
               listHeight: listHeight, windowHeight: windowHeight)
  }

  /// The Side section's top while its drop area is the target, where it stays (`TabListController.placeSideSection`):
  /// `current`, raised only once the list shrinks under it (a shorter window, the Update ready card) as far as `top`
  /// would put the section as it is, grown or not: on the bottom edge, no higher than the mark (otherwise a held grown
  /// section 790 pt into a 936 pt list loses its icon, then its outline's bottom, to the card's 49 pt).
  /// - Parameters:
  ///   - current: where the section is.
  ///   - grows: whether its drop area grew (`dropAreaGrows`) when the hold began.
  ///   - mainHeight, sideHeight, listTop, listHeight, windowHeight: as `top`.
  public static func heldTop(current: CGFloat, mainHeight: CGFloat, sideHeight: CGFloat, grows: Bool, listTop: CGFloat,
                             listHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
    top(under: current, mainHeight: mainHeight, sideHeight: sideHeight, grows: grows, listTop: listTop,
        listHeight: listHeight, windowHeight: windowHeight)
  }

  /// The Side section's top no lower than `limit` (Main's rows, or where a held section is).
  private static func top(under limit: CGFloat, mainHeight: CGFloat, sideHeight: CGFloat, grows: Bool, listTop: CGFloat,
                          listHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
    let mark = windowHeight * markFractionOfWindow - listTop
    // As tall as its rows, on the list's bottom edge, and no taller than down from the mark; a growing drop area makes
    // room for the icon above its text.
    let fitted = max(mark, listHeight - sideHeight - (grows ? dropAreaIconRoom : 0))
    let top = min(limit, max(fitted, min(mainHeight, minimumMainHeight)))
    return max(0, min(top, listHeight - minimumSideHeight))
  }

  /// Whether the empty Side section's drop area grows over Main's pages during a drag, to fit the split screen's icon
  /// above its text on the list's bottom edge: only once Main fills the list, so the section with its drop area doesn't
  /// fit under Main's rows. In a shorter workspace the section stays right under Main and its drop area is the height
  /// its text needs, like Main's.
  /// - Parameters:
  ///   - mainHeight: the rows above the Side section (Main's), laid out in full.
  ///   - sideHeight: the Side section's rows, with its drop area the height its text needs.
  ///   - listHeight: the list's height.
  public static func dropAreaGrows(mainHeight: CGFloat, sideHeight: CGFloat, listHeight: CGFloat) -> Bool {
    mainHeight + sideHeight > listHeight
  }

  /// The height of a grown drop area (`dropAreaGrows`): the rest of the section's room under the rows above it (`others`: the section's label), its
  /// text and icon on the bottom edge, less when the mark stops it in a short window, and never less than it needs for
  /// its text (`natural`).
  public static func dropAreaHeight(natural: CGFloat, sideHeight: CGFloat, others: CGFloat) -> CGFloat {
    max(natural, (sideHeight - others).rounded(.down))
  }
}

/// The New Page button is always in view, anchored to the top of the page list, and so is Main's hairline with Tidy
/// and Clear right above it (the Side section has no line). The two rows are one unit. While it is below its
/// part's bottom edge (a long Pinned section above it) a copy sits on that edge; once it has scrolled past the top
/// edge the copy sits there, the pages going under it (`StickySectionHeader`).
public enum StickyCreatePageRow {
  /// A section's anchored rows in its part's rows: Main's line when it has one, and its New Page row.
  public struct Anchor: Equatable, Sendable {
    public var section: TabListSection
    /// The unit's first row (the line's, or the button's without one).
    public var row: Int
    /// Its rows: 2 with the line, else 1.
    public var count: Int
    public init(section: TabListSection, row: Int, count: Int = 1) {
      self.section = section
      self.row = row
      self.count = count
    }
  }

  /// The main and side anchored units of `rows`, top to bottom.
  public static func anchors(in rows: [SidebarRow]) -> [Anchor] {
    rows.enumerated().compactMap { i, row in
      guard case .createPage(let section?) = row.kind else { return nil }
      let paired: Bool
      if section == .main, let prev = rows[safe: i - 1]?.kind {
        switch prev {
        case .actions, .pinDropArea: paired = true
        default: paired = false
        }
      } else {
        paired = false
      }
      return paired ? Anchor(section: section, row: i - 1, count: 2) : Anchor(section: section, row: i)
    }
  }

  /// Where the copy's top goes on the part's bottom edge (from the part's visible top edge), or nil while the row is in
  /// view there or above (the top edge is `StickySectionHeader`'s).
  /// - Parameters:
  ///   - naturalTop: the row's top where the list lays it out, from the visible top edge (more than `viewport` when it
  ///     is scrolled out at the bottom, negative when it's scrolled past at the top).
  ///   - height: the row's.
  ///   - viewport: the part's visible height.
  public static func stickyTop(naturalTop: CGFloat, height: CGFloat, viewport: CGFloat) -> CGFloat? {
    let bottom = viewport - height
    // The whole row is in view (or scrolled past at the top), or the part is too short to give it a place.
    guard bottom > 0, naturalTop > bottom + 0.5 else { return nil }
    return bottom
  }

  // MARK: With Classic sidebar on, as before the Pinned section

  /// The first row of `section` above its New Page row at `row` (a page or a drop area; `row` itself when it has none).
  public static func contentRow(of row: Int, section: TabListSection, in rows: [SidebarRow]) -> Int {
    var start = row
    while start > 0, belongs(rows[start - 1], to: section) { start -= 1 }
    return start
  }

  private static func belongs(_ row: SidebarRow, to section: TabListSection) -> Bool {
    switch row.kind {
    case .tab(_, let s), .emptyDropArea(let s): return s == section
    case .folder, .divider, .folderDropArea: return section == .main
    default: return false
    }
  }

  /// Where the New Page row's top goes on the bottom edge, never above its section's first row (`contentTop`), or nil
  /// while it's in its place (main's rule before the Pinned section).
  public static func stickyTop(naturalTop: CGFloat, contentTop: CGFloat, height: CGFloat, viewport: CGFloat) -> CGFloat? {
    let bottom = viewport - height
    // The whole row is in view (or scrolled past at the top), or the list is too short to give it a place.
    guard bottom > 0, naturalTop > bottom + 0.5 else { return nil }
    let top = max(contentTop, bottom)
    // The section starts below the bottom edge (or the row is the section's only one).
    return top < min(naturalTop, viewport) - 0.5 ? top : nil
  }
}

/// A section's label stays on the top edge of its part of the list while its pages scroll under it, as section headers
/// do on the iPhone: the next section's label, coming up, pushes it out. The Main and Side sections' labels are their
/// New Page buttons (`StickyCreatePageRow`), which stick the same way.
public enum StickySectionHeader {
  /// The label shown on the part's top edge: header row `index`, its top from that edge (negative while the next label
  /// pushes it out).
  public struct StickyPlace: Equatable, Sendable {
    public var index: Int
    public var top: CGFloat
    public init(index: Int, top: CGFloat) {
      self.index = index
      self.top = top
    }
  }

  /// The label to sticky, or nil while the top section's label is in its place (or there's none).
  /// - Parameters:
  ///   - headers: the part's header rows, top to bottom: their index and their top in the part's rows.
  ///   - height: a header row's height.
  ///   - offset: how far the part is scrolled (the rows' y on its top edge).
  public static func sticky(headers: [(index: Int, top: CGFloat)], height: CGFloat, offset: CGFloat) -> StickyPlace? {
    // The last label whose row has gone past the top edge: its section is the one at the top.
    guard let current = headers.last(where: { $0.top < offset - 0.5 }) else { return nil }
    let next = headers.first { $0.top > current.top }
    let top = next.map { min(0, $0.top - offset - height) } ?? 0
    return top > -height ? StickyPlace(index: current.index, top: top) : nil
  }
}
