import Foundation

/// One thing in a row of the strip (`SidebarStripRow`): a pill, or a page in a drawer. A folder or a page with subpages
/// always opens a drawer under the strip (docs/sidebar-placement.md).
public struct StripRowEntry: Identifiable, Equatable {
  public enum Kind: Equatable {
    /// A top-level pill: a page (its subpages folded in it), a folder, a pinned page, a Side page.
    case item(SidebarStripItem)
    /// A page in a drawer: a folder's page (`group` the folder's id) or a subpage (`group` its parent's id, `sub`).
    /// `subpages` while it has its own (folded in it).
    case member(BrowserTab, subpages: [BrowserTab], group: UUID, sub: Bool)

    public static func == (a: Kind, b: Kind) -> Bool {
      switch (a, b) {
      case (.item(let x), .item(let y)): return x == y
      case (.member(let t, let s, let g, let u), .member(let v, let r, let h, let w)):
        return t === v && s.elementsEqual(r, by: ===) && g == h && u == w
      default: return false
      }
    }
  }

  public var kind: Kind
  /// The gap on its left and on its right (`SidebarStripRow.gaps`).
  public var gapBefore: Int
  public var gapAfter: Int
  private var divider: PageDivider?

  public init(kind: Kind, gapBefore: Int, gapAfter: Int) {
    self.kind = kind
    self.gapBefore = gapBefore
    self.gapAfter = gapAfter
  }

  @MainActor public init?(divider: PageDivider) {
    guard let folder = divider.folder, let root = FolderLayout.rootPages(in: folder).first(where: {
      FolderLayout.divider(of: $0) === divider
    }) else { return nil }
    self.init(kind: .member(root, subpages: [], group: folder.id, sub: false), gapBefore: -1, gapAfter: -1)
    self.divider = divider
  }

  public var id: UUID {
    if let divider { return divider.id }
    switch kind {
    case .item(let item): return item.id
    case .member(let tab, _, _, _): return tab.id
    }
  }

  /// The page or folder a drag of it moves.
  public var dragged: StripDragged? {
    if let divider { return .divider(divider) }
    switch kind {
    case .item(.folder(let folder, _)): return .folder(folder)
    case .item(let item): return item.pages.first.map(StripDragged.page)
    case .member(let tab, _, _, _): return .page(tab)
    }
  }

  /// Every page it holds, its own first.
  @MainActor public var pages: [BrowserTab] {
    switch kind {
    case .item(let item): return item.pages
    case .member(let tab, let subs, _, _): return [tab] + subs
    }
  }
}

/// What a strip drag carries: a page (with its subpages), or a folder (with its pages).
public enum StripDragged: Equatable {
  case page(BrowserTab)
  case folder(PageFolder)
  case divider(PageDivider)

  public static func == (a: Self, b: Self) -> Bool {
    switch (a, b) {
    case (.page(let x), .page(let y)): return x === y
    case (.folder(let f), .folder(let g)): return f === g
    case (.divider(let d), .divider(let e)): return d === e
    default: return false
    }
  }

  public var id: UUID {
    switch self {
    case .page(let tab): return tab.id
    case .folder(let folder): return folder.id
    case .divider(let divider): return divider.id
    }
  }

  @MainActor public func session() -> TabDragSession? {
    switch self {
    case .page(let tab): return TabDragSession(draggingTab: tab)
    case .folder(let folder): return TabDragSession(draggingFolder: folder)
    case .divider(let divider): return TabDragSession(draggingDivider: divider)
    }
  }
}

/// Where a dragged pill would land in a row.
public enum StripTarget: Equatable {
  /// In gap `index` of the row (`SidebarStripRow.gaps`): the slot shows there.
  case gap(Int)
  /// Into a folder (its pill).
  case folder(PageFolder)
  /// Held over a Main page's middle: a folder of the two where that page is, or into that page's folder, as the column's
  /// held row makes (`TabDropResolver.dropOnPage`). Pairing is the page's "Attach to" drop area's.
  case folderWith(BrowserTab)
  /// The explicit Subpage target on a held pill.
  case subpageOf(BrowserTab)

  public static func == (a: Self, b: Self) -> Bool {
    switch (a, b) {
    case (.gap(let i), .gap(let j)): return i == j
    case (.folder(let f), .folder(let g)): return f === g
    case (.folderWith(let x), .folderWith(let y)), (.subpageOf(let x), .subpageOf(let y)): return x === y
    default: return false
    }
  }
}

/// The destinations offered on a horizontal page pill after a hold (2026-12-07).
public enum StripPageDropChoice: String, Sendable {
  case folder, subpage

  public func target(on page: BrowserTab) -> StripTarget {
    switch self {
    case .folder: return .folderWith(page)
    case .subpage: return .subpageOf(page)
    }
  }
}

/// A named section destination. Its policy applies even when there is no page to anchor a slot.
public enum StripSectionTarget: Equatable {
  case empty(TabListSection)
  case create(TabListSection)
  case pin

  @MainActor public static func mainCell(for session: TabDragSession, showsCreate: Bool) -> Self? {
    if session.movesGroup { return showsCreate ? .create(.main) : nil }
    return .empty(.main)
  }

  @MainActor public func accepts(_ session: TabDragSession, in workspace: Workspace) -> Bool {
    guard !workspace.isAgents, session.workspace === workspace || session.draggingTab?.isFavorite == true else { return false }
    switch self {
    case .empty, .create(.side): return !session.movesGroup
    case .create(.main): return true
    case .pin: return PinnedSection.isEnabled && !workspace.isQuick
    }
  }

