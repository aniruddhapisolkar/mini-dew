import Foundation

/// What ⌘⌫ and ⌥⌘⌫ do in Lazy Search's field (⌘⌫ is also a text field shortcut):
/// ⌘⌫ is the field's own while there's text before the caret or a selection, deleting to the line's start as in any Mac
/// text field. With the field empty, or the caret at its very start and nothing selected, it acts on the highlighted
/// row (or History's picked rows): a page from history leaves history, a saved page in ★ Bookmarks leaves Shelves.
/// ⌥⌘⌫ always acts on the row, whatever is typed, and never edits the text. ⇧⌘⌫ is no row key: the field's only.
public enum LazySearchDeleteKey: Equatable, Sendable {
  /// The highlighted row, or the picked rows.
  case row
  /// The field: deletes to the line's start, or the selection.
  case field

  /// - Parameters:
  ///   - option: ⌥ held with ⌘.
  ///   - shift: ⇧ held with ⌘.
  ///   - caret: where the selection starts, in UTF-16 units.
  ///   - selectionLength: how much is selected.
  ///   - completionRemainderSelected: the selection is only the gray completion's rest after what was typed, which
  ///     the field selected itself: not a selection of the person's, so the caret counts as at its start.
  public static func target(option: Bool, shift: Bool = false, caret: Int, selectionLength: Int,
                            completionRemainderSelected: Bool = false) -> LazySearchDeleteKey {
    if shift { return .field }
    if option { return .row }
    let selected = completionRemainderSelected ? 0 : selectionLength
    return caret == 0 && selected == 0 ? .row : .field
  }
}
