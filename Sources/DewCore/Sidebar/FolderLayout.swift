import Foundation

/// Folders in the Main section (`PageFolder`): which pages show in which folder, where everything shows, and keeping
/// `Workspace.tabs` in that order. The Pinned section (`PinnedSection`: pinned pages and pinned folders, above the
/// hairline) shows first.
///
/// A Main page (a root, with its subpages) is in the folder it names (`BrowserTab.membership`) when that folder is its
/// workspace's; a divider the folder doesn't have counts as none (loose in the folder). A folder shows where its first
/// page is, with all of its pages in their order: loose ones where they are, and each divider (a box)
/// where its first page is, with all of its pages. An empty folder or divider shows at its anchor. Pages outside folders
/// show where they are. Everything that moves pages keeps a folder's pages, and a divider's, together in
/// `Workspace.tabs` (`normalize`), so that order is the order they show in; the rows group them whatever happens anyway.
@MainActor
public enum FolderLayout {
  // MARK: Membership

  /// The section a Main page shows in: its own page's (a subpage's parent's), when its folder is the workspace's.
  public static func membership(of tab: BrowserTab) -> FolderMembership? {
    let root = tab.parent ?? tab
    guard let workspace = root.workspace, isMain(root) else { return nil }
    return resolve(root.membership, in: workspace)
  }

  public static func folder(of tab: BrowserTab) -> PageFolder? {
    guard let m = membership(of: tab) else { return nil }
    return tab.workspace?.folder(withID: m.folderID)
  }

  public static func divider(of tab: BrowserTab) -> PageDivider? {
    guard let m = membership(of: tab), let id = m.dividerID else { return nil }
    return tab.workspace?.folder(withID: m.folderID)?.divider(withID: id)
  }

  /// `membership` as it shows in `workspace`: nil when the folder isn't the workspace's; loose in the folder when the
  /// divider isn't the folder's.
  public static func resolve(_ membership: FolderMembership?, in workspace: Workspace) -> FolderMembership? {
    guard let membership, let folder = workspace.folder(withID: membership.folderID) else { return nil }
    return FolderMembership(folderID: folder.id, dividerID: membership.dividerID.flatMap { folder.divider(withID: $0)?.id })
  }

  /// Folders are in the Main section only.
  public static func isMain(_ tab: BrowserTab) -> Bool { !tab.displayInSideView }

  // MARK: What shows where

  /// A page and its subpages, as listed.
  public struct Family {
    public var root: BrowserTab
    public var tabs: [BrowserTab]
    public init(root: BrowserTab, tabs: [BrowserTab]) {
      self.root = root
      self.tabs = tabs
    }
  }

  /// A folder's item: a run of its loose pages (`divider` nil), or a divider with its pages.
  public struct Section {
    public var divider: PageDivider?
    public var families: [Family]
    public init(divider: PageDivider?, families: [Family]) {
      self.divider = divider
      self.families = families
    }
    public func membership(in folder: PageFolder) -> FolderMembership { FolderMembership(folderID: folder.id, dividerID: divider?.id) }
  }

  /// Pages being dragged, or just dropped (`pages`), and whether their slot is above the page it's by (`aboveSlot`) or
  /// below it. Folders without pages next to them keep their places (`placedEntries`).
  public struct Away: Sendable {
    public var pages: Set<UUID>
    public var aboveSlot: Bool
    public init(pages: Set<UUID>, aboveSlot: Bool) {
      self.pages = pages
      self.aboveSlot = aboveSlot
    }
    public static let empty = Away(pages: [], aboveSlot: true)
  }

  /// One item of the Main section as it shows: a page outside folders, or a folder with its sections, top to bottom (runs
  /// of loose pages and dividers; none for a folder without pages or dividers).
  public enum Entry {
    case page(Family)
    case folder(PageFolder, sections: [Section])