  @MainActor public func prepare(_ session: TabDragSession, in workspace: Workspace) {
    session.clearAttach()
    switch self {
    case .empty(let section): _ = session.enter(.emptyArea(section))
    case .create(let section): session.enterCreatePage(section: section, in: workspace)
    case .pin: session.enterPinnedSection(in: workspace)
    }
  }

  @MainActor @discardableResult
  public func drop(_ session: TabDragSession, in workspace: Workspace, actions: BrowserActions) -> TabDropResolver.Outcome {
    guard accepts(session, in: workspace) else { return .cancelled }
    if session.draggingTab?.isFavorite == true {
      return TabDropResolver.dropFavoriteOnList(session, in: workspace, actions: actions)
    }
    func commit() -> TabDropResolver.Outcome {
      switch self {
      case .empty(let section): return TabDropResolver.dropOnSection(section, session: session, actions: actions)
      case .create(let section): return TabDropResolver.dropOnCreatePage(section, session: session, actions: actions)
      case .pin: return TabDropResolver.dropOnPinnedSection(session: session, actions: actions)
      }
    }
    if let moving = session.draggedFolder, session.roots.isEmpty, session.draggedPosition?.membership == nil {
      return actions.undoableDrop(in: workspace, reordering: moving, commit)
    }
    return commit()
  }
}

/// A strip hit that has passed the source and destination rules. Its slot and depth come from the carried session.
@MainActor
public struct StripPlacement {
  public var target: StripTarget
  public var section: StripSectionTarget? = nil
  public var folder: PageFolder? = nil
  public var divider: UUID? = nil
  public var afterDivider = false
  public var returnsHome: Bool
  public fileprivate(set) var depthGap: Int?
  fileprivate var precedingEmptyFolders: [PageFolder] = []
  fileprivate var followingEmptyFolders: [PageFolder] = []

  public init(target: StripTarget, section: StripSectionTarget? = nil, folder: PageFolder? = nil, returnsHome: Bool = false) {
    self.target = target
    self.section = section
    self.folder = folder
    self.returnsHome = returnsHome
  }

  @discardableResult
  public func drop(_ session: TabDragSession, in workspace: Workspace, actions: BrowserActions) -> TabDropResolver.Outcome {
    if returnsHome { return .cancelled }
    func commit() -> TabDropResolver.Outcome {
      if let section { return section.drop(session, in: workspace, actions: actions) }
      if case .subpageOf(let parent) = target {
        guard parent.workspace === workspace,
              SidebarStripRow.pageDropChoices(over: parent, session: session, actions: actions).contains(.subpage),
              let slot = session.subpageSlot(under: parent), workspace.section(of: slot.tab) == workspace.section(of: parent)
        else { return .cancelled }
        session.clearAttach()
        session.hoveredTarget = nil
        session.place(at: slot)
        session.draggedIsSubTab = true
      }
      if case .folderWith(let page) = target {
        guard SidebarStripRow.pageDropChoices(over: page, session: session, actions: actions).contains(.folder) else { return .cancelled }
        return TabDropResolver.dropOnPage(page, session: session, actions: actions)
      }
      if session.draggingTab?.isFavorite == true {
        return TabDropResolver.dropFavoriteOnList(session, in: workspace, actions: actions)
      }
      if let folder { return TabDropResolver.dropIntoFolder(folder, session: session, actions: actions) }
      return TabDropResolver.dropOnList(session, actions: actions)
    }
    guard let neighbor = followingEmptyFolders.first ?? precedingEmptyFolders.first else {
      if case .gap = target, section == nil, folder == nil, session.draggedPosition?.membership == nil,
         let moving = session.draggedFolder, session.roots.isEmpty {
        return actions.undoableDrop(in: workspace, reordering: moving, commit)
      }
      return commit()
    }
    if let moving = session.draggedFolder, session.roots.isEmpty {
      return actions.undoableDrop(in: workspace, reordering: moving) {
        let result: TabDropResolver.Outcome
        if case .empty(.main)? = section {
          actions.applyPin(false, toFolder: moving)
          result = .reordered
        } else {
          result = commit()
        }
        guard result != .cancelled, moving.workspace === workspace else { return result }
        var folders = workspace.folders.filter { $0 !== moving }
        guard let index = folders.firstIndex(of: neighbor) else { return result }
        moving.setAnchor(neighbor.anchor)
        folders.insert(moving, at: index + (followingEmptyFolders.isEmpty ? 1 : 0))
        workspace.reorderFolders(folders)
        FolderLayout.normalize(workspace)
        return result
      }
    }
    guard let first = session.roots.first, let last = session.roots.last else { return commit() }
    func commitAnchored() -> TabDropResolver.Outcome {
      let result = commit()
      guard result != .cancelled, first.workspace === workspace, first.parent == nil else { return result }
      for folder in precedingEmptyFolders { folder.setAnchor(FolderAnchor(before: first.id)) }
      for folder in followingEmptyFolders { folder.setAnchor(FolderAnchor(after: last.id)) }
      FolderLayout.normalize(workspace)
      return result
    }
    // Keep the conversion's own Undo for a divider or favorite (2026-12-06).
    if session.draggedDivider != nil || session.draggingTab?.isFavorite == true { return commitAnchored() }
    return actions.undoableDrop(in: workspace) {
      commitAnchored()
    }
  }
}

