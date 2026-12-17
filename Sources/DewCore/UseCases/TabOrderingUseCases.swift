import Foundation

/// "Pinned tabs first" ordering within a parent group.
@MainActor
public enum PinnedTabOrdering {
  /// Where `tab` must move so pinned tabs stay ahead of unpinned ones in its parent group, or nil. The group is the
  /// page's siblings in its own section (main, side): the target is always one of them or their
  /// subpages (measuring from the whole list sent a subpage unpinned below pinned siblings after the workspace's last
  /// page, where it showed as that page's subpage).
  public static func reorderTarget(for tab: BrowserTab, orderedPinnedTabList: Bool) -> (tab: BrowserTab, isAbove: Bool)? {
    guard orderedPinnedTabList else { return nil }
    guard let workspace = tab.workspace else { return nil }

    let tabsArray = workspace.tabsArray
    let section = workspace.tabList(for: tab)
    let tabListToOrder = section.filter { $0.parent == tab.parent && !$0.liveState.pendingDeletion }
    guard let currentIndex = tabListToOrder.firstIndex(of: tab) else { return nil }
    let firstUnpinnedTabIndex = tabListToOrder.firstIndex { !$0.pinned && $0 != tab } ?? tabListToOrder.count

    if tab.pinned {
      guard currentIndex > firstUnpinnedTabIndex else { return nil }
      return (tabListToOrder[firstUnpinnedTabIndex], true)
    }
    guard currentIndex < firstUnpinnedTabIndex - 1 else { return nil }
    // Below the last pinned sibling and the subpages right after it.
    let lastPinnedTab = tabListToOrder[firstUnpinnedTabIndex - 1]
    guard let lastPinnedIndex = tabsArray.firstIndex(of: lastPinnedTab) else { return nil }
    let subpages = tabsArray[(lastPinnedIndex + 1)...].prefix { $0.parent == lastPinnedTab }
    return (subpages.last ?? lastPinnedTab, false)
  }

  /// "Organize my pinned pages": the workspace's list
  /// with every sibling group ordered pinned first (each page followed by its subpages, recursively; order kept
  /// otherwise). Pages whose parent isn't in the list keep their place at the end (never dropped
  /// from the workspace).
  public static func pinnedFirstOrder(_ tabs: [BrowserTab]) -> [BrowserTab] {
    func sorted(_ group: [BrowserTab], parent: BrowserTab?) -> [BrowserTab] {
      var pinned: [BrowserTab] = []
      var unpinned: [BrowserTab] = []
      for tab in group where tab.parent === parent {
        let children = tabs.filter { $0.parent === tab }
        let subtree = [tab] + (children.isEmpty ? [] : sorted(children, parent: tab))
        if tab.pinned { pinned += subtree } else { unpinned += subtree }
      }
      return pinned + unpinned
    }
    let result = sorted(tabs, parent: nil)
    let placed = Set(result.map(ObjectIdentifier.init))
    return result + tabs.filter { !placed.contains(ObjectIdentifier($0)) }
  }
}

/// Ordered subtree capture and undo reinsertion math for "Mark as done".
@MainActor
public enum TabRemovalUseCase {
  /// The tab's children in workspace order (children not in the workspace are skipped).
  public static func orderedChildren(of tab: BrowserTab, in workspace: Workspace) -> [BrowserTab] {
    tab.childTabs.compactMap { child -> (Int, BrowserTab)? in
      guard let index = workspace.tabsArray.firstIndex(of: child) else { return nil }
      return (index, child)
    }.sorted { $0.0 < $1.0 }.map { $0.1 }
  }

  /// Puts the page back where it was by its neighbors (`Workspace.put`), then the captured subtree right after it, in
  /// order. `removed` are the children that went with the page (`BrowserActions.removingTab`: the unpinned ones of its
  /// pane): they are pages again. The others were only detached (the other pane's, pinned ones): they're re-attached
  /// while they are still loose pages of this workspace in the page's section with no subpages of their own, and the
  /// page is a page of its own; one marked as done,
  /// moved to another workspace or to the other section, made another page's subpage or given subpages since stays
  /// where it is (an undo out of order, Reopen closed page, would take that later move back, or nest two levels). Which
  /// is which was read off the child ("in Side or pinned: detached"), so a Side page's Side subpages came back still
  /// pending deletion, in the list but with no browser to load.
  public static func restoreSubtree(_ children: [BrowserTab], removed: [BrowserTab], and tab: BrowserTab, in workspace: Workspace,
                                    at spot: PageSpot) {
    tab.liveState.pendingDeletion = false
    workspace.put(tab, at: spot)
    var last = tab
    for child in children {
      if removed.contains(where: { $0 === child }) {
        child.liveState.pendingDeletion = false
        workspace.place(child, after: last)
        last = child
        continue
      }
      guard !child.liveState.pendingDeletion, child.workspace === workspace, child.parent == nil,
            tab.parent == nil, child.displayInSideView == tab.displayInSideView,
            !child.childTabs.contains(where: { !$0.liveState.pendingDeletion }) else { continue }
      workspace.attach(child, to: tab, after: last)
      last = child
    }
  }
}

/// Lock/unlock selection filter.
@MainActor
public enum TabPinningUseCase {
  public static func selectionToPin(from tabs: [BrowserTab]) -> [BrowserTab] {
    let containsTopLevelTab = tabs.contains { $0.parent == nil }
    return tabs.filter { !containsTopLevelTab || $0.parent == nil }
  }
}