    public var families: [Family] {
      switch self {
      case .page(let family): return [family]
      case .folder(_, let sections): return sections.flatMap(\.families)
      }
    }

    public var folder: PageFolder? { if case .folder(let f, _) = self { return f } else { return nil } }
  }

  /// `list` (Main pages in order, each page's subpages after it) as it shows. `isRoot` says which pages start a family
  /// (the dragged page may show as a page or a subpage, `SidebarRowsBuilder`); `membership` gives a family's section.
  ///
  /// The Pinned section comes first (`PinnedSection`): the entries above the hairline, in their order, then the rest in
  /// theirs. `pinnedRoot` and `pinnedFolder` say which those are when it isn't the page's or the folder's own lock (the
  /// dragged page shows on the side of its slot).
  /// `anchor`: where a folder without pages is when it isn't its own anchor (a dragged one shows where it would land,
  /// `anchor(at:)`).
  public static func entries(_ list: [BrowserTab], folders: [PageFolder],
                             isRoot: ((BrowserTab) -> Bool)? = nil,
                             pinnedRoot: ((BrowserTab) -> Bool)? = nil,
                             pinnedFolder: ((PageFolder) -> Bool)? = nil,
                             anchor: ((PageFolder) -> FolderAnchor)? = nil,
                             away: Away = .empty,
                             membership: (BrowserTab) -> FolderMembership?) -> [Entry] {
    let placed = placedEntries(list, folders: folders, isRoot: isRoot, anchor: anchor, away: away, membership: membership)
    func pinned(_ entry: Entry) -> Bool {
      switch entry {
      case .page(let family): return pinnedRoot?(family.root) ?? family.root.pinned
      case .folder(let folder, _): return pinnedFolder?(folder) ?? folder.isPinned
      }
    }
    // (Not with Classic sidebar on: the list's own order, as before the Pinned section.)
    guard PinnedSection.isEnabled, placed.contains(where: pinned) else { return placed }
    return placed.filter(pinned) + placed.filter { !pinned($0) }
  }

  /// Where a folder without pages dropped on `slot`, outside folders, shows: right above the slot's page (its family, or
  /// the folder it's the first page of), or right after it. Its drop sets it (`TabDropResolver.dropFolder`) and its drag
  /// shows it by it (`SidebarRowsBuilder`), so it shows where it lands; among folders without pages in the same place, in
  /// the folders' order, as always.
  public static func anchor(at slot: DropSlot) -> FolderAnchor {
    let root = slot.tab.parent ?? slot.tab
    return slot.above ? FolderAnchor(before: root.id) : FolderAnchor(after: root.id)
  }