/// A row of the strip: its entries in order and the gaps between them, each gap where a dragged page lands in the list
/// (`DropSlot`): the strip's row (Main's pills, the "Side" label, Side's pills), or a folder's or a page's drawer.
/// Built without the page or folder being dragged, so a slot stands for it. Drops go through the list's own resolver
/// (`TabDropResolver`), so they land, pin and undo as a drop in the list.
@MainActor
public struct SidebarStripRow {
  /// A gap: where a page dropped there goes.
  public struct Gap {
    /// The page next to it and on which side; nil for an empty row (nothing to place by).
    public var slot: DropSlot?
    /// The page lands as a subpage (in a page's drawer).
    public var sub: Bool
    /// In the Side section.
    public var side: Bool
  }

  public init() {}

  public private(set) var entries: [StripRowEntry] = []
  public private(set) var gaps: [Gap] = []
  /// The entry index the Side section starts at (the "Side" label stands before it), if any.
  public private(set) var sideStart: Int?
  private var openFolderID: UUID?

  // MARK: Building

  /// The strip's own row: the pinned pages, Main's pills and folders, then Side's. `dragged` is left out.
  public static func strip(for workspace: Workspace, dragged: StripDragged? = nil, session: TabDragSession? = nil) -> SidebarStripRow {
    let session = session ?? dragged?.session()
    var row = SidebarStripRow()
    let items = SidebarStripItems.items(for: workspace)
    let pinned = items.filter(\.inPinnedSection)
    let pinnedStart = row.gaps.count
    if PinnedSection.isEnabled && !workspace.isQuick && !workspace.isAgents {
      row.addTopLevel(pinned, dragged: dragged, session: session, side: false)
    }
    row.pinnedGaps = pinnedStart..<row.gaps.count
    let main = items.filter { item in
      switch item {
      case .page: return true
      case .folder: return row.pinnedGaps.isEmpty || !item.inPinnedSection
      case .pinned: return row.pinnedGaps.isEmpty
      case .side: return false
      }
    }
    let side = items.filter { if case .side = $0 { return true } else { return false } }
    row.addTopLevel(main, dragged: dragged, session: session, side: false)
    if !side.isEmpty || dragged != nil {
      row.sideStart = row.entries.count
      row.addTopLevel(side, dragged: dragged, session: session, side: true)
    }
    return row
  }

  /// A drawer's list (top to bottom): a folder's pages (a divider's heading before its pages, `headers`; a page's
  /// subpages under it while it's open), or a page and its subpages. `dragged` left out. Each page has the gap before it
  /// and the next one after it; the last, the drawer's end gap.
  public static func drawer(for item: SidebarStripItem, dragged: StripDragged? = nil, session: TabDragSession? = nil) -> SidebarStripRow {
    let session = session ?? dragged?.session()
    var row = SidebarStripRow()
    var waiting: Int?
    func add(_ kind: StripRowEntry.Kind, gap: Int) {
      if let waiting { row.entries[waiting].gapAfter = gap }
      row.entries.append(StripRowEntry(kind: kind, gapBefore: gap, gapAfter: gap))
      waiting = row.entries.count - 1
    }
    /// A page and, while it's open, its subpages under it.
    func family(_ root: BrowserTab, _ tabs: [BrowserTab], membership: FolderMembership?, folder: UUID) {
      let subs = tabs.filter { $0 !== root && session?.isSelected($0) != true }
      let side = root.displayInSideView
      let slot = membership.map { DropSlot(tab: root, above: true, membership: $0) } ?? DropSlot(tab: root, above: true)
      add(.member(root, subpages: subs, group: folder, sub: false), gap: row.addGap(slot, sub: false, side: side))
      guard !root.collapseChildren else { return }
      var last = root
      for sub in subs {
        let under = membership.map { DropSlot(tab: last, above: false, membership: $0) } ?? DropSlot(tab: last, above: false)
        add(.member(sub, subpages: [], group: root.id, sub: true), gap: row.addGap(under, sub: true, side: side))
        last = sub
      }
    }
    switch item {
    case .folder(let folder, _):
      row.openFolderID = folder.id
      var last: (BrowserTab, FolderMembership)?
      var hasProjectedFamilies = false
      for section in FolderLayout.sections(of: folder) {
        let membership = section.membership(in: folder)
        let families = section.families.filter { session?.isSelected($0.root) != true }
        if !families.isEmpty { hasProjectedFamilies = true }
        if let divider = section.divider, divider !== session?.draggedDivider {
          // A heading separates the lower rim of the preceding row from the upper rim of the next row (2026-12-06).
          if let previous = waiting, let (tab, membership) = last {
            row.entries[previous].gapAfter = row.addGap(DropSlot(tab: tab, above: false, membership: membership),
                                                        sub: false, side: false)
            waiting = nil
          }
          row.dividerHeadings[row.entries.count, default: []].append(divider)
          if divider.isCollapsed {
            guard let peek = folder.workspace?.primaryTab, session?.isSelected(peek) != true,
                  families.contains(where: { $0.tabs.contains(peek) }) else { continue }
            add(.member(peek, subpages: [], group: folder.id, sub: peek.parent != nil),
                gap: row.addGap(DropSlot(tab: peek, above: false, membership: membership), sub: false, side: false))
            last = (peek, membership)
            continue
          }
        }
        for f in families {
          family(f.root, f.tabs, membership: membership, folder: folder.id)
          let shown = f.root.collapseChildren ? f.root : (f.tabs.last { session?.isSelected($0) != true } ?? f.root)
          last = (shown, membership)
        }
      }
      let end = row.addGap(last.map { DropSlot(tab: $0.0, above: false, membership: $0.1) }, sub: false, side: false)
      if let waiting { row.entries[waiting].gapAfter = end }
      if !hasProjectedFamilies { row.emptyGroups[end] = folder }
    case .page(let tab, let subs), .side(let tab, let subs), .pinned(let tab, let subs):
      guard session?.isSelected(tab) != true else { return row }
      // The page and its subpages, open whatever the page's own caret says (the drawer is them).
      let side = tab.displayInSideView
      add(.member(tab, subpages: [], group: tab.id, sub: false), gap: row.addGap(DropSlot(tab: tab, above: true), sub: false, side: side))
      var last = tab
      for sub in subs where session?.isSelected(sub) != true {
        add(.member(sub, subpages: [], group: tab.id, sub: true), gap: row.addGap(DropSlot(tab: last, above: false), sub: true, side: side))
        last = sub
      }
      let end = row.addGap(DropSlot(tab: last, above: false), sub: true, side: side)
      if let waiting { row.entries[waiting].gapAfter = end }
    }
    return row
  }

