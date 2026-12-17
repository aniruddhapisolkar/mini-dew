import Foundation

/// Where the workspace row's tiles go, adapting to their number as Apple's grids do: one line while they fit across,
/// then as few rows as hold them, the rows only as wide as fills them, so no row is left half empty and the tiles
/// spread over the panel's width. Three rows at most; past them the workspaces scroll.
///
/// Only the regular workspaces: the special ones (Junk drawer, Agents) sit in the sidebar's bottom bar, between All
/// workspaces and "+", so nothing is anchored in the row.
///
/// The tiles sit `edge` in from the panel's sides, top and bottom alike, and at least `gap` apart, with room to breathe
/// between them. Rows are `gap` apart; across, the columns spread to fill the width.
public struct WorkspaceGridPlan: Equatable, Sendable {
  public struct Cell: Equatable, Sendable {
    public let id: UUID
    public let column: Int
    public let row: Int
  }

  /// The workspaces, in the row's order.
  public var cells: [Cell] = []
  /// Tiles across the panel.
  public var columns = 1
  /// Rows in view, and all of them.
  public var rows = 1
  public var allRows = 1

  /// The list look (the default, `WorkspaceRowLayout`): one workspace a line, its icon and then its name, the chip as
  /// wide as the row.
  public var isList = false

  public var isLine: Bool { allRows == 1 && !isList }
  public var scrolls: Bool { allRows > rows }

  /// A tile's cell (its chip).
  public static let cell: CGFloat = 28
  /// From the panel's edges to the tiles' cells, on every side.
  public static let edge: CGFloat = 12
  /// Between two rows' cells, and the least between two side by side.
  public static let gap: CGFloat = 18
  /// From one row's top to the next's.
  public static let rowPitch: CGFloat = cell + gap
  /// A slot: its cell and half the gap all round, so slots side by side never overlap.
  public static let slotHeight: CGFloat = rowPitch
  /// From the panel's top to the first row's slot (and from the last row's slot to its bottom).
  public static let inset: CGFloat = edge - gap / 2
  /// How much of the next row shows when the workspaces scroll: the gap's half and 10 pt of its tiles.
  public static let peek: CGFloat = gap / 2 + 10
  public static let maximumRows = 3
  /// One line's height.
  public static let lineHeight: CGFloat = 2 * inset + rowPitch

  // The list: lines 39 pt apart, their 30 pt chips 6 pt in from the panel's sides, top and bottom; six lines in view,
  // then they scroll (the lines 10 % further apart than an earlier 32, the icons and names a little bigger, so the
  // chips with them; then, the list the default, 10 % further apart again: 39, whole points, so every line sits on a
  // whole point and stays sharp at 1x).
  public static let listPitch: CGFloat = 39
  public static let listCell: CGFloat = 30
  public static let listEdge: CGFloat = 6
  public static let listMaximumRows = 6

  /// From one row's top to the next's (this plan's look).
  public var pitch: CGFloat { isList ? Self.listPitch : Self.rowPitch }
  /// From the panel's top to the first row's slot.
  public var top: CGFloat { isList ? Self.listEdge - (Self.listPitch - Self.listCell) / 2 : Self.inset }
  /// A cell's height (the list's chip, the grid's tile).
  public var cellHeight: CGFloat { isList ? Self.listCell : Self.cell }
  /// From the panel's sides to the cells.
  public var side: CGFloat { isList ? Self.listEdge : Self.edge }
  /// How much of the next row shows when they scroll.
  public var peekHeight: CGFloat { isList ? Self.listPitch / 2 : Self.peek }

  /// The panel's height: its rows in view, and a peek of the next when they scroll.
  public var height: CGFloat {
    scrolls ? top + CGFloat(rows) * pitch + peekHeight : 2 * top + CGFloat(rows) * pitch
  }
  /// All the rows' height (what scrolls).
  public var contentHeight: CGFloat { 2 * top + CGFloat(allRows) * pitch }

  /// How many tiles fit across `width`, `gap` apart at least.
  public static func across(width: CGFloat, minimum: Int = 3) -> Int {
    max(minimum, Int((width - 2 * edge + gap) / (cell + gap)))
  }

  /// - Parameters:
  ///   - workspaces: the regular workspaces, in the row's order.
  ///   - across: tiles that fit side by side (`across(width:)`).
  ///   - list: one workspace a line (the list look).
  public init(_ workspaces: [UUID], across: Int, list: Bool = false) {
    if list {
      isList = true
      allRows = max(1, workspaces.count)
      rows = min(Self.listMaximumRows, allRows)
      cells = workspaces.enumerated().map { Cell(id: $1, column: 0, row: $0) }
      return
    }
    let across = max(1, across)
    func rowsNeeded(_ count: Int, per: Int) -> Int { max(1, Int((Double(count) / Double(per)).rounded(.up))) }
    if workspaces.count <= across {
      columns = across
    } else {
      rows = min(Self.maximumRows, rowsNeeded(workspaces.count, per: across))
      columns = min(across, rowsNeeded(workspaces.count, per: rows))
      allRows = rowsNeeded(workspaces.count, per: columns)
    }
    let perRow = self.columns
    cells = workspaces.enumerated().map { Cell(id: $1, column: $0 % perRow, row: $0 / perRow) }
  }

  /// From one column's cell center to the next's: the first and last columns' cells `edge` in from the sides.
  public func step(width: CGFloat) -> CGFloat {
    guard columns > 1 else { return width }
    return (width - 2 * Self.edge - Self.cell) / CGFloat(columns - 1)
  }

  /// A tile's slot in the panel (before scrolling): its cell in the middle, half the gap around it, never wider than
  /// it's tall (so the first and last slots stay inside the panel).
  public func slot(_ cell: Cell, width: CGFloat) -> CGRect {
    if isList {
      return CGRect(x: Self.listEdge, y: top + CGFloat(cell.row) * pitch, width: max(Self.cell, width - 2 * Self.listEdge), height: pitch)
    }
    let step = step(width: width)
    let midX = columns > 1 ? Self.edge + Self.cell / 2 + CGFloat(cell.column) * step : width / 2
    let slotWidth = min(step, Self.slotHeight)
    return CGRect(x: midX - slotWidth / 2, y: Self.inset + CGFloat(cell.row) * Self.rowPitch, width: slotWidth, height: Self.slotHeight)
  }

  /// The workspaces in reading order.
  public var order: [UUID] { cells.map(\.id) }
}
