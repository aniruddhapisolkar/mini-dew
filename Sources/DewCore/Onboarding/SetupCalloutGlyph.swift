import CoreGraphics

/// The setup callout's disc glyph, placed by eye so the cursor looks centered in its circle. An arrow's mass is down and
/// left of its box's middle (its tip at the top left), so a box-centered cursor reads low and to the left in its 18 pt
/// disc; it moves up and right by the difference, measured on the 9.5 pt bold glyph. Symmetric glyphs stay box-centered.
public enum SetupCalloutGlyph {
  /// How far `symbol` moves from its box-centered place in the disc (y down).
  public static func offset(_ symbol: String) -> CGSize {
    symbol.hasPrefix("cursorarrow") ? CGSize(width: 0.75, height: -0.75) : .zero
  }
}
