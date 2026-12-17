import Foundation
import Observation

/// Where the dragged page would land: next to `tab`, above or below it (the projection anchor), in `membership`'s folder
/// section (`FolderLayout`): next to a page, its section; above a folder's first page, in the folder or right above it.
/// In Main it's on one side of the hairline (`pinned`, `PinnedSection`): the page dropped there takes that side's lock.
/// The Side section has no line: a slot there is never pinned.
public struct DropSlot: Equatable {
  public var tab: BrowserTab
  public var above: Bool
  public var membership: FolderMembership?
  /// Above Main's hairline: in the Pinned section.
  public var pinned: Bool
  /// In `tab`'s section.
  @MainActor
  public init(tab: BrowserTab, above: Bool) {
    self.init(tab: tab, above: above, membership: FolderLayout.membership(of: tab))
  }
  /// `pinned` nil: the side of the slot's folder, else of `tab`. Given where the page next to the slot is on the other
  /// side (the Pinned section's end is above the first page under the hairline).
  @MainActor
  public init(tab: BrowserTab, above: Bool, membership: FolderMembership?, pinned: Bool? = nil) {
    self.tab = tab
    self.above = above
    self.membership = membership
    if let pinned {
      self.pinned = pinned
    } else if let membership, FolderLayout.isMain(tab), let folder = tab.workspace?.folder(withID: membership.folderID) {
      self.pinned = PinnedSection.isPinned(folder)
    } else {
      self.pinned = PinnedSection.contains(tab)
    }
  }
  public static func == (a: DropSlot, b: DropSlot) -> Bool {
    a.tab === b.tab && a.above == b.above && a.membership == b.membership && a.pinned == b.pinned
  }
}

/// Non-row drop targets.
public enum SidebarDropTarget: Hashable {
  case emptyArea(TabListSection)
  case createPage(TabListSection)
  case workspace(UUID)
  case newWorkspaceButton
  case splitScreen(toSide: Bool)
  /// Hover mode's drop area over the main page: the dragged page pairs with it, as its side page (`BrowserActions.attach`).
  case pairWithMain
  /// The favorites section: pins the dragged page.
  case favorites
  /// An open folder without pages ("Drop pages here", also when there's no page to place a slot by): the pages go in.
  case folder(UUID)
  /// Main's "Drop here to lock" area and the hairline's row under it: the end of the Pinned section
  /// (`TabDragSession.enterPinnedSection`).
  case pinnedSection
}

/// State of an in-progress tab drag (a projection model).
/// The model is NOT mutated during the drag; the list renders a projection from this state and the
/// drop is resolved once on mouse-up (`TabDropResolver`).
@MainActor
@Observable
public final class TabDragSession {
  /// The page dragged, or the page a dragged folder or divider is carried by (its first one). Nil only for a folder
  /// without pages, which is dragged and reordered as one with pages: nothing carries it, so its slot is shown by its
  /// anchor (`SidebarRowsBuilder`, `FolderLayout`) and its drop sets that (`TabDropResolver.dropFolder`).
  public let draggingTab: BrowserTab?
  /// The workspace of what's dragged.
  public var workspace: Workspace? { draggingTab?.workspace ?? draggedFolder?.workspace ?? draggedDivider?.folder?.workspace }
  /// Dragged tab first, then its children, plus the multi-selection (and their children).
  public private(set) var selectedTabs: [BrowserTab]
  @ObservationIgnored public private(set) var selectedSet: Set<ObjectIdentifier>
  public var draggedPosition: DropSlot?
  /// The slot it was picked up with (its own place).
  @ObservationIgnored private var pickUp: DropSlot?
  public var draggedIsSubTab: Bool?
  /// Held left past a folder card's indent (`updateFolderExit`): out of the folder, right after it. The slot it had in the
  /// folder (or none, its own place), for when it comes back right.
  public var leavesFolder: Bool { slotOutside != nil }
  @ObservationIgnored private var slotInFolder: DropSlot?
  @ObservationIgnored private var slotOutside: DropSlot?
  /// The folder it came out of (`keepsOutside`).
  @ObservationIgnored private var folderLeft: PageFolder?
  public var isOutsideWindow = false
  public var hoveredTarget: SidebarDropTarget?
  /// A section the page stays out of while it looks empty: the pointer is on the empty Side section's label, which
  /// stands for Main's end (`DragController`), and the page back in its place there would move the label from under the
  /// pointer (with Main's empty area as the target, a side page put back moved the label up 40 pt, and the release
  /// found the page's own row instead).
  public var keptEmpty: TabListSection?
  /// The main page the dragged page, held over the middle of its row, would be attached to (`BrowserActions.attach`): the
  /// row is lit and the list keeps its slot as it was, so nothing moves under the pointer (`updateAttach`).
  public private(set) var attachTarget: BrowserTab?
  /// The folder whose row the page, held over its middle the same way, would go into, at its end (`updateFolderHold`),
  /// lit as a held page's row is.
  public private(set) var folderTarget: PageFolder?
  /// A row is held lit, a page's or a folder's: only that row shows where the pages go. The slot keeps its place in the
  /// list, so nothing moves under the pointer, but isn't drawn (`showsSlot`).
  public var holdsRow: Bool { attachTarget != nil || folderTarget != nil }
  /// Hides the row's dashed slot outline while either a row is held for grouping or the in-place Pin box is lit
  /// (so only the active drop target glows while the dragged row keeps its place in the list without jumping).
  public var hidesSlotOutline: Bool { holdsRow || hoveredTarget == .pinnedSection }
  /// The slot is drawn, lit: the list has one and no row or in-place Pin target overrides it.
  public var showsSlot: Bool { draggedPosition != nil && !hidesSlotOutline }
  /// The pointer is in a folder's left indent (`DragController.pastFolderIndent`), told by the caller before a hold and by
  /// `updateFolderExit`: no hold starts there, so a page held left stays out of the folder, even
  /// over a page's or a folder's middle; right of the indent rows hold again.
  @ObservationIgnored public var inFolderIndent = false
  /// The row (a page's or a folder's) whose middle the page is over and since when, until it's been there `attachDwell`.
  /// (`y`: the pointer's height when the hold started over that row, `holdSettle`.)
  @ObservationIgnored private var holdCandidate: (row: ObjectIdentifier, since: Date, y: Double?)?
  /// How far the pointer may move on a held row (a page's or a folder's) while the hold waits, in points: further, and it
  /// starts over, so a pointer passing through the row's middle doesn't light it (moving down over a folder, the row
  /// would light and the slot below it show right after).
  public static let holdSettle: Double = 4
  /// A side page dragged out of its pair (its row's right half, `PairedSideHalf`): it lands on its own, never as a
  /// subpage (`updateHorizontal`), and lets go of the pair at the drop (`TabDropResolver`).
  public var leavesPair: Bool { draggingTab.map { $0.workspace?.attachedMain(of: $0) != nil } ?? false }

