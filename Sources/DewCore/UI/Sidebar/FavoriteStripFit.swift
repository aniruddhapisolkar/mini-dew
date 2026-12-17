import CoreGraphics

/// How many favorites the top or bottom strip's well shows (`SidebarStrip`), with more "Favorite rows": the first
/// `alwaysShown` (today's six) always, as the strip always showed them, the pages giving way; past them, as many more as
/// fit while the pages keep `pagesRoom`. When some don't fit, the well's last place is a "+N" tile for the rest. Six or
/// fewer lay out as before.
public enum FavoriteStripFit {
  /// Shown whatever the width: the favorites the strip had room for before more rows.
  public static let alwaysShown = BrowserLibrary.defaultFavoriteLimit
  /// The pages keep this much of the row before the well gives up a tile: two even pills' room, as the strip's buttons
  /// keep it before they fold.
  public static let pagesRoom: CGFloat = 2 * 112

  public struct Shown: Equatable, Sendable {
    /// Favorites in the well, in order from the first.
    public var tiles: Int
    /// The ones left off: a "+N" tile in the well's last place when more than none.
    public var more: Int
    /// The well's places: the tiles, and the "+N" tile when there is one.
    public var places: Int { tiles + (more > 0 ? 1 : 0) }
  }

  /// The well for `favorites` favorites, places `tile` wide and `gap` apart, with `room` the width the row has for the
  /// well's places past the first `alwaysShown` and the pages (the row less what's before the well, its buttons and +).
  public static func shown(favorites: Int, room: CGFloat, tile: CGFloat, gap: CGFloat) -> Shown {
    guard favorites > alwaysShown else { return Shown(tiles: favorites, more: 0) }
    let pitch = tile + gap
    // Places past the first six that fit while the pages keep their room.
    let extra = max(0, Int(((room - pagesRoom) / pitch).rounded(.down)))
    if alwaysShown + extra >= favorites { return Shown(tiles: favorites, more: 0) }
    // The last place that fits is "+N" (and with none to spare, it's the seventh anyway: it's the way to the rest).
    let tiles = alwaysShown + max(0, extra - 1)
    return Shown(tiles: tiles, more: favorites - tiles)
  }

  /// The well's width for `places` places (its 4 pt padding round them).
  public static func wellWidth(places: Int, tile: CGFloat, gap: CGFloat, pad: CGFloat) -> CGFloat {
    2 * pad + CGFloat(places) * tile + CGFloat(max(0, places - 1)) * gap
  }
}
