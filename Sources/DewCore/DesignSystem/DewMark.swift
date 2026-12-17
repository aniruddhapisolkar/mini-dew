import CoreGraphics

/// The Dew mark: the app icon picked in Settings › App icon without its rounded-square tile, just its art (the sun and
/// the glass wave), in the icon's own colors, its Light look on a light surface and its Dark look on a dark one
/// (`Dew mark/dew_mark*.imageset`, made from the icons' own layers and tiles by `scripts/dew-mark-art.py`).
/// It stands for any page with no icon of its own, Dew's own pages and websites alike, in full color for both: in
/// the sidebar's rows, the workspace overview, the sign-in window's preview; and above
/// "Sign in to Dew".
public enum DewMark {
  /// The Dew mark's symbol name: Dew Agent's icon wherever it's drawn (Lazy Search, the command bar, the agent picker,
  /// the top bar, the Agent hub, its chat rows, the setup chat), and a page's icon in Lazy Search and the command bar
  /// when it has none (`LazySearchOptionsBuilder.pageIcon`). As an `IconSpec` symbol (`.symbol`, an image's fallback)
  /// `IconGlyph` draws it filling its box; as a custom one (`.custom`) at a glyph's size. As an image's fallback it shows
  /// once the image is known to be missing (`CommandImageCache.foundNothing`); before that, the quiet `FaviconPlaceholder`.
  public static let symbol = "dew.mark"
  /// The closed chat button keeps the mark in gray until the chat opens.
  public static let monochrome = "dew.mark.monochrome"
  public static func drawsMark(_ name: String) -> Bool { name == symbol || name == monochrome }
  /// The mark's side for a glyph set at `pointSize`: a little over the font's size, as a symbol fills it.
  public static func side(forPointSize pointSize: CGFloat) -> CGFloat { (pointSize * 1.15).rounded() }
  /// Up to this size (points) the small picture, made for a 15-18 pt row, is drawn; above it the big one.
  static let smallUpTo: CGFloat = 24
}
