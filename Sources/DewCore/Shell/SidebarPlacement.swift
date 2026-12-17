import Foundation

/// Where the sidebar sits in every window (Settings › General › Look "Sidebar", `dew settings sidebar-position`).
/// One app-wide choice, this Mac's only (not synced): each window keeps its own
/// sidebar width, shown or hidden and docked or floating (`LayoutState`). Left is the sidebar as it always was; right
/// mirrors it, the workspace tiles on the window's outer edge. Top lays the pages out across the window as a strip of
/// pills, the workspaces and favorites in a rail on the left with the workspace column (Classic sidebar on), or the
/// workspace's chip at the strip's start with the workspace row (`SidebarStripItems`); bottom mirrors top, the strip
/// along the window's bottom edge and its drawers opening upward, the title row staying at the top.
public enum SidebarPlacement: String, Sendable, CaseIterable, Codable {
  case left, right, top, bottom

  /// What Settings and the command bar call it.
  public var title: String {
    switch self {
    case .left: return "Left"
    case .right: return "Right"
    case .top: return "Top"
    case .bottom: return "Bottom"
    }
  }

  /// The sidebar's column is on the window's right edge.
  public var isRight: Bool { self == .right }
  /// A strip across the window (top or bottom) rather than a column down it.
  public var isHorizontal: Bool { self == .top || self == .bottom }
  /// The top bar shows and hides with the sidebar: docked, both stay; hidden, both go and the top edge brings both
  /// (one button hides them together). "Always show top bar" doesn't apply here, and
  /// Settings, the command bar and the bar's menus leave it out; its stored value is kept for the other placements.
  /// Not at the bottom: there the title row is on its own at the top, as with a column.
  public var topBarHidesWithSidebar: Bool { self == .top }
  /// The toggle's symbol: the side it's on.
  public var toggleSymbol: String {
    switch self {
    case .left: return "sidebar.left"
    case .right: return "sidebar.right"
    case .top: return "rectangle.topthird.inset.filled"
    case .bottom: return "rectangle.bottomthird.inset.filled"
    }
  }
}