  /// How long the page rests over a row's middle before the row lights as the page it would make a folder with: a drag
  /// passing over the rows doesn't flash every row it crosses. Only a lit row takes the pages: let go sooner, they land
  /// where the list shows them, the slot and its indent.
  public static let attachDwell: TimeInterval = 0.2
  /// The side panel was closed at drag start and opened in hover mode (restored at the end).
  public var openedSplitScreenForDrag = false
  /// A folder dragged by its row: its pages move together and the folder with them (`draggingTab` is its first page,
  /// shown as the folder's row). Into another folder it becomes a divider where it's dropped (`BrowserActions.mergeFolder`).
  public private(set) var draggedFolder: PageFolder?
  /// A divider dragged by its row, as a page is: its pages move together and the
  /// divider with them (`draggingTab` is its first page, shown as the divider's row). In a folder it goes where it's
  /// dropped, between dividers, never in one, taking no page (`BrowserActions.moveDivider`); outside
  /// folders it becomes a folder (`BrowserActions.makeFolder(of:at:)`).
  public private(set) var draggedDivider: PageDivider?
  /// A folder or a divider is dragged by its row: it moves in Main only, loose in a folder (never in a divider), and is
  /// never indented.
  public var movesGroup: Bool { draggedFolder != nil || draggedDivider != nil }

  public init(draggingTab tab: BrowserTab) {
    self.draggingTab = tab
    var selected: [BrowserTab] = [tab]
    func add(_ t: BrowserTab) { if !selected.contains(t) { selected.append(t) } }
    for child in tab.childTabs where !child.liveState.pendingDeletion { add(child) }
    // The selection joins the page and its subpages (a page dragged without being selected left its subpages out: they
    // showed in place, yet the drop took them along).
    if let ws = tab.workspace, ws.isSelectMode {
      for s in ws.liveState.selection {
        add(s)
        for child in s.childTabs where !child.liveState.pendingDeletion { add(child) }
      }
    }
    self.selectedTabs = selected
    self.selectedSet = Set(selected.map(ObjectIdentifier.init))

    // Initial slot: the first non-selected tab below (above: true), else the last one above (above: false), in the
    // page's own folder section and on its side of the hairline, so nothing jumps at pick-up.
    if let list = tab.workspace?.tabList(for: tab), let i = list.firstIndex(of: tab) {
      let membership = FolderLayout.membership(of: tab)
      let pinned = PinnedSection.contains(tab)
      let neighbor: (BrowserTab) -> Bool = { !self.selectedSet.contains(ObjectIdentifier($0)) && PinnedSection.contains($0) == pinned }
      let below = list.dropFirst(i + 1).first(where: neighbor)
      let above = list.prefix(i).last(where: neighbor)
      // With a folder without pages between the page and the one below, that one's slot would show the page under the
      // folder (a slot's page has the dragged pages right next to it, `FolderLayout.Away`): the one above's, else no
      // slot, the page in its place.
      let pastEmptyFolder = below.map { Self.emptyFolder(between: tab, and: $0) } ?? false
      if let below, !pastEmptyFolder {
        draggedPosition = DropSlot(tab: below, above: true, membership: membership, pinned: pinned)
      } else if let above {
        draggedPosition = DropSlot(tab: above, above: false, membership: membership, pinned: pinned)
      }
    }
    pickUp = draggedPosition
  }

  /// A folder without pages shows between Main pages `tab` and `below`, outside folders.
  private static func emptyFolder(between tab: BrowserTab, and below: BrowserTab) -> Bool {
    guard let workspace = tab.workspace, FolderLayout.isMain(tab), FolderLayout.membership(of: tab) == nil,
          workspace.folders.contains(where: { FolderLayout.pages(in: $0).isEmpty }) else { return false }
    let entries = FolderLayout.entries(of: workspace)
    guard let from = entries.firstIndex(where: { $0.families.contains { $0.root === tab } }),
          let to = entries.firstIndex(where: { $0.families.contains { $0.tabs.contains { $0 === below } } }), from < to else { return false }
    return entries[(from + 1)..<to].contains { $0.folder != nil && $0.families.isEmpty }
  }

