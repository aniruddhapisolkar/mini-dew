import Foundation

/// Keyboard reorder (move tab up/down) and relative moves, computed as a plan, by
/// identity.
@MainActor
public enum MoveTabUseCase {
  /// A move by identity: `tab` and its subpages, as one block, right before `anchor` (`above`) or right after it
  /// (`Workspace.place`). Indices taken from the list assumed each page's subpages sat right after it in the whole list,
  /// and a page of the other section between them (a subpage sent to Side) moved the block into another page's run.
  public struct Plan {
    public let tab: BrowserTab
    public let anchor: BrowserTab
    public let above: Bool
  }

  /// Above the sibling above it in its list (the page above with the same parent), with its subpages. nil when it can't:
  /// no workspace, first among its siblings, or that sibling across its list's line.
  public static func planMoveUp(_ tab: BrowserTab) -> Plan? {
    guard let workspace = tab.workspace else { return nil }
    let primary = !tab.displayInSideView
    let tabList = primary ? workspace.primaryTabs : workspace.secondaryTabs
    guard let index = tabList.firstIndex(of: tab),
          let other = tabList[..<index].last(where: { $0.parent === tab.parent }) else { return nil }
    // ⌥↑ stops at its list's line (`PinnedSection`; the split screen has none): the first page under it doesn't go up
    // among the pinned ones. Only Lock puts a page there, never a key held a moment too long.
    guard PinnedSection.contains(other) == PinnedSection.contains(tab) else { return nil }
    return Plan(tab: tab, anchor: other, above: true)
  }

  /// Below the sibling below it and that sibling's subpages (symmetric to `planMoveUp`).
  public static func planMoveDown(_ tab: BrowserTab) -> Plan? {
    guard let workspace = tab.workspace else { return nil }
    let primary = !tab.displayInSideView
    let tabList = primary ? workspace.primaryTabs : workspace.secondaryTabs
    guard let index = tabList.firstIndex(of: tab),
          let other = tabList[(index + 1)...].first(where: { $0.parent === tab.parent }) else { return nil }
    // ⌥↓ stops at the line too: the last pinned page doesn't go down among the others.
    guard PinnedSection.contains(other) == PinnedSection.contains(tab) else { return nil }
    return Plan(tab: tab, anchor: workspace.runEnd(of: other), above: false)
  }

  /// `tab` and its subpages right above or below `otherTab`. nil if either isn't in `workspace`, or `otherTab` is `tab`
  /// or one of its subpages.
  public static func plan(moving tab: BrowserTab, relativeTo otherTab: BrowserTab, isAbove: Bool, in workspace: Workspace) -> Plan? {
    guard tab !== otherTab, otherTab.parent !== tab,
          workspace.tabs.contains(where: { $0 === tab }), workspace.tabs.contains(where: { $0 === otherTab }) else { return nil }
    return Plan(tab: tab, anchor: otherTab, above: isAbove)
  }
}

extension Array {
  public subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}
