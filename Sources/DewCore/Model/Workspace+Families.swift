import Foundation

/// A page and its subpages, in the list: the subpages sit right after their page, together, with
/// nothing else between them, in its section and folder. The sidebar reads families off the order (a subpage shows under
/// the nearest page of its own above it), so a page's parent and its place change together, here, by identity: an
/// index taken before the list changed lands wherever that index is now, maybe inside another page's subpages.
extension Workspace {
  /// The last page of `tab`'s run: its last subpage in the list (not `excluding`, not one closed with Undo still
  /// offered: it shows nowhere, and comes back by its neighbors), else itself.
  public func runEnd(of tab: BrowserTab, excluding: BrowserTab? = nil) -> BrowserTab {
    tabs.last { $0.parent === tab && $0 !== excluding && !$0.liveState.pendingDeletion } ?? tab
  }

  /// Moves `tab` and its subpages, as one block in their order, right after `anchor`, or right before it (`above`).
  /// With no anchor (or one in the block, or not in this list), to the list's end. `tab` may come from another
  /// workspace or from out of any. `atFamilyEdge`: for an anchor that may be in another section than `tab` (`familyEdge`);
  /// a drop's anchor is where it shows, inside a run on purpose (an indented drop places the page before setting its
  /// parent), so plain placement leaves it there.
  public func place(_ tab: BrowserTab, after anchor: BrowserTab?, above: Bool = false, atFamilyEdge: Bool = false) {
    // (One pass over the list per page: a big family moved, closed or put back is one move per page, not a copy of the
    // list and a search in it for each.)
    let block = tab.children.isEmpty ? [tab] : [tab] + tabs.filter { $0.parent === tab }
    let anchor = anchor.flatMap { a in block.contains { $0 === a } ? nil : a }
    var previous: Int?
    for page in block {
      let current = tabs.firstIndex { $0 === page }
      // An index in the list without `page` (where `insertIntoTabs` takes it).
      let without: (Int) -> Int = { i in current.map { $0 < i ? i - 1 : i } ?? i }
      let at: Int
      if let previous {
        at = without(previous) + 1
      } else if let anchor, let i = tabs.firstIndex(where: { $0 === anchor }) {
        let spot = above ? without(i) : without(i) + 1
        at = atFamilyEdge ? familyEdge(spot, in: tabs.filter { $0 !== page }, for: page) : spot
      } else {
        at = tabs.count - (current == nil ? 0 : 1)
      }
      // Already there: left alone (no new sort key, nothing to sync).
      if current != at || page.workspace !== self { insertIntoTabs(page, at: at) }
      previous = at
    }
  }

  /// For a page of its own, `index` in `rest` (the list without it), or right after the family it would land inside in
  /// its own section. A section is read off the whole list, which holds the other sections' pages between its pages,
  /// so an anchor from another section (a parent that moved there, the run a page just left with ⇧→) doesn't say where
  /// its families start and end: a page of the other section can sit inside one (loading, `FolderLayout.normalize`).
  private func familyEdge(_ index: Int, in rest: [BrowserTab], for tab: BrowserTab) -> Int {
    guard tab.parent == nil else { return index }
    let mine: (BrowserTab) -> Bool = {
      $0.displayInSideView == tab.displayInSideView && !$0.liveState.pendingDeletion
    }
    guard let next = rest[index...].first(where: mine), let parent = next.parent,
          let start = rest.firstIndex(where: { $0 === parent }), start < index else { return index }
    let last = runEnd(of: parent)
    guard let end = rest.firstIndex(where: { $0 === last }), end >= index else { return index }
    return end + 1
  }

  /// `tab`, a subpage, a page of its own: right after its parent's run, where it is when it was the run's last.
  public func detach(_ tab: BrowserTab) {
    guard let parent = tab.parent else { return }
    let end = runEnd(of: parent, excluding: tab)
    tab.parent = nil
    // Its section may have changed (⇧→, a drop to the other section) and its parent's run isn't in it then.
    if tabs.contains(where: { $0 === tab }) { place(tab, after: end, atFamilyEdge: true) }
  }