  /// A folder picked up by its row: its pages are the selection, its first page stands for it. It starts right under its
  /// place, outside folders, so nothing jumps at pick-up. One without pages has none to stand for it: it starts with no
  /// slot, in its place.
  public init(draggingFolder folder: PageFolder) {
    let pages = FolderLayout.pages(in: folder)
    // (A subpage when it's the only one: data where a folder's only page is listed before its page, or without it in Main.)
    draggingTab = pages.first(where: { $0.parent == nil }) ?? pages.first
    draggedFolder = folder
    selectedTabs = pages
    selectedSet = Set(pages.map(ObjectIdentifier.init))
    guard draggingTab != nil else { return }
    let gap = FolderLayout.gap(in: folder, divider: nil, atEnd: true, excluding: { pages.contains($0) })
    // On the folder's side of the hairline (the page under it may be the first one under the hairline).
    if let below = gap?.below {
      draggedPosition = DropSlot(tab: below, above: true, membership: nil, pinned: PinnedSection.isPinned(folder))
    } else if let last = gap?.last {
      draggedPosition = DropSlot(tab: Self.shownRow(last), above: false, membership: nil, pinned: PinnedSection.isPinned(folder))
    }
    pickUp = draggedPosition
  }

  /// A divider picked up by its row (one with pages): they're the selection, its first page stands for it. It starts in
  /// its place, loose in its folder, so nothing jumps at pick-up.
  public init?(draggingDivider divider: PageDivider) {
    let pages = FolderLayout.pages(under: divider)
    guard let folder = divider.folder, let first = pages.first(where: { $0.parent == nil }) else { return nil }
    draggingTab = first
    draggedDivider = divider
    selectedTabs = pages
    selectedSet = Set(pages.map(ObjectIdentifier.init))
    let gap = FolderLayout.gap(in: folder, divider: divider, atEnd: false, excluding: { pages.contains($0) })
    let loose = FolderMembership(folderID: folder.id)
    if let below = gap?.below {
      draggedPosition = DropSlot(tab: below, above: true, membership: loose)
    } else if let last = gap?.last {
      draggedPosition = DropSlot(tab: Self.shownRow(last), above: false, membership: loose)
    }
    pickUp = draggedPosition
  }

  public func isSelected(_ tab: BrowserTab) -> Bool { selectedSet.contains(ObjectIdentifier(tab)) }

  /// Roots of the selection (tabs whose parent is not also selected), dragged tab first.
  public var roots: [BrowserTab] {
    selectedTabs.filter { tab in tab.parent.map { !isSelected($0) } ?? true }
  }

  // MARK: Rules

  /// Vertical rule over row `tab`: upper half → above, lower half → below. Rows in the selection are
  /// ignored. Returns true when a haptic `.alignment` should fire (slot changed, but not when merely
  /// crossing the same visual gap: "below A" → "above B").
  @discardableResult
  public func updateVertical(over tab: BrowserTab, fractionY: Double, openFolderID: UUID? = nil) -> Bool {
    guard !isSelected(tab) else { return false }
    // The page peeking out of a closed folder or divider: as its row, the end of its section.
    if let folder = FolderLayout.folder(of: tab), folder.isCollapsed, folder.id != openFolderID {
      return intoEnd(of: folder, divider: nil)
    }
    if let divider = FolderLayout.divider(of: tab), divider.isCollapsed, let folder = divider.folder {
      return intoEnd(of: folder, divider: divider, isOpen: folder.id == openFolderID ? true : nil)
    }
    // A dragged folder or divider shows right there, in another folder too (a folder dropped between two pages becomes
    // a divider right there).
    let slot = DropSlot(tab: tab, above: fractionY < 0.5)
    return move(to: movesGroup ? betweenFamilies(slot) : slot)
  }

  /// Places a measured gap from the horizontal strip, with the same group boundaries as a column row.
  @discardableResult
  public func place(at slot: DropSlot) -> Bool {
    move(to: movesGroup ? betweenFamilies(slot) : slot)
  }

  /// Over row `tab`: the page (or the selection), from either section, held over the middle of a main page's row (30–70 %
  /// of its height), not in a folder, for `attachDwell` would make a folder with it (`allowed`: the caller's rule).
  /// Returns whether it's over such a middle (`holding`: the slot isn't moved meanwhile, so the row stays under the
  /// pointer; outside the band the row's halves place it as usual, `updateVertical`), whether it would attach now, and
  /// whether that changed (a haptic). Held but not yet attaching, `waitLeft` says when it will: the caller tracks the
  /// pointer again then, as a still pointer sends no events.
  /// `y`: the pointer's height in the window, for `holdSettle` (nil: not checked).
  public func updateAttach(over tab: BrowserTab, fractionY: Double, y: Double? = nil, now: Date = Date(),
                           allowed: (BrowserTab, BrowserTab) -> Bool)
    -> (holding: Bool, attaching: Bool, changed: Bool, waitLeft: TimeInterval) {
    // A page in a folder: no folder with it (folders don't nest), so its row places the page as any other and shows no
    // folder. In one as the list shows it: a folder id that no longer resolves (its folder removed on another Mac) is a
    // loose page.
    guard Self.isRowMiddle(fractionY), !movesGroup, !inFolderIndent, !tab.displayInSideView,
          FolderLayout.membership(of: tab) == nil,
          !isSelected(tab), let draggingTab, allowed(draggingTab, tab) else {
      return (false, false, releaseHold(), 0)
    }
    let (ready, waitLeft) = dwell(on: ObjectIdentifier(tab), now: now, y: y)
    let target = ready ? tab : nil
    guard target !== attachTarget || folderTarget != nil else { return (true, ready, false, waitLeft) }
    attachTarget = target
    if folderTarget != nil { folderTarget = nil }
    return (true, ready, true, waitLeft)
  }

