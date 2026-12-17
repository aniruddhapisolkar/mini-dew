import CoreGraphics

/// The favorites' grid above the pages (`FavoritesSectionView`): places (the favorites, then a "+" while their last row has a
/// free place: `places`) in rows of three, row by row. Four places share one row of four instead of three and one on a
/// row of its own, while each tile stays at least as wide as it is tall; a narrower sidebar keeps
/// three and one. Five and more go back to rows of three, as many rows as they take (`BrowserLibrary.favoriteLimit`). The outer tiles sit on a selected page's edges: `width` is the
/// grid's, and the tiles share what's left after the 8 pt gaps (`columnSpacing`). One favorite spans two columns, the "+"
/// the third (`columnRange`).
/// A resize drag past the narrowest sidebar (letting go there hides it) hides the columns that no longer fit and the rest
/// grow to fill the row (`shownColumns`).
public enum FavoriteGrid {
  public static let tileHeight: CGFloat = 42
  /// Between the rows: the same 8 pt as between the columns.
  public static let rowSpacing: CGFloat = 8
  /// The narrowest a tile gets in a row of four (as wide as it is tall).
  public static let minFourTileWidth: CGFloat = tileHeight
  /// The grid at the narrowest sidebar: the sidebar less its workspace column (44 pt) and three 8 pt margins
  /// (`SidebarView`).
  public static let narrowestWidth: CGFloat = Metrics.sidebarMinWidth - Metrics.workspaceTilePitch - 3 * 8
  /// The narrowest a tile gets: in a row of three at the narrowest sidebar (32 pt).
  public static let minTileWidth: CGFloat = tileWidth(columns: 3, width: narrowestWidth)

  /// Between the columns: `rowSpacing`, in rows of three or four, so every gap in the grid is the same; the tiles share
  /// the rest of the row.
  public static func columnSpacing(columns: Int) -> CGFloat {
    rowSpacing
  }

  public static func tileWidth(columns: Int, width: CGFloat) -> CGFloat {
    (width - CGFloat(columns - 1) * columnSpacing(columns: columns)) / CGFloat(columns)
  }

  /// Four tiles fit in one row `width` wide.
  public static func fitsFourInARow(width: CGFloat) -> Bool {
    tileWidth(columns: 4, width: width) >= minFourTileWidth
  }

  public static func columns(places: Int, width: CGFloat) -> Int {
    places == 4 && fitsFourInARow(width: width) ? 4 : 3
  }

  public static func rows(places: Int, width: CGFloat) -> Int {
    let columns = columns(places: places, width: width)
    return (max(1, places) + columns - 1) / columns
  }

  public static func height(places: Int, width: CGFloat) -> CGFloat {
    let rows = rows(places: places, width: width)
    return CGFloat(rows) * tileHeight + CGFloat(rows - 1) * rowSpacing
  }

  /// The places of `favorites` favorites: one more after them for the "+" while the set is under `limit`
  /// (`BrowserLibrary.favoriteLimit`) and their last row has a free place (five have it), not when it would start a row
  /// or turn three into a row of four (empty while a page or a tile is dragged, so the tiles keep their places).
  /// `fitsFour`: `fitsFourInARow` for the grid's width, so four in a row of four have none. A set past `limit` (its rows
  /// went down) keeps every favorite, in as many rows as they take, with no "+".
  public static func places(favorites: Int, limit: Int, fitsFour: Bool) -> Int {
    guard favorites < limit, favorites % 3 != 0, !(favorites == 4 && fitsFour) else { return favorites }
    return favorites + 1
  }

  public static func places(favorites: Int, limit: Int, width: CGFloat) -> Int {
    places(favorites: favorites, limit: limit, fitsFour: fitsFourInARow(width: width))
  }

  /// The columns `place` takes: one each, row by row. When the places don't fill the first row (one favorite and the
  /// "+"), the first grows over the free columns, so the last stays at the row's end (a lone favorite takes two columns).
  public static func columnRange(place: Int, places: Int, columns: Int) -> Range<Int> {
    let free = max(0, columns - places)
    guard place > 0 else { return 0..<(1 + free) }
    let column = place % columns + free
    return column..<(column + 1)
  }

  /// Each place's frame in the grid (origin at its top-left), row by row.
  public static func frames(places: Int, width: CGFloat) -> [CGRect] {
    frames(places: places, width: width, shownColumns: shownColumns(width: width))
  }

  /// Each place's frame with `shownColumns` columns shown (the section's, which follows the width a moment later: the
  /// places change with the tiles that show). Past the narrowest sidebar the shown columns share the row, never narrower than
  /// `minTileWidth`, resizing and growing rather than moving; a hidden column's places
  /// sit at their narrowest on the row's right edge, where a column shows again; a place spanning columns keeps the
  /// shown ones.
  public static func frames(places: Int, width: CGFloat, shownColumns: Int?) -> [CGRect] {
    let columns = columns(places: places, width: width)
    let gap = columnSpacing(columns: columns)
    let shown = min(columns, shownColumns ?? columns)
    let tile = shown > 0 ? max(minTileWidth, (width - CGFloat(shown - 1) * gap) / CGFloat(shown)) : minTileWidth
    return (0..<places).map { i in
      let span = columnRange(place: i, places: places, columns: columns).clamped(to: 0..<shown)
      let y = CGFloat(i / columns) * (tileHeight + rowSpacing)
      guard !span.isEmpty else { return CGRect(x: max(0, width - minTileWidth), y: y, width: minTileWidth, height: tileHeight) }
      return CGRect(x: CGFloat(span.lowerBound) * (tile + gap), y: y, width: CGFloat(span.count) * (tile + gap) - gap,
                    height: tileHeight)
    }
  }

  /// How many columns show in a grid `width` wide: nil (all of them) from the narrowest sidebar up. Narrower, while a
  /// resize drag is on its way to hiding the sidebar, the columns whose tiles would be narrower than `minTileWidth` hide
  /// instead of squeezing into slivers, the last first, as a page's title does. So the last
  /// column hides right where letting go would hide the sidebar. The rows stay, so the pages below
  /// don't move.
  public static func shownColumns(width: CGFloat) -> Int? {
    guard width < narrowestWidth else { return nil }
    let gap = columnSpacing(columns: 3)
    // Three need the narrowest width.
    return max(0, min(2, Int(((width + gap) / (minTileWidth + gap)).rounded(.down))))
  }

  /// Whether `place` of `places` shows while `shownColumns` columns do (rows of three then).
  public static func isShown(place: Int, places: Int, shownColumns: Int?) -> Bool {
    shownColumns.map { columnRange(place: place, places: places, columns: 3).lowerBound < $0 } ?? true
  }

  /// Whether `place` of `places` shows in a grid `width` wide.
  public static func isShown(place: Int, places: Int, width: CGFloat) -> Bool {
    isShown(place: place, places: places, shownColumns: shownColumns(width: width))
  }

  /// The shown place whose tile contains `point` (grid coordinates, top-left origin); nil in a gap or outside. The places
  /// stay put while the tiles change order, so a dragged tile's target doesn't depend on where the tiles were last drawn.
  public static func place(at point: CGPoint, places: Int, width: CGFloat) -> Int? {
    let tiles = frames(places: places, width: width)
    return tiles.indices.first { tiles[$0].contains(point) && isShown(place: $0, places: places, width: width) }
  }
}