  /// A drawer's divider headings, by the entry index they stand before.
  public private(set) var dividerHeadings: [Int: [PageDivider]] = [:]
  public var headers: [Int: PageDivider] { dividerHeadings.compactMapValues(\.last) }

  private static func isDragged(_ folder: PageFolder, _ dragged: StripDragged?) -> Bool {
    guard case .folder(let f) = dragged else { return false }
    return f === folder
  }

  private mutating func addGap(_ slot: DropSlot?, sub: Bool, side: Bool) -> Int {
    gaps.append(Gap(slot: slot, sub: sub, side: side))
    return gaps.count - 1
  }

  /// Main's or Side's pills, each with the gap before it (above its first page, outside any folder: above a folder's
  /// first page, right above the folder); the section's end gap (below its last page, outside any folder) after the
  /// last. An entry's right-hand gap is the next pill's.
  private mutating func addTopLevel(_ items: [SidebarStripItem], dragged: StripDragged?, session: TabDragSession?, side: Bool) {
    let firstPage = items.lazy.flatMap { $0.pages }.first { session?.isSelected($0) != true }
    var lastPage: BrowserTab?
    /// The entry whose right-hand gap is the next one.
    var waiting: Int?
    for item in items {
      switch item {
      case .folder(let folder, _) where Self.isDragged(folder, dragged): continue
      case .pinned(let tab, _), .page(let tab, _), .side(let tab, _): if session?.isSelected(tab) == true { continue }
      default: break
      }
      let pages = item.pages.filter { session?.isSelected($0) != true }
      // An empty folder has no page of its own to place by: after the page before it, or before the next one.
      let slot = pages.first.map { DropSlot(tab: $0, above: true, membership: nil) }
        ?? lastPage.map { DropSlot(tab: $0, above: false, membership: nil) }
        ?? firstPage.map { DropSlot(tab: $0, above: true, membership: nil) }
      let gap = addGap(slot, sub: false, side: side)
      if pages.isEmpty, case .folder(let folder, _) = item { emptyFolderStarts[gap] = folder }
      if let waiting { entries[waiting].gapAfter = gap }
      entries.append(StripRowEntry(kind: .item(item), gapBefore: gap, gapAfter: gap))
      waiting = entries.count - 1
      if let end = pages.last { lastPage = end }
    }
    let end = addGap(lastPage.map { DropSlot(tab: $0, above: false, membership: nil) }, sub: false, side: side)
    if let waiting { entries[waiting].gapAfter = end }
  }

  /// The Pinned section's gaps (the strip's row): a page dropped in one is pinned there.
  public private(set) var pinnedGaps: Range<Int> = 0..<0

  /// What the "Side" label stands for mid-drag, as the column's Side header does (never a target of its own: the row
  /// under it is): Side's top place, before its first pill; with Side empty, Main's end (the column's empty Side label,
  /// `TabListTable.isOnEmptySideLabel`). Nil without a Side section.
  public var sideLabelGap: Int? {
    guard let start = sideStart else { return nil }
    if entries.indices.contains(start) { return entries[start].gapBefore }
    return gaps.indices.last { !gaps[$0].side }
  }

  public var hasMainEntries: Bool { entries.contains { section(of: $0) == .main } }
  public var hasSideEntries: Bool { entries.contains { section(of: $0) == .side } }
  public var firstMainGap: Int? {
    guard gaps.indices.contains(pinnedGaps.upperBound), !gaps[pinnedGaps.upperBound].side else { return nil }
    return pinnedGaps.upperBound
  }

  /// A header without a named create row hits the first remaining row of its section (2026-12-06).
  public func sectionHeaderGap(_ section: TabListSection) -> Int? {
    switch section {
    case .main:
      if PinnedSection.isEnabled, !hasMainEntries { return firstMainGap }
      return entries.first { self.section(of: $0) != .side }?.gapBefore ?? firstMainGap
    case .side: return sideLabelGap
    }
  }

  /// A header forwards its hit to the leading edge of the first eligible row, including an empty folder (2026-12-07).
  public func projectHeaderGap(_ gap: Int, session: TabDragSession, in workspace: Workspace, library: BrowserLibrary,
                               openFolderID: UUID?) -> StripPlacement? {
    guard let folder = emptyFolderStarts[gap] else {
      return projectGap(gap, session: session, in: workspace, library: library)
    }
    guard !workspace.isAgents, session.draggedFolder !== folder else { return nil }
    _ = session.placeWhileHolding(folder) {
      session.updateOverFolderRow(folder, fractionY: 0, isOpen: openFolderID == folder.id)
    }
    session.draggedIsSubTab = false
    if session.draggedPosition?.membership?.folderID == folder.id { return StripPlacement(target: .folder(folder)) }
    return projectSession(session, in: workspace, library: library, fallback: gap)
  }