  /// The entries where their pages are in `list` (and the folders without pages at their anchors), before the Pinned
  /// section is put first.
  private static func placedEntries(_ list: [BrowserTab], folders: [PageFolder],
                                    isRoot: ((BrowserTab) -> Bool)?, anchor anchorOf: ((PageFolder) -> FolderAnchor)?, away: Away,
                                    membership: (BrowserTab) -> FolderMembership?) -> [Entry] {
    var families: [Family] = []
    for tab in list {
      if isRoot?(tab) ?? (tab.parent == nil) || families.isEmpty {
        families.append(Family(root: tab, tabs: [tab]))
      } else {
        families[families.count - 1].tabs.append(tab)
      }
    }
    var byID: [UUID: PageFolder] = [:]
    for folder in folders where byID[folder.id] == nil { byID[folder.id] = folder }

    var entries: [Entry] = []
    var placeOf: [UUID: Int] = [:]
    var inFolder: [UUID: [(family: Family, divider: PageDivider?)]] = [:]
    for family in families {
      guard let m = membership(family.root), let folder = byID[m.folderID] else {
        entries.append(.page(family))
        continue
      }
      if placeOf[folder.id] == nil {
        placeOf[folder.id] = entries.count
        entries.append(.folder(folder, sections: []))
      }
      inFolder[folder.id, default: []].append((family, m.dividerID.flatMap(folder.divider(withID:))))
    }
    func sections(_ folder: PageFolder) -> [Section] { Self.sections(of: folder, inFolder[folder.id] ?? []) }
    for (id, index) in placeOf {
      guard let folder = byID[id] else { continue }
      entries[index] = .folder(folder, sections: sections(folder))
    }

    // Folders without pages, at their anchors (in the folders' order where several share a place).
    let empty = folders.filter { placeOf[$0.id] == nil && byID[$0.id] === $0 }
    guard !empty.isEmpty else { return entries }
    func index(holding id: UUID?) -> Int? {
      guard let id else { return nil }
      return entries.firstIndex { $0.families.contains { $0.root.id == id } }
    }
    var placed: [Int: [Entry]] = [:]
    for folder in empty {
      let anchor = anchorOf?(folder) ?? folder.anchor
      // A page under it and none above it (`normalize`'s anchor at the top): the top while that page is away.
      let top = anchor.before != nil && anchor.after == nil
      // A page next to it that's being dragged (`away`) doesn't take it along: it stays by the page on its other side, as
      // the drag's gaps see it (`entries(of:excluding:)`). It went with the page under the slot, so the rows moved under
      // a still pointer and the slot flipped between two places.
      let before = anchor.before.flatMap { away.pages.contains($0) ? nil : $0 }
      let after = anchor.after.flatMap { away.pages.contains($0) ? nil : $0 }
      var at = index(holding: before) ?? index(holding: after).map { $0 + 1 } ?? (top ? 0 : entries.count)
      // The dragged pages are right next to the page their slot is by, the folder on their other side: put the other
      // way, the folder's row came between them and the pointer, which then hovered the folder, not that page.
      if !away.pages.isEmpty {
        func isAway(_ i: Int) -> Bool {
          guard entries.indices.contains(i), case .page(let family) = entries[i] else { return false }
          return away.pages.contains(family.root.id)
        }
        if away.aboveSlot {
          while isAway(at - 1) { at -= 1 }
        } else {
          while isAway(at) { at += 1 }
        }
      }
      placed[at, default: []].append(.folder(folder, sections: sections(folder)))
    }
    var out: [Entry] = []
    out.reserveCapacity(entries.count + empty.count)
    for (i, entry) in entries.enumerated() {
      out += placed[i] ?? []
      out.append(entry)
    }
    out += placed[entries.count] ?? []
    return out
  }

  /// A folder's items from its pages in order (`pages`, each with its divider): loose pages where they are, a divider
  /// where its first page is with all of its pages, and the dividers without pages at their anchors (`placeEmpty`).
  private static func sections(of folder: PageFolder, _ pages: [(family: Family, divider: PageDivider?)]) -> [Section] {
    var out: [Section] = []
    var boxOf: [ObjectIdentifier: Int] = [:]
    for (family, divider) in pages {
      if let divider {
        if let i = boxOf[ObjectIdentifier(divider)] {
          out[i].families.append(family)
        } else {
          boxOf[ObjectIdentifier(divider)] = out.count
          out.append(Section(divider: divider, families: [family]))
        }
      } else if let last = out.indices.last, out[last].divider == nil {
        out[last].families.append(family)
      } else {
        out.append(Section(divider: nil, families: [family]))
      }
    }
    for divider in folder.dividers where boxOf[ObjectIdentifier(divider)] == nil { placeEmpty(divider, in: &out, folder: folder) }
    return out
  }