  /// Over folder `folder`'s row: held over its middle (30–70 % of its height) for `attachDwell`, as a page's row
  /// (`updateAttach`), the page (or the selection) would go into it, at its end (`TabDropResolver.dropIntoFolder`), and
  /// its row lights as a held page's does. Open or closed, with pages or without. Never a folder or
  /// divider dragged by its row, nor in Agents (its folders are threads). Until it lights, the row places the page as it
  /// did (`updateOverFolder`: a closed folder's top and bottom above and below it, its middle into it): the caller asks
  /// that whenever this isn't `attaching`, so a quick drop lands where the list shows it. Lit, the slot stays where it was,
  /// not drawn (`showsSlot`).
  /// `y`: the pointer's height in the window, for `holdSettle` (nil: not checked).
  public func updateFolderHold(over folder: PageFolder, fractionY: Double, y: Double? = nil, now: Date = Date())
    -> (holding: Bool, attaching: Bool, changed: Bool, waitLeft: TimeInterval) {
    guard Self.isRowMiddle(fractionY), canHold(folder) else {
      return (false, false, releaseHold(), 0)
    }
    // The target the row lit meanwhile (an open folder without pages: its "Drop pages here") stays until it lights.
    let (ready, waitLeft) = dwell(on: ObjectIdentifier(folder), now: now, y: y, clearsTarget: false)
    let target = ready ? folder : nil
    guard target !== folderTarget || attachTarget != nil else { return (true, ready, false, waitLeft) }
    folderTarget = target
    if attachTarget != nil { attachTarget = nil }
    if target != nil, hoveredTarget != nil { hoveredTarget = nil }
    return (true, ready, true, waitLeft)
  }

  /// Folder `folder`'s row can hold this drag (`updateFolderHold`): pages, not a folder or divider dragged by its row; not
  /// in its left indent (`inFolderIndent`: held left there they come out of it, `updateFolderExit`); not in Agents. Pages
  /// already in it too, as any folder: held, they go to its end (a drag doesn't make people remember where it started).
  private func canHold(_ folder: PageFolder) -> Bool {
    guard !movesGroup, !inFolderIndent, draggingTab != nil, let ws = folder.workspace, ws === workspace else { return false }
    return !ws.isAgents
  }

  /// The dragged pages are all in `folder` already: until its row lights, its middle places them as before
  /// (`updateOverFolderRow`), a closed folder's keeping its only page in it.
  private func allIn(_ folder: PageFolder) -> Bool {
    roots.allSatisfy { FolderLayout.folder(of: $0) === folder }
  }

  /// Places the page by folder `folder`'s row (`updateOverFolder`, the folder exit) while it's held on its middle and not
  /// lit yet: a target that placing leaves (`enter`, `leaveTargets`) doesn't restart the hold.
  public func placeWhileHolding(_ folder: PageFolder, _ place: () -> Bool) -> Bool {
    let kept = holdCandidate
    let moved = place()
    if let kept, kept.row == ObjectIdentifier(folder), holdCandidate == nil { holdCandidate = kept }
    return moved
  }

  /// No longer over a held row's middle.
  public func clearAttach() {
    _ = releaseHold()
  }

  /// Over `row`'s middle since when: whether it's been there `attachDwell`, and if not, how long is left. Over the list's
  /// row it's no longer a target elsewhere (`clearsTarget`: the empty Side section's drop area it came from took the page).
  /// With `y`, a pointer that moved more than `holdSettle` since starts it over there, while the row waits to light. Lit,
  /// it stays lit until the pointer leaves the row's middle, so a hand's drift or the slip as the button comes up doesn't
  /// unlight it and send the drop to the slot.
  private func dwell(on row: ObjectIdentifier, now: Date, y: Double? = nil, clearsTarget: Bool = true) -> (ready: Bool, waitLeft: TimeInterval) {
    let lit = attachTarget.map { ObjectIdentifier($0) == row } == true || folderTarget.map { ObjectIdentifier($0) == row } == true
    if holdCandidate?.row != row {
      holdCandidate = (row, now, y)
    } else if !lit, let y, let from = holdCandidate?.y, abs(y - from) > Self.holdSettle {
      holdCandidate = (row, now, y)
    }
    if clearsTarget, hoveredTarget != nil { hoveredTarget = nil }
    let held = now.timeIntervalSince(holdCandidate?.since ?? now)
    let ready = held >= Self.attachDwell
    return (ready, ready ? 0 : Self.attachDwell - held)
  }

  /// Off every held row: whether one was lit (a haptic).
  private func releaseHold() -> Bool {
    holdCandidate = nil
    let changed = holdsRow
    if attachTarget != nil { attachTarget = nil }
    if folderTarget != nil { folderTarget = nil }
    return changed
  }

  /// A folder or divider lands after a page's subpages, never between them (`TabDropResolver.drop`): its row shows there.
  /// Among a divider's pages it goes right after that divider, loose in the folder (one level of dividers).
  private func betweenFamilies(_ slot: DropSlot) -> DropSlot {
    if let m = slot.membership, m.dividerID != nil, let divider = FolderLayout.divider(of: slot.tab) {
      return self.slot(for: FolderLayout.gap(after: divider, excluding: { self.isSelected($0) })) ?? slot
    }
    guard let gap = FolderLayout.gap(at: slot, excluding: { self.isSelected($0) }) else { return slot }
    if let below = gap.below { return DropSlot(tab: below, above: true, membership: slot.membership, pinned: slot.pinned) }
    if let last = gap.last { return DropSlot(tab: Self.shownRow(last), above: false, membership: slot.membership, pinned: slot.pinned) }
    return slot
  }

