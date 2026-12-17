import CoreGraphics

/// The emboss's numbers containers lay out with (`EmbossedEdges`).
public enum EmbossMetrics {
  /// How far the shadow shows beyond the shape (offset plus blur: under half a level is left 4 pt out): a container that
  /// clips leaves this much room.
  public static let shadowReach: CGFloat = 5

  /// The black of a key's foot, the line pressed in along a raised face's bottom (`KeyEdge`): 6 % in light;
  /// 14 % in dark, on the page rows only, which take light's bottom rim too.
  public static func keyFootOpacity(dark: Bool) -> Double { dark ? 0.14 : 0.06 }
}