  /// `tab` (a page of its own) a subpage of `parent` (a page of its own): in its run, right after `anchor` (the parent
  /// itself for the first place, or one of its subpages), else at the run's end. Its own subpages move with it, right
  /// after it (the caller makes them its new parent's, as subpages nest one level).
  public func attach(_ tab: BrowserTab, to parent: BrowserTab, after anchor: BrowserTab? = nil) {
    let spot = anchor.flatMap { $0 === parent || ($0.parent === parent && $0 !== tab) ? $0 : nil }
      ?? runEnd(of: parent, excluding: tab)
    tab.parent = parent
    place(tab, after: spot)
  }

  /// Puts `tab` (back) in its place by its neighbors (`PageSpot`): under its parent or among its section's pages of
  /// their own, right after the one that was above it, else right before the one below, else at the top of its section
  /// (with Classic sidebar on: first or last as it was).
  /// Only neighbors still its siblings count (here, in its section, with the same parent). A subpage back as a page of
  /// its own (its parent can't take it back) goes right after its parent's run, or where its parent was when that's gone.
  public func put(_ tab: BrowserTab, at spot: PageSpot) {
    let here: (BrowserTab) -> Bool = { $0 !== tab && $0.workspace === self && !$0.liveState.pendingDeletion }
    let section: (BrowserTab) -> Bool = { $0.displayInSideView == tab.displayInSideView }
    if tab.parent == nil, let was = spot.parent {
      // Its parent may be in another section now (moved): its run doesn't say where this section's families are.
      if here(was) { return place(tab, after: runEnd(of: was.parent ?? was, excluding: tab), atFamilyEdge: true) }
      if let parentSpot = spot.parentSpot.first { return put(tab, at: parentSpot) }
    }
    let sibling: (BrowserTab?) -> BrowserTab? = { page in
      page.flatMap { here($0) && $0.parent === tab.parent && section($0) ? $0 : nil }
    }
    if let above = sibling(spot.above) {
      place(tab, after: tab.parent == nil ? runEnd(of: above, excluding: tab) : above)
    } else if let below = sibling(spot.below) {
      place(tab, after: below, above: true)
    } else if let parent = tab.parent {
      place(tab, after: spot.first ? parent : runEnd(of: parent, excluding: tab))
    } else if PinnedSection.isEnabled {
      // No neighbor left (or it was first): the top of its section, where a new page goes, not
      // above a pinned page or at the bottom. A page of a folder keeps its membership; normalize puts it back there.
      let block: (BrowserTab) -> Bool = { $0 === tab || $0.parent === tab }
      let at = CreateTabUseCase.sectionTopIndex(inSide: tab.displayInSideView, in: self, excluding: block)
      place(tab, after: tabs[min(at, tabs.count)...].first { !block($0) }, above: true)
    } else {
      let roots = tabs.filter { here($0) && $0.parent == nil && section($0) }
      if spot.first, let top = roots.first {
        place(tab, after: top, above: true)
      } else {
        place(tab, after: roots.last.map { runEnd(of: $0, excluding: tab) })
      }
    }
  }
}

/// Where a page stands among its siblings, by its neighbors: its parent's subpages (in its section), or its section's
/// pages of their own. For putting it back later (`Workspace.put`), whatever changed in the list meanwhile.
@MainActor
public struct PageSpot {
  public private(set) weak var parent: BrowserTab?
  weak var above: BrowserTab?
  weak var below: BrowserTab?
  var first: Bool
  /// For a subpage, its parent's own spot (one at most): where it comes back as a page of its own when its parent is
  /// gone.
  private(set) var parentSpot: [PageSpot] = []

  public init(of tab: BrowserTab, in workspace: Workspace) {
    let parent = tab.parent
    let siblings = workspace.tabs.filter {
      $0.parent === parent && !$0.liveState.pendingDeletion
        && $0.displayInSideView == tab.displayInSideView
    }
    let at = siblings.firstIndex { $0 === tab }
    self.parent = parent
    above = at.flatMap { siblings[safe: $0 - 1] }
    below = at.flatMap { siblings[safe: $0 + 1] }
    first = at == 0
    if let parent, parent.parent == nil { parentSpot = [PageSpot(of: parent, in: workspace)] }
  }
}