  /// Horizontal rule over any row (including the placeholder): x < 45 % → top level, x > 55 % → sub-page,
  /// 45–55 % keeps the previous value. Indenting is not allowed at the very top slot of a section, nor of a folder's
  /// section (the page above is in another one).
  @discardableResult
  public func updateHorizontal(fractionX: Double, openFolderID: UUID? = nil, openDividerID: UUID? = nil) -> Bool {
    if fractionX < 0.45 || !canIndent(at: draggedPosition, openFolderID: openFolderID, openDividerID: openDividerID) {
      if draggedIsSubTab != false { draggedIsSubTab = false; return true }
    } else if fractionX > 0.55 {
      if draggedIsSubTab != true { draggedIsSubTab = true; return true }
    }
    return false
  }

  /// The explicit Subpage target in the horizontal strip uses the same indent eligibility as the column (2026-12-07).
  func subpageSlot(under parent: BrowserTab) -> DropSlot? {
    guard let workspace, parent.workspace === workspace, parent.parent == nil, !isSelected(parent) else { return nil }
    // Mixed-pane families can have children in the other pane. Use the same pane as the visible pill (2026-12-07).
    let peers = parent.displayInSideView ? workspace.secondaryTabs : workspace.primaryTabs
    let end = peers.last { $0.parent === parent && !$0.liveState.pendingDeletion && !isSelected($0) } ?? parent
    let slot = DropSlot(tab: end, above: false, membership: FolderLayout.membership(of: parent), pinned: PinnedSection.contains(parent))
    return canIndent(at: slot, openFolderID: nil) ? slot : nil
  }

  private func canIndent(at position: DropSlot?, openFolderID: UUID?, openDividerID: UUID? = nil) -> Bool {
    // A folder or divider is never indented, nor a page into a closed folder or divider (its pages don't show), nor a
    // side page pulled out of its pair: picked up on its row's right half, it would land as a subpage at once.
    guard !movesGroup, !inClosedSection(at: position, openFolderID: openFolderID, openDividerID: openDividerID), !leavesPair,
          position.map({ !isSelected($0.tab) }) ?? true else { return false }
    if let pos = position, let list = pos.tab.workspace?.tabList(for: pos.tab) {
      if FolderLayout.isMain(pos.tab) {
        // Under the page above, in the slot's section and on its side of the hairline (a section's end below a page of
        // the one before, or the first place under the hairline below the last pinned page: not its subpage).
        return pos.above
          ? FolderLayout.pageAbove(pos.tab, above: true, membership: pos.membership, pinned: pos.pinned,
                                   excluding: { self.isSelected($0) }) != nil
          : FolderLayout.membership(of: pos.tab) == pos.membership && PinnedSection.contains(pos.tab) == pos.pinned
      } else if pos.above {
        return list.first(where: { !isSelected($0) }) !== pos.tab
      }
    }
    return true
  }

  /// Entering the "New Page" drop target: the top of that list, right under the button (in Main: the first place under
  /// the hairline, outside any folder). No slot when the dragged pages are the only ones there: the button is the
  /// target then (`TabDropResolver.dropOnCreatePage`).
  public func enterCreatePage(section: TabListSection, in workspace: Workspace) {
    guard PinnedSection.isEnabled else { return enterClassicSidebarCreatePage(section: section, in: workspace) }
    switch section {
    case .main:
      let first = FolderLayout.entries(of: workspace, excluding: { self.isSelected($0) })
        .first { !PinnedSection.holds($0) && !$0.families.isEmpty }?.families.first?.root
      draggedPosition = first.map { DropSlot(tab: $0, above: true, membership: nil, pinned: false) }
    case .side:
      draggedPosition = workspace.secondaryTabs.first(where: { !isSelected($0) })
        .map { DropSlot(tab: $0, above: true, membership: nil, pinned: false) }
    }
    if draggedIsSubTab != false { draggedIsSubTab = false }
    hoveredTarget = .createPage(section)
  }

  /// With Classic sidebar on, as before the Pinned section: the New Page button is its list's end (it's the list's last
  /// row there).
  private func enterClassicSidebarCreatePage(section: TabListSection, in workspace: Workspace) {
    let list: [BrowserTab]
    switch section {
    case .main: list = workspace.primaryTabs
    case .side: list = workspace.secondaryTabs
    }
    if section == .main, !workspace.folders.isEmpty {
      // Main's end, outside any folder (one ending the list keeps its pages). A folder or divider holding every Main page:
      // its first page's row (as in `intoEnd`), so a divider becomes a folder there.
      let last = FolderLayout.shownOrder(of: workspace, hidden: false).last { !isSelected($0) } ?? (movesGroup ? roots.first : nil)
      draggedPosition = last.map { DropSlot(tab: Self.shownRow($0), above: false, membership: nil) }
    } else {
      draggedPosition = list.last(where: { !isSelected($0) }).map { DropSlot(tab: $0, above: false) }
    }
    hoveredTarget = .createPage(section)
  }

  /// Entering the hairline's row: the end of the Pinned section, outside any folder, the page pinned there. No slot
  /// when no other page is above the hairline: the row is the target then (`TabDropResolver.dropOnPinnedSection`).
  public func enterPinnedSection(in workspace: Workspace) {
    let last = FolderLayout.entries(of: workspace, excluding: { self.isSelected($0) })
      .last { PinnedSection.holds($0) && !$0.families.isEmpty }?.families.last?.tabs.last
    draggedPosition = last.map { DropSlot(tab: Self.shownRow($0), above: false, membership: nil, pinned: true) }
    if draggedIsSubTab != false { draggedIsSubTab = false }
    hoveredTarget = .pinnedSection
  }