  /// Gaps that stand for an empty folder's drawer (no page to place by): a drop there goes into the folder.
  public private(set) var emptyGroups: [Int: PageFolder] = [:]
  public var emptyFolderDropGap: Int? { gaps.indices.last.flatMap { emptyGroups[$0] == nil ? nil : $0 } }

  /// Empty folders that start at each positional boundary, ordered as they are shown.
  private var emptyFolderStarts: [Int: PageFolder] = [:]

  private enum Section { case pinned, main, side }

  private func section(of entry: StripRowEntry) -> Section {
    if pinnedGaps.contains(entry.gapBefore) { return .pinned }
    return gaps.indices.contains(entry.gapBefore) && gaps[entry.gapBefore].side ? .side : .main
  }

  /// The gap `dragged` was lifted from, in the strip's row built without it (`strip(for:dragged:)`), in its own section:
  /// let go there, it stays as it was (a short lift of the only pin keeps its pin; a folder lands on no neighbor). Nil
  /// when it isn't one of the strip's pills.
  public static func home(of dragged: StripDragged, in workspace: Workspace) -> Int? {
    strip(for: workspace, dragged: dragged).home(of: dragged, from: strip(for: workspace))
  }

  private func home(of dragged: StripDragged, from full: SidebarStripRow) -> Int? {
    guard let index = full.entries.firstIndex(where: { $0.dragged == dragged }) else { return nil }
    let section = full.section(of: full.entries[index])
    let before = Set(full.entries[..<index].map(\.id))
    let same = entries.filter { self.section(of: $0) == section }
    if let next = same.first(where: { !before.contains($0.id) }) { return next.gapBefore }
    if let last = same.last { return last.gapAfter }
    // Alone in its section: the section's own place.
    switch section {
    case .pinned: return pinnedGaps.lowerBound
    case .main: return gaps.indices.contains(pinnedGaps.upperBound) ? pinnedGaps.upperBound : nil
    case .side: return gaps.indices.last { gaps[$0].side }
    }
  }

  public static func drawerHome(of dragged: StripDragged, in item: SidebarStripItem)
    -> (gap: Int, divider: UUID?, afterDivider: Bool)? {
    drawer(for: item, dragged: dragged).drawerHome(of: dragged, from: drawer(for: item))
  }

  private func drawerHome(of dragged: StripDragged, from full: SidebarStripRow)
    -> (gap: Int, divider: UUID?, afterDivider: Bool)? {
    guard let source = full.entries.firstIndex(where: { $0.dragged == dragged }) else { return nil }
    let remaining = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    let section = full.entries[source].pages.first.flatMap(FolderLayout.membership(of:))
    // A heading separates even two runs with the same loose membership (2026-12-07).
    let nextHeading = full.dividerHeadings.keys.filter { $0 > source }.min()
    let start = full.dividerHeadings.keys.filter { $0 <= source }.max() ?? full.entries.startIndex
    let end = nextHeading ?? full.entries.endIndex
    func inSection(_ entry: StripRowEntry) -> Bool {
      entry.pages.first.flatMap(FolderLayout.membership(of:)) == section
    }
    if let after = full.entries[(source + 1)..<end].prefix(while: inSection).lazy.compactMap({ remaining[$0.id] }).first {
      return (after.gapBefore, nil, false)
    }
    if let before = full.entries[start..<source].reversed().prefix(while: inSection).lazy.compactMap({ remaining[$0.id] }).first {
      return (before.gapAfter, nil, false)
    }
    // An isolated member reserves its side of the heading, even when several headings share the same gap (2026-12-07).
    let ownDivider = section?.dividerID
    let divider = ownDivider ?? nextHeading.flatMap { full.dividerHeadings[$0]?.first?.id }
    let heading = divider.flatMap { id in dividerHeadings.first { $0.value.contains { $0.id == id } } }
    guard let gap = heading.flatMap({ entries[safe: $0.key]?.gapBefore }) ?? gaps.indices.last else {
      return nil
    }
    return (gap, heading == nil ? nil : divider, heading != nil && ownDivider != nil)
  }

  /// An ordinary pickup keeps the session's membership and its boundary in the visible row (2026-12-07).
  public func projectPickup(of dragged: StripDragged, slot: DropSlot, in workspace: Workspace,
                            drawer item: SidebarStripItem?) -> StripPlacement? {
    guard slot.tab.workspace === workspace else { return nil }
    let match = position(of: slot)
    if let item, match == nil {
      // The loose gap above a divider can draw after the last loose row and commit above the first divider member.
      guard let home = drawerHome(of: dragged, from: Self.drawer(for: item)) else { return nil }
      var placement = StripPlacement(target: .gap(home.gap))
      placement.divider = home.divider
      placement.afterDivider = home.afterDivider
      return placement
    }
    guard let match else {
      // An attached Side page has a logical place in Side and a pill on Main. Draw the pickup next to its visible
      // Side neighbors while the session keeps its anchor for release (2026-12-07).
      guard workspace.attachedMain(of: slot.tab) != nil,
            let home = home(of: dragged, from: Self.strip(for: workspace)), gaps[safe: home]?.side == true else { return nil }
      return StripPlacement(target: .gap(home))
    }
    // Empty folders can repeat the same page anchor. Find which side of them the pickup came from in the live row.
    guard emptyFolderStarts[match] != nil,
          let home = home(of: dragged, from: Self.strip(for: workspace)), home != match, gaps[safe: home]?.slot == slot else {
      return StripPlacement(target: .gap(match))
    }
    var placement = StripPlacement(target: .gap(home))
    (placement.precedingEmptyFolders, placement.followingEmptyFolders) = emptyFolders(around: home)
    return placement
  }

