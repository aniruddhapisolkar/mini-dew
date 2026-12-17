import AppKit
import DewCore

/// The workspace row's icons (`WorkspaceRowView` hosts them; Core Animation moves them), every icon in the same 28 pt
/// cell (an emoji and a picture take the same room, so the gaps are even). `WorkspaceGridPlan` places
/// them: one line while everything fits, then the workspaces in balanced rows, scrolling past
/// three rows, 12 pt in from every side of the row and 18 pt apart at least. Only the regular
/// workspaces: Dew's own sit in the sidebar's bottom bar (`SidebarBottomWorkspaceButton`), and
/// the "+" in its bottom-right corner (`SidebarCreateButton`). Their places are the plan's slots, so
/// their drop frames are worked out from the plan rather than reported by the views.
enum WorkspaceRowSlots {
  /// The cell: the selected workspace's chip, the hover's, the drop target's.
  static let cell: CGFloat = WorkspaceGridPlan.cell
  /// From a slot's top to its cell.
  static let insetY: CGFloat = (WorkspaceGridPlan.slotHeight - cell) / 2
  /// The chip's corners (a page row's 10 pt corners less the 4 pt the row once had above the cell).
  static let cellRadius: CGFloat = 6
  /// The workspace's icon in its cell (15 pt).
  static let iconSize: CGFloat = 15
  /// The list look's icon and name (10-15 % bigger than the grid's 15 pt icon and the page rows'
  /// 13 pt titles).
  static var listIconSize: CGFloat { DewType.icon(17) }
  static let listNameSize: CGFloat = 14.5

  /// The regular workspaces in the row's order (a dragged tile at its projected place).
  @MainActor static func regular(_ app: AppState) -> [Workspace] {
    let regular = app.drawnWorkspaces.filter { !$0.isSpecial }
    return app.sidebar.workspaceDrag?.projected(regular) ?? regular
  }

  /// The special workspaces this window draws (Junk drawer, Agent hub): the sidebar's bottom bar's, not the row's.
  @MainActor static func special(_ app: AppState) -> [Workspace] {
    app.drawnWorkspaces.filter(\.isSpecial)
  }

  /// Where the tiles go across `width` (`WorkspaceGridPlan`).
  @MainActor static func plan(_ app: AppState, width: CGFloat, fitsNarrowWidth: Bool = false) -> WorkspaceGridPlan {
    plan(regular(app).map(\.id), width: width, list: WorkspaceRowLayout.shared.isList, fitsNarrowWidth: fitsNarrowWidth)
  }

  static func plan(_ ids: [UUID], width: CGFloat, list: Bool, fitsNarrowWidth: Bool) -> WorkspaceGridPlan {
    WorkspaceGridPlan(ids, across: WorkspaceGridPlan.across(width: width, minimum: fitsNarrowWidth ? 1 : 3), list: list)
  }

  @MainActor static func byID(_ app: AppState) -> [UUID: Workspace] {
    Dictionary(app.drawnWorkspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// ⌘1…⌘9 go to the first nine workspaces this window draws, specials included (`numberedWorkspaceIDs`).
  @MainActor static func numbers(_ app: AppState) -> [UUID: Int] {
    var out: [UUID: Int] = [:]
    for (i, ws) in app.drawnWorkspaces.prefix(9).enumerated() { out[ws.id] = i + 1 }
    return out
  }
}

/// The workspace row's look: one workspace a line, its icon and then its name (the default), or the grid of icons.
/// The grid is kept behind the default `DewWorkspaceRowLayout` (`defaults write com.dewbrowser.macos
/// DewWorkspaceRowLayout grid`, or the launch argument `-DewWorkspaceRowLayout grid`); the E2E tests switch it in place,
/// and the row, reading it in its observation, lays out again.
@MainActor @Observable final class WorkspaceRowLayout {
  static let shared = WorkspaceRowLayout()
  var isList: Bool

  init(defaults: UserDefaults = .standard) {
    isList = defaults.string(forKey: "DewWorkspaceRowLayout") != "grid"
  }
}