  /// Puts a divider without pages among the folder's items: before its anchor's `before` page (after the divider that
  /// page is in, unless it's that one's first page; splitting a run of loose pages), else after its `after` page (after
  /// the ones without pages already there, which come first in the folder's order). Neither page in the folder (gone
  /// from it, or stored before dividers were boxes, when they all came after the folder's loose pages): right after
  /// the divider before it, else before the first one, else at the end.
  private static func placeEmpty(_ divider: PageDivider, in out: inout [Section], folder: PageFolder) {
    let item = Section(divider: divider, families: [])
    func find(_ id: UUID?) -> (section: Int, family: Int)? {
      guard let id else { return nil }
      for (i, section) in out.enumerated() {
        if let j = section.families.firstIndex(where: { $0.root.id == id }) { return (i, j) }
      }
      return nil
    }
    /// Before family `j` of section `i` (`j` past the end: after it).
    func insert(_ i: Int, _ j: Int) {
      let section = out[i]
      if j == 0 {
        out.insert(item, at: i)
      } else if j >= section.families.count || section.divider != nil {
        var at = i + 1
        while at < out.count, out[at].divider != nil, out[at].families.isEmpty { at += 1 }
        out.insert(item, at: at)
      } else {
        out[i].families = Array(section.families[..<j])
        out.insert(contentsOf: [item, Section(divider: nil, families: Array(section.families[j...]))], at: i + 1)
      }
    }
    let anchor = divider.anchor
    if let at = find(anchor.before) {
      insert(at.section, at.family)
    } else if let at = find(anchor.after) {
      insert(at.section, at.family + 1)
    } else if let previous = folder.dividers.firstIndex(of: divider).flatMap({ $0 > 0 ? folder.dividers[$0 - 1] : nil }),
              let i = out.firstIndex(where: { $0.divider === previous }) {
      out.insert(item, at: i + 1)
    } else {
      out.insert(item, at: out.firstIndex { $0.divider != nil } ?? out.count)
    }
  }

  #if DEBUG
  /// Unit tests: how many times a workspace's pages were walked for their entries (`entries(of:)`).
  static var walks = 0
  #endif

  /// `workspace`'s Main pages as they show.
  public static func entries(of workspace: Workspace, excluding excluded: (BrowserTab) -> Bool = { _ in false },
                             away: Away = .empty) -> [Entry] {
    #if DEBUG
    walks += 1
    #endif
    let folders = workspace.folders
    if folders.isEmpty {
      return entries(workspace.tabs.filter { isMain($0) && !excluded($0) }, folders: folders, away: away,
                     membership: { _ in nil })
    }
    var folderByID: [UUID: PageFolder] = [:]
    folderByID.reserveCapacity(folders.count)
    for folder in folders where folderByID[folder.id] == nil { folderByID[folder.id] = folder }
    return entries(workspace.tabs.filter { isMain($0) && !excluded($0) }, folders: folders, away: away,
                   membership: { tab in
                     guard let m = tab.membership, let folder = folderByID[m.folderID] else { return nil }
                     return FolderMembership(folderID: folder.id, dividerID: m.dividerID.flatMap { folder.divider(withID: $0)?.id })
                   })
  }

  /// The Main pages as they show, top to bottom (subpages after their page). By default (`hidden` true) the pages a
  /// collapsed folder or divider hides are left out, but `keeping` (the page shown, which peeks out of its closed
  /// folder); `hidden: false` lists them all.
  public static func shownOrder(of workspace: Workspace, hidden: Bool = true, keeping: BrowserTab? = nil) -> [BrowserTab] {
    var out: [BrowserTab] = []
    for entry in entries(of: workspace) {
      switch entry {
      case .page(let family):
        out += family.tabs
      case .folder(let folder, let sections):
        for section in sections {
          let closed = folder.isCollapsed || section.divider?.isCollapsed == true
          for family in section.families {
            if !hidden || !closed {
              out += family.tabs
            } else if let keeping, family.tabs.contains(keeping) {
              out.append(keeping)
            }
          }
        }
      }
    }
    return out
  }

  /// `workspace`'s folders as they show, top to bottom.
  public static func shownFolders(of workspace: Workspace) -> [PageFolder] {
    entries(of: workspace).compactMap(\.folder)
  }