  // MARK: Where a drag lands

  /// What `x` over the row would do, the row laid out with `frames` (by entry id, the slot's frame as `slot`), the slot
  /// standing in gap `current`: on the slot, it stays; over a folder's middle it goes in. Otherwise the pill's halves
  /// give the gap on that side. `ruleX`, the Pinned section's line where it shows: off the pills, its left is the
  /// Pinned section's and its right Main's, so a release lands on the side of the line it shows on.
  public func target(x input: CGFloat, frames: [UUID: ClosedRange<CGFloat>], slot: ClosedRange<CGFloat>?, current: StripTarget?,
                     dragged: StripDragged, ruleX: CGFloat? = nil, sideLabelX: CGFloat? = nil,
                     viewport: ClosedRange<CGFloat>? = nil, canScrollBefore: Bool = false, canScrollAfter: Bool = false) -> StripTarget? {
    let x: CGFloat
    if let viewport {
      guard let clamped = Self.visibleDropCoordinate(in: viewport, at: input, canScrollBefore: canScrollBefore,
                                                     canScrollAfter: canScrollAfter) else { return nil }
      x = clamped
    } else {
      x = input
    }
    if let slot, slot.contains(x), case .gap = current { return current }
    let laid = entries.compactMap { entry in frames[entry.id].map { (entry, $0) } }
    for (entry, frame) in laid where frame.contains(x) {
      guard entry.gapBefore >= 0 else { return current }
      let width = max(1, frame.upperBound - frame.lowerBound)
      let fraction = Double((x - frame.lowerBound) / width)
      if TabDragSession.isRowMiddle(fraction), case .item(.folder(let folder, _)) = entry.kind {
        return .folder(folder)
      }
      return .gap(fraction < 0.5 ? entry.gapBefore : entry.gapAfter)
    }
    // Empty Main ends at the Side label, even when scrolling clips the hairline (2026-12-06).
    let sideStartX = sideLabelX ?? laid.first(where: { section(of: $0.0) == .side })?.1.lowerBound
    if !hasMainEntries, let main = firstMainGap,
       (ruleX.map { x >= $0 } ?? (sideLabelX != nil)),
       sideStartX.map({ x < $0 }) ?? true {
      return .gap(main)
    }
    guard !laid.isEmpty else {
      guard viewport == nil, let last = gaps.indices.last, emptyGroups[last] != nil else { return nil }
      return .gap(last)
    }
    // Between pills or past the ends: the nearest pill's side, on the Pinned line's side the pointer is.
    var movable = laid.filter { $0.0.gapBefore >= 0 }
    let byLine = ruleX != nil && gaps.indices.contains(pinnedGaps.upperBound)
    if let ruleX, byLine {
      let pinnedSide = x < ruleX
      let section = movable.filter { pinnedGaps.contains($0.0.gapBefore) == pinnedSide }
      if pinnedSide, ruleX - x <= 9 { return .gap(pinnedGaps.upperBound - 1) }
      // Nothing of that section in view: its place next to the line (the Pinned section's end, Main's first).
      guard !section.isEmpty else {
        guard viewport == nil || abs(x - ruleX) <= 9 else { return nil }
        return .gap(pinnedSide ? pinnedGaps.upperBound - 1 : pinnedGaps.upperBound)
      }
      movable = section
    }
    guard let first = movable.first, let last = movable.last else { return current }
    if x < first.1.lowerBound {
      let besideSide = (sideLabelX.map { x >= $0 } ?? false) && section(of: first.0) == .side
      guard viewport == nil || first.1.lowerBound - x <= 9 || besideSide
      else { return nil }
      return .gap(first.0.gapBefore)
    }
    if x > last.1.upperBound {
      guard viewport == nil || x - last.1.upperBound < DragEdgeScroll.rowsEndSlack else { return nil }
      // Past the Pinned section's last pill with nothing of Main's left in view: Main's first place, not the Pinned
      // section's end, for what isn't pinned (it pinned the only Main page lifted and let go a little to the right).
      let draggedPinned: Bool
      switch dragged {
      case .page(let tab): draggedPinned = PinnedSection.contains(tab)
      case .folder(let folder): draggedPinned = PinnedSection.isPinned(folder)
      case .divider(let divider): draggedPinned = divider.folder.map(PinnedSection.isPinned) ?? false
      }
      // (With the line in view, its side decides instead.)
      if !byLine, !draggedPinned, pinnedGaps.contains(last.0.gapAfter), gaps.indices.contains(pinnedGaps.upperBound) {
        return .gap(pinnedGaps.upperBound)
      }
      return .gap(last.0.gapAfter)
    }
    let nearest = movable.min { distance(x, $0.1) < distance(x, $1.1) }!
    if let viewport, distance(x, nearest.1) > 9,
       !(nearest.1.contains(viewport.lowerBound) || nearest.1.contains(viewport.upperBound)) { return nil }
    return .gap(x < nearest.1.lowerBound ? nearest.0.gapBefore : nearest.0.gapAfter)
  }

  private func distance(_ x: CGFloat, _ r: ClosedRange<CGFloat>) -> CGFloat {
    x < r.lowerBound ? r.lowerBound - x : x > r.upperBound ? x - r.upperBound : 0
  }

