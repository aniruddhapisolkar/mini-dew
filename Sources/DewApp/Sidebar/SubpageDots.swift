import AppKit
import DewCore

/// A subpage's mark (`SubTabIndicator`): an L of 2 pt dots in the icon slot before its pill, five rows of dots 2 pt
/// apart (an 18 pt square) centered in that slot: one dot above the middle column, then the middle two of the row below
/// and, while the row is the active one, a third; the accent (opaque) when active, else primary; 35 % unless active or
/// hovered. The column's rows draw it (`TabRow.layoutSubTabDots`), and the strip's lists with them (`StripSubpageDots`),
/// so a subpage reads the same in the bar's drawer and ☰'s list as in the column (2026-12-07).
@MainActor
enum SubpageDots {
  /// The grid's side.
  static let grid: CGFloat = 18

  /// The grid's origin in a row `rowHeight` tall whose icon slot starts at `slotStart`: centered in the slot, on whole
  /// pixels (at 8.5 pt every dot was drawn over two pixels: pixel sweep).
  static func origin(slotStart: CGFloat, rowHeight: CGFloat, scale: CGFloat) -> CGPoint {
    CGPoint(x: Pixel.round(slotStart + (RowSize.iconSlot - grid) / 2, scale: scale),
            y: Pixel.round((rowHeight - grid) / 2, scale: scale))
  }

  /// The dots from `origin`: three, and a fourth while the row is the active one.
  static func path(at origin: CGPoint, active: Bool) -> CGPath {
    let path = CGMutablePath()
    var cells = [(1, 2), (2, 2), (2, 3)]
    if active { cells.append((2, 4)) }
    for (row, col) in cells {
      path.addEllipse(in: CGRect(x: origin.x + CGFloat(col) * 4, y: origin.y + CGFloat(row) * 4, width: 2, height: 2))
    }
    return path
  }

  /// Their ink: the row's accent (opaque) while it's the active one, else primary.
  static func color(active: Bool, accent: NSColor) -> NSColor { active ? accent : .labelColor }

  /// 35 % unless the row is active or hovered.
  static func opacity(active: Bool, hovered: Bool) -> CGFloat { active || hovered ? 1 : 0.35 }
}