  /// Entering the in-place Pin drop area: lights the Pin box without clearing `draggedPosition`, so the dragged row
  /// stays where it is instead of jumping back to its home index below the first page while crossing Pin.
  @discardableResult
  public func enterInPlacePin() -> Bool {
    guard hoveredTarget != .pinnedSection else { return false }
    hoveredTarget = .pinnedSection
    clearAttach()
    return true
  }

  /// Places the drag slot at the end of the Pinned section without targeting `.pinnedSection` (used when a pinned page
  /// crosses the upper half of the hairline between Pinned and Main so its placeholder never teleports back up).
  @discardableResult
  public func placeAtPinnedEnd(in workspace: Workspace) -> Bool {
    let last = FolderLayout.entries(of: workspace, excluding: { self.isSelected($0) })
      .last { PinnedSection.holds($0) && !$0.families.isEmpty }?.families.last?.tabs.last
    if hoveredTarget != nil { hoveredTarget = nil }
    clearAttach()
    guard let last else {
      if draggedPosition != nil { draggedPosition = nil }
      return false
    }
    let slot = DropSlot(tab: Self.shownRow(last), above: false, membership: nil, pinned: true)
    let changed = draggedPosition != slot
    draggedPosition = slot
    if draggedIsSubTab != false { draggedIsSubTab = false }
    return changed
  }

  /// Places the drag slot at the end of Main, outside any folder (`keptEmpty == .side` over the empty Side section's
  /// label, so hovering the label never drops into a trailing open folder). When Main has no unpinned page to anchor
  /// the slot (e.g. dragging the only pinned page or a side page into an empty unpinned Main), falls back to
  /// `enterCreatePage(section: .main, in:)` so releasing still moves/unpins it into Main.
  @discardableResult
  public func placeAtMainEnd(in workspace: Workspace) -> Bool {
    let prevTarget = hoveredTarget
    let prevSlot = draggedPosition
    clearAttach()
    let last = FolderLayout.entries(of: workspace, excluding: { self.isSelected($0) })
      .last { !PinnedSection.holds($0) && !$0.families.isEmpty }?.families.last?.tabs.last
    if let last {
      if hoveredTarget != nil { hoveredTarget = nil }
      draggedPosition = DropSlot(tab: Self.shownRow(last), above: false, membership: nil, pinned: false)
      if draggedIsSubTab != false { draggedIsSubTab = false }
    } else {
      enterCreatePage(section: .main, in: workspace)
    }
    return prevTarget != hoveredTarget || prevSlot != draggedPosition
  }

  /// Pointer on a drop target that isn't a slot in the list (workspace tile, "+", split screen, favorites, a section's
  /// empty area). One target at a time, and a release drops the page on the target shown: the list shows no slot
  /// meanwhile, the page in its place. Returns true when a haptic
  /// `.alignment` should fire: each workspace tile the page moves onto, the "+" below them, the favorites and an empty
  /// area tick like a new slot in the list. The gap between two tiles is
  /// no target, so the next tile ticks again.
  @discardableResult
  public func enter(_ target: SidebarDropTarget) -> Bool {
    guard hoveredTarget != target else { return false }
    hoveredTarget = target
    clearAttach()
    if draggedPosition != nil { draggedPosition = nil }
    switch target {
    case .workspace, .newWorkspaceButton, .favorites, .emptyArea, .folder: return true
    case .splitScreen, .pairWithMain, .createPage, .pinnedSection: return false
    }
  }

  /// Over a folder's row as the drag goes (`DragController`): `updateOverFolder`, but its middle, where a hold lights it
  /// (`updateFolderHold`), keeps the slot the page had until it lights, as a page row's does (`updateAttach`): nothing
  /// moves under the pointer, and no slot shows "into" before the folder does (coming up onto a folder, a subpage slot
  /// would show first). With no slot yet, the row gives it one.
  /// A row that can't hold this drag (a dragged folder, its left indent) places it as before, and so does the folder the
  /// pages are all in already: its middle keeps them in it until it lights.
  @discardableResult
  public func updateOverFolderRow(_ folder: PageFolder, fractionY: Double, isOpen: Bool? = nil) -> Bool {
    let wasPin = hoveredTarget == .pinnedSection
    if wasPin { hoveredTarget = nil }
    if !wasPin, Self.isRowMiddle(fractionY), draggedPosition != nil, folder !== draggedFolder, canHold(folder), !allIn(folder) { return false }
    return updateOverFolder(folder, fractionY: fractionY, isOpen: isOpen)
  }

  /// Over a folder's row (`rowOf` the folder's rows). A closed folder's row is placed by as a page's is: its top is right
  /// above the folder and its bottom right after it, both outside it, and its middle, a page row's pairing band
  /// (`isRowMiddle`), takes the pages at its end (`intoEnd`); one without pages takes them in by its whole row. An open
  /// one's upper half is right above it, outside it; its lower half its top, or its end when its only pages are the
  /// dragged ones. One without pages is one target, its drop area lit.
  /// Returns true when a haptic should fire.
  @discardableResult
  public func updateOverFolder(_ folder: PageFolder, fractionY: Double, isOpen: Bool? = nil) -> Bool {
    // The dragged folder's own row (its place in the list): the slot stays.
    guard folder !== draggedFolder else { return false }
    if !(isOpen ?? !folder.isCollapsed) {
      // One without pages: its whole row takes them in, as an open one's drop area does (and as before).
      if FolderLayout.pages(in: folder).isEmpty || Self.isRowMiddle(fractionY) {
        return intoEnd(of: folder, divider: nil, isOpen: isOpen)
      }
      return outside(folder, below: fractionY >= 0.7)
    }
    // An open folder without any pages: its "Drop pages here" lights up.
    if FolderLayout.pages(in: folder).isEmpty { return enter(.folder(folder.id)) }
    if fractionY < 0.5 { return outside(folder, below: false) }
    let hasPages = FolderLayout.pages(in: folder).contains { !isSelected($0) }
    guard hasPages, let gap = FolderLayout.gap(in: folder, divider: nil, atEnd: false, excluding: { self.isSelected($0) }) else {
      return intoEnd(of: folder, divider: nil, isOpen: isOpen)
    }
    return update(to: gap, pinned: PinnedSection.isPinned(folder))
  }