  public static func pageDropChoices(over page: BrowserTab, session: TabDragSession, actions: BrowserActions) -> [StripPageDropChoice] {
    guard let workspace = page.workspace, workspace === session.workspace, !workspace.isAgents, !session.movesGroup,
          let source = session.draggingTab, !source.isFavorite, page.parent == nil, !session.isSelected(page) else { return [] }
    var choices: [StripPageDropChoice] = []
    if FolderLayout.isMain(page), FolderLayout.membership(of: page) == nil, actions.canGroup(session.roots + [page]) {
      choices.append(.folder)
    }
    if session.subpageSlot(under: page) != nil { choices.append(.subpage) }
    return choices
  }

  /// Projects a gap onto the same session the release will use. A measured cross-axis fraction chooses the depth.
  public func projectGap(_ index: Int, session: TabDragSession, in workspace: Workspace, library: BrowserLibrary,
                         fractionAcross: Double? = nil) -> StripPlacement? {
    guard gaps.indices.contains(index) else { return nil }
    let gap = gaps[index]
    guard !session.movesGroup || !gap.side else { return nil }
    let target = StripTarget.gap(index)
    let pinned = pinnedGaps.contains(index)
    let (before, after) = emptyFolders(around: index)
    if let folder = emptyGroups[index] {
      guard !workspace.isAgents, session.draggedFolder !== folder else { return nil }
      session.enter(.folder(folder.id))
      return StripPlacement(target: target, folder: folder)
    }
    if let slot = gap.slot {
      guard slot.tab.workspace === workspace else { return nil }
      if workspace.isAgents {
        guard slot.membership != nil, AgentHub.accepts(session, over: slot.tab, above: slot.above, library: library) else { return nil }
      }
      session.hoveredTarget = nil
      session.place(at: slot)
      session.updateHorizontal(fractionX: workspace.isAgents ? 0 : fractionAcross ?? (gap.sub ? 1 : 0),
                               openFolderID: openFolderID)
      var placement = StripPlacement(target: target)
      if session.movesGroup, let divider = gap.slot.flatMap({ FolderLayout.divider(of: $0.tab) }), slot.membership?.dividerID == divider.id {
        placement = afterDivider(divider, fallback: placement)
      } else if session.movesGroup, let projected = session.draggedPosition, let final = position(of: projected, fallback: index) {
        // Equal page anchors around empty root folders still denote different visual boundaries (2026-12-06).
        if before.isEmpty && after.isEmpty { placement.target = .gap(final) }
      } else if gap.sub {
        placement.depthGap = index
        if session.draggedIsSubTab != true {
          let root = slot.tab.parent ?? slot.tab
          if let last = entries.last(where: { $0.pages.first?.parent === root }) {
            placement.target = .gap(last.gapAfter)
          }
        }
      }
      placement.precedingEmptyFolders = before
      placement.followingEmptyFolders = after
      return placement
    }
    let section: StripSectionTarget = pinned ? .pin : .empty(gap.side ? .side : .main)
    let emptyFolderGap = !workspace.isAgents && !gap.side && session.draggedFolder != nil && session.roots.isEmpty
      && (!before.isEmpty || !after.isEmpty)
    guard emptyFolderGap || section.accepts(session, in: workspace) else { return nil }
    section.prepare(session, in: workspace)
    var placement = StripPlacement(target: target, section: section)
    placement.precedingEmptyFolders = before
    placement.followingEmptyFolders = after
    return placement
  }

  private func emptyFolders(around index: Int) -> (before: [PageFolder], after: [PageFolder]) {
    let pinned = pinnedGaps.contains(index)
    let prior = (0..<index).reversed().prefix { pinnedGaps.contains($0) == pinned && emptyFolderStarts[$0] != nil }
    let next = (index..<gaps.count).prefix { pinnedGaps.contains($0) == pinned && emptyFolderStarts[$0] != nil }
    return (prior.compactMap { emptyFolderStarts[$0] }, next.compactMap { emptyFolderStarts[$0] })
  }

  /// Matches a column slot to a measured visual gap. The caller supplies the original hit as a fallback for a slot
  /// inside a closed pill or outside the current drawer (2026-12-06).
  public func position(of slot: DropSlot, fallback: Int? = nil) -> Int? {
    if let fallback, gaps.indices.contains(fallback), gaps[fallback].slot == slot { return fallback }
    if let match = gaps.firstIndex(where: { $0.slot == slot }) { return match }
    if slot.membership == nil, let entry = entries.first(where: { entry in
      if case .item(let item) = entry.kind { return item.pages.contains { $0 === slot.tab } }
      return entry.id == slot.tab.id
    }) {
      return slot.above ? entry.gapBefore : entry.gapAfter
    }
    return fallback
  }

  /// A group released among a divider's members lands after that divider (2026-12-06).
  public func afterDivider(_ divider: PageDivider, fallback: StripPlacement) -> StripPlacement {
    var placement = fallback
    if let last = entries.last(where: { $0.pages.first.flatMap(FolderLayout.divider(of:)) === divider }) {
      placement.target = .gap(last.gapAfter)
    } else {
      placement.divider = divider.id
      placement.afterDivider = true
    }
    return placement
  }

  /// The first fully exposed pill under a stuck header, or the partly exposed one if there is no other.
  public func firstExposedGap(after edge: CGFloat, frames: [UUID: ClosedRange<CGFloat>]) -> Int? {
    let visible = entries.compactMap { entry in frames[entry.id].map { (entry, $0) } }.filter { $0.1.upperBound > edge }
    return (visible.first { $0.1.lowerBound >= edge } ?? visible.first)?.0.gapBefore
  }