  /// The folder's items as they show, top to bottom.
  public static func sections(of folder: PageFolder) -> [Section] {
    guard let workspace = folder.workspace else { return [] }
    for case .folder(let f, let sections) in entries(of: workspace) where f === folder { return sections }
    return []
  }

  /// The folder's pages (subpages too), top to bottom.
  public static func pages(in folder: PageFolder) -> [BrowserTab] {
    guard let workspace = folder.workspace else { return [] }
    for entry in entries(of: workspace) where entry.folder === folder { return entry.families.flatMap(\.tabs) }
    return []
  }

  /// The folder's pages (not subpages), top to bottom.
  public static func rootPages(in folder: PageFolder) -> [BrowserTab] {
    pages(in: folder).filter { $0.parent == nil }
  }

  /// The divider's pages (subpages too), top to bottom.
  public static func pages(under divider: PageDivider) -> [BrowserTab] {
    guard let folder = divider.folder, let workspace = folder.workspace else { return [] }
    for entry in entries(of: workspace) {
      guard case .folder(let f, let sections) = entry, f === folder else { continue }
      return sections.first { $0.divider === divider }?.families.flatMap(\.tabs) ?? []
    }
    return []
  }

  // MARK: Places between pages

  /// A gap between the Main pages as they show: the dragged pages land there, in `membership`.
  public struct Gap: Equatable {
    /// The page right under the gap (it goes above it), or nil: under the last Main page.
    public var below: BrowserTab?
    /// The last Main page (subpage included) when there's nothing under the gap; nil when Main has no pages.
    public var last: BrowserTab?
    public var membership: FolderMembership?

    public static func == (a: Gap, b: Gap) -> Bool { a.below === b.below && a.last === b.last && a.membership == b.membership }
  }

