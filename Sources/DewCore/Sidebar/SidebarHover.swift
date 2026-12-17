import CoreGraphics
import Foundation

/// Where the pointer is over a page row in the sidebar (`TabLiveState.sidebarHover`).
public enum SidebarRowHover: Equatable, Sendable {
  case none
  /// Over the row's pill.
  case row
  /// Over the pill's left third: the select-box zone (the favicon turns into the grip).
  case grip
  /// Over the right half of a main page's row with a side page attached (`Workspace.attachedSide`): the side page's half,
  /// whose buttons show instead of the main page's.
  case pairSide
}

/// A page row's pill inside its table row (`TabRow`): 36 pt tall, centered in the 40 pt row; a sub-page's starts after
/// its L-dot indicator. The whole pill is the row's hover, its left third the grip.
public enum SidebarHoverGeometry {
  /// The sub-page indicator's slot before a sub-page's pill.
  public static let subPageIndent = Metrics.tabPadding + Metrics.leftIconWidth

  /// A page on a folder's card is indented by `folderIndent` more, and ends `trailingInset` short of the row's edge.
  /// Pass the live Text-size-scaled `pillHeight` and `subPageIndent` when sampling drawn rows.
  public static func pillRect(inRow row: CGRect, isSubTab: Bool, folderIndent: CGFloat = 0, trailingInset: CGFloat = 0,
                              pillHeight: CGFloat? = nil, subPageIndent: CGFloat = SidebarHoverGeometry.subPageIndent) -> CGRect {
    let pill = pillHeight ?? DewType.height(DewSidebarSpacing.current.pillHeight)
    let inset = max(0, (row.height - pill) / 2)
    let indent = min((isSubTab ? subPageIndent : 0) + folderIndent, row.width)
    return CGRect(x: row.minX + indent, y: row.minY + inset, width: max(0, row.width - indent - trailingInset), height: row.height - 2 * inset)
  }

  /// The zone under `point` (in the row's coordinates): `.none` outside the pill. `paired`: the row is a pair's (its two
  /// halves split the pill in the middle, `TabRow`), whose grip is the left third of its main page's half: the rest
  /// of that half reaches its buttons.
  public static func zone(at point: CGPoint, inRow row: CGRect, isSubTab: Bool, folderIndent: CGFloat = 0,
                          trailingInset: CGFloat = 0, paired: Bool = false,
                          pillHeight: CGFloat? = nil, subPageIndent: CGFloat = SidebarHoverGeometry.subPageIndent) -> SidebarRowHover {
    let pill = pillRect(inRow: row, isSubTab: isSubTab, folderIndent: folderIndent, trailingInset: trailingInset,
                        pillHeight: pillHeight, subPageIndent: subPageIndent)
    guard pill.contains(point) else { return .none }
    if paired, point.x >= pill.midX { return .pairSide }
    return point.x < pill.minX + pill.width / (paired ? 6 : 3) ? .grip : .row
  }
}

/// The page row under the pointer, kept in one place. The sidebar list is its only writer: it samples the real pointer
/// whenever the pointer moves or anything moves under it (`TabListController.reconcileHover`), so a row can't stay
/// hovered after a missed "exited" — rows kept their own hover, set and cleared by hover callbacks, and a row that
/// moved, was handed another page or was hidden under a still pointer stayed hovered (a phantom ✓), its ✓'s
/// "mark as done" preview striking its sub-pages through.
///
/// Writes only what changed: moving the hover touches the page it leaves and the one it reaches, nothing else.
@MainActor
public final class SidebarHoverTracker {
  /// The hovered page.
  public private(set) weak var tab: BrowserTab?
  /// The workspace whose `hoveringTab` was set for it (a hovered page can move to another workspace).
  private weak var workspace: Workspace?

  public init() {}

  /// The page under the pointer (`.none` or nil: none).
  public func set(_ tab: BrowserTab?, zone: SidebarRowHover) {
    let target = zone == .none ? nil : tab
    if let current = self.tab, current !== target { release(current) }
    self.tab = target
    guard let target else { return }
    if target.liveState.sidebarHover != zone { target.liveState.sidebarHover = zone }
    let ws = target.workspace
    if ws !== workspace {
      if let old = workspace, old.liveState.hoveringTab === target { old.liveState.hoveringTab = nil }
      workspace = ws
    }
    if let ws, ws.liveState.hoveringTab !== target { ws.liveState.hoveringTab = target }
  }

  public func clear() { set(nil, zone: .none) }

  /// The hovered row's ✓ is under the pointer, or no longer is: its sub-pages strike through too. Only the hovered page
  /// can show it, so a late callback from a row that has lost the hover (or been handed another page) can't set it.
  public func setDonePreview(_ on: Bool, for tab: BrowserTab) {
    let on = on && tab === self.tab
    if tab.liveState.sidebarDonePreview != on { tab.liveState.sidebarDonePreview = on }
  }

  /// A row was handed another page: the page it showed loses its preview if it's still the hovered one (its ✓ moved
  /// out from under the pointer with the row).
  public func dropDonePreview(ofTabID id: UUID) {
    guard let tab, tab.id == id else { return }
    setDonePreview(false, for: tab)
  }

  private func release(_ tab: BrowserTab) {
    if tab.liveState.sidebarHover != .none { tab.liveState.sidebarHover = .none }
    if tab.liveState.sidebarDonePreview { tab.liveState.sidebarDonePreview = false }
    if let workspace, workspace.liveState.hoveringTab === tab { workspace.liveState.hoveringTab = nil }
    workspace = nil
  }
}