  /// The middle of a row, as the band where a page held over a page's row pairs with it (`updateAttach`): 30 to 70 % of
  /// its height. On a closed folder's row it's into the folder.
  public static func isRowMiddle(_ fractionY: Double) -> Bool { fractionY > 0.3 && fractionY < 0.7 }

  /// Right above `folder`, or right after it (`below`), outside it, on its side of the hairline. When its only pages are
  /// the dragged ones there's no page to place the slot by but theirs: their own place, the folder on its other side
  /// (`FolderLayout.Away`, as the drop leaves it: right above it they show first, right after it the folder does).
  private func outside(_ folder: PageFolder, below: Bool) -> Bool {
    let excluded: (BrowserTab) -> Bool = { self.isSelected($0) }
    let pinned = PinnedSection.isPinned(folder)
    let pages = FolderLayout.pages(in: folder)
    // With pages of its own left, or none at all (where it shows, so a page held left over a closed empty folder doesn't
    // go back to its own place): the gap right above it, or right after it.
    if pages.isEmpty || pages.contains(where: { !isSelected($0) }) {
      var gap = below ? FolderLayout.gap(in: folder, divider: nil, atEnd: true, excluding: excluded) : FolderLayout.gap(above: folder, excluding: excluded)
      gap?.membership = nil
      if let slot = slot(for: gap, pinned: pinned) { return move(to: slot) }
    }
    guard let first = roots.first, FolderLayout.isMain(first), first.workspace === folder.workspace else {
      leaveTargets()
      return false
    }
    return move(to: DropSlot(tab: first, above: below, membership: nil, pinned: pinned))
  }

  /// Over a divider's row: its upper half is right above it, loose in the folder; its lower half the top of its pages. A
  /// closed divider, or one without other pages, takes the pages at its end (`intoEnd`). A dragged folder or divider
  /// never goes in one: right above it, or right after it.
  @discardableResult
  public func updateOverDivider(_ divider: PageDivider, fractionY: Double, openFolderID: UUID? = nil) -> Bool {
    if hoveredTarget == .pinnedSection { hoveredTarget = nil }
    // The dragged divider's own row (its place in the list): the slot stays.
    guard let folder = divider.folder, divider !== draggedDivider else { return false }
    let excluded: (BrowserTab) -> Bool = { self.isSelected($0) }
    let top = FolderLayout.gap(in: folder, divider: divider, atEnd: false, excluding: excluded)
    if fractionY < 0.5, var above = top {
      above.membership = FolderMembership(folderID: folder.id)
      return update(to: above, pinned: PinnedSection.isPinned(folder))
    }
    let isOpen = folder.id == openFolderID ? true : nil
    if movesGroup { return intoEnd(of: folder, divider: divider, isOpen: isOpen) }
    let hasPages = FolderLayout.pages(under: divider).contains { !isSelected($0) }
    guard !divider.isCollapsed, hasPages, let top else { return intoEnd(of: folder, divider: divider, isOpen: isOpen) }
    return update(to: top, pinned: PinnedSection.isPinned(folder))
  }

  /// The end of a folder (closed, or without other pages), or of a divider's pages: what its row and its page peeking
  /// out stand for. The dragged page shows there, on the card, as in any slot (the same dashed drop
  /// area as pages); a dragged folder or divider goes right after the divider, loose. With no page to place a slot by
  /// (Main empty but for the folder), an open folder is one target and a closed one takes nothing.
  private func intoEnd(of folder: PageFolder, divider: PageDivider?, isOpen: Bool? = nil) -> Bool {
    let excluded: (BrowserTab) -> Bool = { self.isSelected($0) }
    let found = movesGroup ? (divider.flatMap { FolderLayout.gap(after: $0, excluding: excluded) }
                              ?? FolderLayout.gap(in: folder, divider: nil, atEnd: true, excluding: excluded))
      : FolderLayout.gap(in: folder, divider: divider, atEnd: true, excluding: excluded)
    guard let gap = found else {
      return enter(.folder(folder.id))
    }
    if gap.below == nil && gap.last == nil {
      // No other page to place it by (Main has only the dragged ones): their first page's row, in that section.
      if let first = roots.first, FolderLayout.isMain(first), first.workspace === folder.workspace {
        return move(to: DropSlot(tab: first, above: false, membership: gap.membership, pinned: PinnedSection.isPinned(folder)))
      }
      // A page from elsewhere with Main empty: a closed folder has nothing to show it by, so it takes nothing.
      if !(isOpen ?? !folder.isCollapsed) {
        leaveTargets()
        return false
      }
      return enter(.folder(folder.id))
    }
    return update(to: gap, pinned: PinnedSection.isPinned(folder))
  }