  /// The top (`atEnd` false) or the end of a divider's pages, or of the whole folder (`divider` nil, loose there),
  /// leaving out `excluded` (the dragged pages). A divider or folder without pages has its gap where it shows.
  public static func gap(in folder: PageFolder, divider: PageDivider?, atEnd: Bool,
                         excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Gap? {
    guard let workspace = folder.workspace else { return nil }
    let entries = entries(of: workspace, excluding: excluded)
    let flat = entries.flatMap(\.families)
    guard let place = entries.firstIndex(where: { $0.folder === folder }), case .folder(_, let sections) = entries[place] else {
      return nil
    }
    var upTo = atEnd ? sections[...] : []
    if let divider {
      guard let target = sections.firstIndex(where: { $0.divider === divider }) else { return nil }
      upTo = sections.prefix(atEnd ? target + 1 : target)
    }
    let before = entries[..<place].reduce(0) { $0 + $1.families.count }
    let index = before + upTo.reduce(0) { $0 + $1.families.count }
    let membership = FolderMembership(folderID: folder.id, dividerID: divider?.id)
    return Gap(below: flat[safe: index]?.root, last: index < flat.count ? nil : flat.last?.tabs.last, membership: membership)
  }

  /// Right after the divider's pages, loose in its folder (`excluding` the dragged pages): where a divider or folder
  /// dropped among its pages goes (one level of dividers).
  public static func gap(after divider: PageDivider, excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Gap? {
    guard let folder = divider.folder, var gap = gap(in: folder, divider: divider, atEnd: true, excluding: excluded) else { return nil }
    gap.membership = FolderMembership(folderID: folder.id)
    return gap
  }

  /// The gap `slot` stands for as the list shows (`excluding` the dragged pages): above its page when it's above it and
  /// it's no subpage, else above the page after it and its subpages, else after the last page; nil when its page is a
  /// dragged one. A folder or divider dropped there in a folder splits the slot's section at `below` when it's in it.
  public static func gap(at slot: DropSlot, excluding excluded: (BrowserTab) -> Bool) -> Gap? {
    guard let workspace = slot.tab.workspace else { return nil }
    let families = entries(of: workspace, excluding: excluded).flatMap(\.families)
    guard let i = families.firstIndex(where: { $0.tabs.contains { $0 === slot.tab } }) else { return nil }
    let below = slot.above && families[i].root === slot.tab ? families[i] : families[safe: i + 1]
    return Gap(below: below?.root, last: below == nil ? families.last?.tabs.last : nil, membership: slot.membership)
  }

  /// Right above the folder, outside it (`excluding` the dragged pages).
  public static func gap(above folder: PageFolder, excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Gap? {
    guard var gap = gap(in: folder, divider: nil, atEnd: false, excluding: excluded) else { return nil }
    gap.membership = nil
    return gap
  }

  /// The page row right above `slot` in the Main section as it shows (`excluding` the dragged pages): the one a page
  /// dropped there indented becomes a subpage of. Nil when it isn't in the slot's section (a page can't be indented into
  /// another folder or divider, or out of one).
  /// `pinned` (nil: not checked): the slot's side of the hairline; a page on the other side isn't the one above it (the
  /// first page under the hairline is never indented under the last pinned one, `PinnedSection`).
  public static func pageAbove(_ tab: BrowserTab, above: Bool, membership: FolderMembership?, pinned: Bool? = nil,
                               excluding excluded: (BrowserTab) -> Bool) -> BrowserTab? {
    guard let workspace = tab.workspace, isMain(tab) else { return nil }
    if !above { return pinned.map { PinnedSection.contains(tab) == $0 } ?? true ? tab : nil }
    var previous: BrowserTab?
    for entry in entries(of: workspace, excluding: excluded) {
      for family in entry.families {
        for t in family.tabs {
          if t === tab {
            guard let previous, sectionKey(previous, in: workspace) == membership.map(SectionKey.init) else { return nil }
            if let pinned, PinnedSection.contains(previous) != pinned { return nil }
            return previous
          }
          previous = t
        }
      }
    }
    return nil
  }

  private struct SectionKey: Equatable {
    var folderID: UUID
    var dividerID: UUID?
    init(_ m: FolderMembership) {
      folderID = m.folderID
      dividerID = m.dividerID
    }
  }

  private static func sectionKey(_ tab: BrowserTab, in workspace: Workspace) -> SectionKey? {
    resolve((tab.parent ?? tab).membership, in: workspace).map(SectionKey.init)
  }

  // MARK: Keeping the order

  /// Puts each folder's pages together in `Workspace.tabs` where they show (each divider's together too), leaving every
  /// other page in its place, and notes where each folder and divider is (their anchors, for when they're emptied, or
  /// lose the page they were placed by while empty), with the folder's dividers in the order they show.
  public static func normalize(_ workspace: Workspace) { normalize(workspace, away: .empty) }

  /// True when the Main tabs in `array` already appear in the exact order of `desired` (zero allocations on steady state).
  private static func mainTabsMatch(_ array: [BrowserTab], desired: [Family]) -> Bool {
    var idx = 0
    let count = array.count
    for family in desired {
      for tab in family.tabs {
        while idx < count && !isMain(array[idx]) { idx += 1 }
        guard idx < count, array[idx] === tab else { return false }
        idx += 1
      }
    }
    while idx < count {
      if isMain(array[idx]) { return false }
      idx += 1
    }
    return true
  }

  /// `normalize`, with `away` the pages a drag just dropped: the folders without pages they were next to stay where the
  /// drag showed them (`placedEntries`).
  public static func normalize(_ workspace: Workspace, away: Away) {
    // Without folders there's still the Pinned section to put first (not with Classic sidebar on).
    guard !workspace.folders.isEmpty || (PinnedSection.isEnabled && workspace.tabs.contains(where: \.pinned)) else { return }
    let entries = entries(of: workspace, away: away)
    let desired = entries.flatMap(\.families)
    var array = workspace.tabs
    var changed = false
    if !mainTabsMatch(array, desired: desired) {
      var previousLast: BrowserTab?
      for family in desired {
        let start = previousLast.flatMap { last in array.firstIndex { $0 === last }.map { $0 + 1 } } ?? 0
        let nextMain = array[start...].first(where: isMain)
        if nextMain !== family.root {
          let moving = Set(family.tabs.map(ObjectIdentifier.init))
          array.removeAll { moving.contains(ObjectIdentifier($0)) }
          let at = previousLast.flatMap { last in array.firstIndex { $0 === last }.map { $0 + 1 } }
            ?? array.firstIndex(where: isMain) ?? array.count
          array.insert(contentsOf: family.tabs, at: at)
        }
        previousLast = family.tabs.last
      }
      changed = true
    }
    if changed { workspace.reorderTabs(array) }
    guard !workspace.folders.isEmpty else { return }
    noteAnchors(entries)
  }

  /// `normalize` for `tab`, a page outside folders just put first under the hairline (`CreateTabUseCase.Placement`'s
  /// `.sectionTop`: a Dew Agent chat), from `before`, the entries as they were right before it went in: the walk that
  /// found the hairline's place serves for the order after it too, rather than walking the pages again. Applies only
  /// while no folder is without pages (those are placed by anchors the new page can move, `putFirstUnderHairline`) and
  /// the pages are in order with the new one first under the hairline; true when it did. Else it changes nothing, and
  /// the caller normalizes as usual.
  static func normalize(_ workspace: Workspace, puttingFirstUnderHairline tab: BrowserTab, before: [Entry]) -> Bool {
    guard PinnedSection.isEnabled, tab.workspace === workspace, tab.parent == nil, isMain(tab), !tab.pinned,
          membership(of: tab) == nil, !before.contains(where: { $0.families.isEmpty }) else { return false }
    var entries = before
    let at = entries.firstIndex { !PinnedSection.holds($0) } ?? entries.count
    // A subpage first in the list (its page not a Main page) starts a family of its own only while it's first: under the
    // new page it's that page's subpage, and the families change.
    guard entries[at...].first?.families.first?.root.parent == nil else { return false }
    entries.insert(.page(Family(root: tab, tabs: [tab])), at: at)
    // In order, the new page where it shows: these are the entries a walk now would give, and nothing moves.
    guard mainTabsMatch(workspace.tabs, desired: entries.flatMap(\.families)) else { return false }
    if !workspace.folders.isEmpty { noteAnchors(entries) }
    return true
  }

  /// Notes each folder's anchors (and its dividers' order and anchors) from where `entries` show it.
  private static func noteAnchors(_ entries: [Entry]) {
    // Anchors: the pages around each folder, where it shows, on its own side of the hairline (a pinned folder without
    // pages at the Pinned section's end isn't placed by the first page under the hairline: the next page pinned would
    // show above it).
    for (i, entry) in entries.enumerated() {
      guard case .folder(let folder, let sections) = entry else { continue }
      let above = PinnedSection.holds(entry)
      func neighbor(_ other: Entry) -> Bool { !other.families.isEmpty && PinnedSection.holds(other) == above }
      folder.setAnchor(FolderAnchor(before: entries[(i + 1)...].first(where: neighbor)?.families.first?.root.id,
                                    after: entries[..<i].last(where: neighbor)?.families.last?.root.id))
      folder.setDividerOrder(sections.compactMap(\.divider))
      for (j, section) in sections.enumerated() {
        guard let divider = section.divider else { continue }
        divider.setAnchor(FolderAnchor(before: sections[(j + 1)...].first { !$0.families.isEmpty }?.families.first?.root.id,
                                       after: sections[..<j].last { !$0.families.isEmpty }?.families.last?.root.id))
      }
    }
  }

  /// Load / cloud repair: memberships of folders the workspace doesn't have, or dividers their folder doesn't have, are
  /// dropped, subpages take their parent's, and the order is normalized. A membership of a folder in `elsewhere` (another
  /// workspace's) stays as it is: the folder moved there on another Mac and the page's own move hasn't arrived yet
  /// (`BrowserActions.moveFolder`); it shows loose here until it does, and goes back in the folder when it comes.
  public static func repair(_ workspace: Workspace, elsewhere: Set<UUID> = []) {
    if workspace.folders.isEmpty {
      for tab in workspace.tabs where tab.folderID != nil || tab.dividerID != nil {
        let root = tab.parent ?? tab
        let kept = root.folderID.map(elsewhere.contains) == true ? root.membership : nil
        if tab.membership != kept { tab.setMembership(kept) }
      }
    } else {
      var folderByID: [UUID: PageFolder] = [:]
      folderByID.reserveCapacity(workspace.folders.count)
      for folder in workspace.folders where folderByID[folder.id] == nil { folderByID[folder.id] = folder }
      for tab in workspace.tabs {
        if let parent = tab.parent {
          if tab.membership != parent.membership { tab.setMembership(parent.membership) }
          continue
        }
        guard let membership = tab.membership else { continue }
        let resolved: FolderMembership?
        if let folder = folderByID[membership.folderID] {
          resolved = FolderMembership(folderID: folder.id, dividerID: membership.dividerID.flatMap { folder.divider(withID: $0)?.id })
        } else if elsewhere.contains(membership.folderID) {
          continue
        } else {
          resolved = nil
        }
        if resolved != membership { tab.setMembership(resolved) }
      }
    }
    normalize(workspace)
  }

  // MARK: Keyboard moves

  /// What moving a Main page one place up or down does around folders (nil: an ordinary move among its neighbors).
  public enum Move: Equatable {
    /// It changes section where it is: into the folder or divider above or below, or out of it. `leaving` is the divider
    /// it leaves, which stays on the side it came from.
    case join(FolderMembership?, leaving: PageDivider? = nil)
    /// It jumps over a closed folder.
    case jump(over: PageFolder, up: Bool)
  }

  /// A page's move up (or down) at a folder's or divider's edge: the first page of a divider goes out of it, loose above
  /// it; a loose page goes into the divider above (at its end) or below (at its top), and at the folder's edge out of it;
  /// a page under an open (or empty) folder goes into it, at its end; over a closed one it jumps. Subpages move among
  /// their siblings as before (nil).
  public static func move(_ tab: BrowserTab, up: Bool) -> Move? {
    guard tab.parent == nil, let workspace = tab.workspace, isMain(tab) else { return nil }
    let entries = entries(of: workspace)
    guard let at = entries.firstIndex(where: { $0.families.contains { $0.root === tab } }) else { return nil }
    switch entries[at] {
    case .folder(let folder, let sections):
      guard let s = sections.firstIndex(where: { $0.families.contains { $0.root === tab } }) else { return nil }
      let families = sections[s].families
      let edge = up ? families.first?.root === tab : families.last?.root === tab
      guard edge else { return nil }
      if let divider = sections[s].divider { return .join(FolderMembership(folderID: folder.id), leaving: divider) }
      let next = up ? s - 1 : s + 1
      guard sections.indices.contains(next) else { return .join(nil) }
      return .join(sections[next].membership(in: folder))
    case .page:
      guard let neighbor = entries[safe: up ? at - 1 : at + 1], case .folder(let folder, let sections) = neighbor else { return nil }
      // Not across the hairline: a page under it never goes into a pinned folder above it, nor a pinned page into a
      // folder under it (`BrowserActions.moveTabUp` stops there).
      guard PinnedSection.isPinned(folder) == PinnedSection.holds(entries[at]) else { return nil }
      if folder.isCollapsed && sections.contains(where: { !$0.families.isEmpty }) { return .jump(over: folder, up: up) }
      // Up: at the end of the folder (its last item); down: at its top (its first).
      return .join((up ? sections.last : sections.first)?.membership(in: folder) ?? FolderMembership(folderID: folder.id))
    }
  }
}
