import AppKit
import DewCore

/// The column's gutter and depth rules on the drawer's rows, which the drag reads as whole lines (`StripDrawer`'s
/// `laidFrames`, 2026-12-07): a subpage's pill is indented, but its row runs from the list's edge, as the column's row
/// is the list's whole width whatever its depth.
extension StripDrawer {
  /// Where a row's label starts on its line, for the depth a pointer across it asks for (the column's `labelFraction`,
  /// `DragController.trackTabDrag`): past a subpage's own indent, and past a folder's left gutter.
  static func labelInset(of entry: StripRowEntry, inFolder: Bool) -> CGFloat {
    var inset: CGFloat = inFolder ? FolderMetrics.indent : 0
    if case .member(_, _, _, true) = entry.kind { inset += subIndent }
    return inset
  }

  /// The same on a line that is no other page's row: the dragged page's own row at its pickup, the slot it stands in,
  /// and the room between two rows. Past a folder's left gutter only, never a subpage's indent, as the column measures
  /// the dragged page's own row whatever depth it shows (`DragController.trackTabDrag`'s pickup band and its
  /// `tab !== session.draggingTab`). Review 12 (2026-12-07): measured across the whole line, the 45 % mark stood 16 pt
  /// left of the column's in a 300 pt folder drawer, and a pointer between the two kept a subpage under its parent.
  static func ownInset(inFolder: Bool) -> CGFloat { inFolder ? FolderMetrics.indent : 0 }

  /// A folder's drawer, the pointer on none of its rows (between two, above the first, under the last): whether it's in
  /// the folder's left gutter there, which takes a page out of the folder as on a row (`DragController.pastFolderIndent`:
  /// out left of the indent, back in 8 pt right of it). Nil in a page's drawer, which has no gutter.
  static func folderGutter(at point: CGPoint, viewport: CGRect?, item: SidebarStripItem?,
                           _ session: TabDragSession) -> (folder: PageFolder, out: Bool?)? {
    guard let viewport, case .folder(let folder, _)? = item else { return nil }
    return (folder, DragController.pastFolderIndent(point.x - viewport.minX, inFolder: true, own: false, session))
  }
}

extension TabDragSession {
  /// The depth a release gives the dragged page: the one the pointer chose across a row, and with none chosen yet the
  /// page's own (`TabDropResolver.dropPages`). The slot is drawn at it, as the column draws the dragged row
  /// (`SidebarRowsBuilder`'s `isRoot`): a subpage picked up between the 45 and 55 % marks showed a level slot and was
  /// let go a subpage (2026-12-07).
  var landsAsSubTab: Bool { draggedIsSubTab ?? draggingTab?.isSubTab ?? false }
}