  /// `tab`, or its page when it's a subpage hidden under it (the list has no row for it).
  private static func shownRow(_ tab: BrowserTab) -> BrowserTab {
    if let parent = tab.parent, parent.collapseChildren { return parent }
    return tab
  }

  /// The slot is in a closed folder or divider (not a subpage's own place, where it keeps its indent).
  private func inClosedSection(at position: DropSlot?, openFolderID: UUID? = nil, openDividerID: UUID? = nil) -> Bool {
    guard let slot = position, slot != pickUp || draggingTab?.isSubTab != true, let m = slot.membership,
          let folder = slot.tab.workspace?.folder(withID: m.folderID) else {
      return false
    }
    return (folder.id != openFolderID && folder.isCollapsed)
      || (m.dividerID != openDividerID && m.dividerID.flatMap(folder.divider(withID:))?.isCollapsed == true)
  }

  /// The row standing for the closed folder or divider the slot is in: the folder's when it's closed (its dividers don't
  /// show then), else the divider's. Nil for a slot anywhere else. What a drop there goes into (`DragController`'s drop-in).
  public var closedRowID: UUID? {
    // Held on a folder's row: that folder takes them, at its end (the drop-in when it's closed).
    if let folderTarget { return folderTarget.isCollapsed ? folderTarget.id : nil }
    guard inClosedSection(at: draggedPosition), let m = draggedPosition?.membership,
          let folder = draggedPosition?.tab.workspace?.folder(withID: m.folderID) else { return nil }
    return folder.isCollapsed ? folder.id : m.dividerID
  }

  /// The slot for `gap` (above the page under it, or below the last page), on the `pinned` side of the hairline.
  private func update(to gap: FolderLayout.Gap, pinned: Bool? = nil) -> Bool {
    slot(for: gap, pinned: pinned).map(move(to:)) ?? false
  }

  private func slot(for gap: FolderLayout.Gap?, pinned: Bool? = nil) -> DropSlot? {
    if let below = gap?.below { return DropSlot(tab: below, above: true, membership: gap?.membership, pinned: pinned) }
    if let last = gap?.last { return DropSlot(tab: Self.shownRow(last), above: false, membership: gap?.membership, pinned: pinned) }
    return nil
  }

  /// Takes `slot`. A haptic fires for a new place, not when only crossing the same gap ("below A" → "above B" in one
  /// section).
  private func move(to slot: DropSlot) -> Bool {
    guard draggedPosition != slot else { return false }
    let haptic = draggedPosition.map {
      $0.tab === slot.tab || $0.above == slot.above || $0.membership != slot.membership || $0.pinned != slot.pinned
    } ?? true
    draggedPosition = slot
    if hoveredTarget != nil { hoveredTarget = nil }
    return haptic
  }

  /// The pointer held left past a folder card's indent (`left`, `DragController`): a page over a folder's left indent comes
  /// out of that folder, right after it, as a subpage held left comes out from under its page and lands after its family.
  /// Whichever folder the slot is in, as the position rule goes by where the pointer is, not where
  /// the drag started. Its row shows there, de-indented; moved back right (over a row of a folder, or its own), it's in the
  /// folder where it was. `left` nil: the pointer is over a row in no folder, which has no say: the slot that row gave
  /// stays, and the one in the folder is forgotten. Pages only (a folder or divider is never in one by indent). Returns
  /// true when a haptic should fire.
  @discardableResult
  public func updateFolderExit(left: Bool?) -> Bool {
    inFolderIndent = left == true
    guard !movesGroup, let draggingTab else { return false }
    guard let left else {
      forgetFolderExit()
      return false
    }
    if left {
      // Out already, at the slot it was given.
      if leavesFolder, draggedPosition == slotOutside { return false }
      // The folder the slot is in; with no slot, the page's own (a closed folder's only page, in its place).
      let folder: PageFolder?
      if let slot = draggedPosition {
        folder = slot.membership.flatMap { slot.tab.workspace?.folder(withID: $0.folderID) }
      } else {
        folder = FolderLayout.folder(of: draggingTab)
      }
      guard let folder else { return false }
      let before = draggedPosition
      let haptic = outside(folder, below: true)
      guard let after = draggedPosition, after.membership == nil else {
        draggedPosition = before
        return false
      }
      slotInFolder = before
      slotOutside = after
      folderLeft = folder
      if draggedIsSubTab != false { draggedIsSubTab = false }
      return haptic || before == nil
    }
    guard leavesFolder else { return false }
    defer { forgetFolderExit() }
    // Back right with the slot it was given outside: back where it was in the folder. A slot found since (another row)
    // stays.
    guard draggedPosition == slotOutside else { return false }
    draggedPosition = slotInFolder
    return true
  }

  /// Held in the left indent of the folder it came out of (`folder`, the row's under the pointer): the slot stays outside,
  /// so the row isn't placed by again (its next page slides under the pointer as it comes out, and placing by it would
  /// put the page back in and take it out at every move, a tick each time with nothing changing).
  public func keepsOutside(of folder: PageFolder?) -> Bool {
    guard leavesFolder, let folder else { return false }
    return folderLeft === folder
  }

  private func forgetFolderExit() {
    slotInFolder = nil
    slotOutside = nil
    folderLeft = nil
  }

  /// Pointer over no target (off every target, show nothing and cancel): no slot and no target, the
  /// page shown in its place with its own indent; released there, nothing happens.
  public func leaveTargets() {
    clearAttach()
    if hoveredTarget != nil { hoveredTarget = nil }
    if draggedPosition != nil { draggedPosition = nil }
    if draggedIsSubTab != nil { draggedIsSubTab = nil }
  }
}