  /// The empty Side label hits Main's last row at its midpoint, with no grouping hold (2026-12-06).
  public func projectEmptySideLabel(session: TabDragSession, in workspace: Workspace, library: BrowserLibrary,
                                    showsCreate: Bool, openFolderID: UUID?) -> StripPlacement? {
    guard !hasSideEntries, let gap = sideLabelGap else { return nil }
    session.keptEmpty = .side
    session.clearAttach()
    if !PinnedSection.isEnabled, showsCreate {
      let create = StripSectionTarget.create(.main)
      guard create.accepts(session, in: workspace) else { return nil }
      create.prepare(session, in: workspace)
      return StripPlacement(target: .gap(gap), section: create)
    }
    if let last = entries.last(where: { section(of: $0) == .main }),
       case .item(.folder(let folder, _)) = last.kind, !workspace.isAgents {
      session.updateOverFolderRow(folder, fractionY: 0.5, isOpen: openFolderID == folder.id)
      session.draggedIsSubTab = false
      if session.draggedPosition?.membership?.folderID == folder.id { return StripPlacement(target: .folder(folder)) }
      return projectSession(session, in: workspace, library: library, fallback: gap)
    }
    return projectGap(gap, session: session, in: workspace, library: library)
  }

  /// Completion of a column rule that chose a folder face or a slot instead of a measured gap.
  public func projectSession(_ session: TabDragSession, in workspace: Workspace, library: BrowserLibrary,
                             fallback: Int? = nil) -> StripPlacement? {
    if let tab = session.attachTarget { return StripPlacement(target: .folderWith(tab)) }
    if let folder = session.folderTarget { return StripPlacement(target: .folder(folder)) }
    if case .folder(let id) = session.hoveredTarget, let folder = workspace.folder(withID: id),
       !workspace.isAgents, session.draggedFolder !== folder {
      return StripPlacement(target: .folder(folder), folder: folder)
    }
    guard let slot = session.draggedPosition, slot.tab.workspace === workspace,
          !workspace.isAgents || (slot.membership != nil && AgentHub.accepts(session, over: slot.tab, above: slot.above, library: library)),
          let index = position(of: slot, fallback: fallback) else { return nil }
    return StripPlacement(target: .gap(index))
  }

  // MARK: The drop

  /// Drops `dragged` at `target` (one Undo, as a drop in the list). Returns whether it moved.
  @discardableResult
  public func drop(_ dragged: StripDragged, at target: StripTarget, actions: BrowserActions) -> Bool {
    switch target {
    case .folder(let folder):
      guard let session = dragged.session() else { return false }
      return TabDropResolver.dropIntoFolder(folder, session: session, actions: actions) != .cancelled
    case .folderWith(let target):
      guard case .page(let page) = dragged else { return false }
      return dropOnPage(page, target, actions: actions) != .cancelled
    case .subpageOf(let page):
      guard let session = dragged.session(), let workspace = page.workspace else { return false }
      return StripPlacement(target: target).drop(session, in: workspace, actions: actions) != .cancelled
    case .gap(let index):
      guard let session = dragged.session(), let workspace = session.workspace,
            let placement = projectGap(index, session: session, in: workspace, library: actions.library) else { return false }
      return placement.drop(session, in: workspace, actions: actions) != .cancelled
    }
  }

  /// `page` let go on `target`'s middle once it was held there: a folder of the two where `target` is, or into
  /// `target`'s folder (one Undo; `.madeFolder` names the new folder, for its name to be typed).
  @discardableResult
  public func dropOnPage(_ page: BrowserTab, _ target: BrowserTab, actions: BrowserActions) -> TabDropResolver.Outcome {
    guard let workspace = target.workspace else { return .cancelled }
    return StripPlacement(target: .folderWith(target)).drop(TabDragSession(draggingTab: page), in: workspace, actions: actions)
  }

  /// A favorite dragged off its tiles and let go at `target` (`workspace`'s strip or drawer): it leaves the favorites and
  /// lands there, as one let go over the column's list does (`TabDropResolver.dropFavoriteOnList`; its Undo is that
  /// drop's). A favorite pairs with nothing. Returns whether it left the favorites.
  @discardableResult
  public func dropFavorite(_ tab: BrowserTab, at target: StripTarget, in workspace: Workspace, actions: BrowserActions) -> Bool {
    let session = TabDragSession(draggingTab: tab)
    switch target {
    case .folder(let folder):
      session.hoveredTarget = .folder(folder.id)
    case .folderWith, .subpageOf:
      return false
    case .gap(let index):
      guard let placement = projectGap(index, session: session, in: workspace, library: actions.library) else { return false }
      return placement.drop(session, in: workspace, actions: actions) == .unfavorited
    }
    return TabDropResolver.dropFavoriteOnList(session, in: workspace, actions: actions) == .unfavorited
  }

}

extension SidebarStripRow {
  /// The visible pill beside a create target. Empty folders can share its gap's page and side (2026-12-07).
  public func entry(beside slot: DropSlot) -> StripRowEntry? {
    guard slot.membership == nil else { return nil }
    return entries.first { $0.id == slot.tab.id || $0.pages.contains { $0 === slot.tab } }
  }

  /// A scrollable edge can hit the exposed part of a row, up to the scroll band's overhang (2026-12-07).
  public static func visibleDropCoordinate(in viewport: ClosedRange<CGFloat>, at point: CGFloat,
                                           canScrollBefore: Bool, canScrollAfter: Bool) -> CGFloat? {
    if viewport.contains(point) { return point }
    let before = point < viewport.lowerBound
    let edge = before ? viewport.lowerBound : viewport.upperBound
    guard before ? canScrollBefore : canScrollAfter, abs(point - edge) <= DragEdgeScroll.bottomZoneOverhang else { return nil }
    return edge
  }
}
