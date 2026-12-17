import CoreGraphics

/// The drop-in's way into a closed folder's icon (`DragPreviewPanel.gulp`): the dragged preview's cursor point goes in
/// a straight line to the icon, slow at first and quickening (`eased`, t²), the preview shrinking about that point to
/// `endScale` as it goes; whole until `fadeFrom`, then fading out. `t` is the time through the gulp, 0…1.
///
/// One path, two ways to run it: moved by the main thread at each step (the step arm, `DEW_GULP_SWIFTUI=1`), or as Core
/// Animation animations the render server runs (`caTimingControlPoints` is exactly `eased`). The icon can move while
/// the preview goes (the row moves up as the drag's section labels go): the path always heads for the icon's latest
/// place, `pivot(at:)` with the latest `end`.
public enum FolderGulpPath {
  /// The preview's size at the end, of its size at the drop.
  public static let endScale: CGFloat = 0.12
  /// Whole until here, then fading out to nothing at the end.
  public static let fadeFrom = 0.6

  /// Drawn in: slow at first, quickening into the icon.
  public static func eased(_ t: Double) -> Double {
    let t = min(1, max(0, t))
    return t * t
  }

  /// A cubic Bézier timing curve that is exactly `eased`: with control points (1/3, 0) and (2/3, 1/3), x(s) = s and
  /// y(s) = s², so the curve's value at time t is t².
  public static let caTimingControlPoints: (Float, Float, Float, Float) = (1.0 / 3, 0, 2.0 / 3, 1.0 / 3)

  /// The preview's scale at `t`.
  public static func scale(at t: Double) -> CGFloat { 1 - (1 - endScale) * CGFloat(eased(t)) }

  /// The preview's opacity at `t`: 1 until `fadeFrom`, then down in a straight line to 0 at the end.
  public static func opacity(at t: Double) -> Double {
    t < fadeFrom ? 1 : max(0, 1 - (t - fadeFrom) / (1 - fadeFrom))
  }

  /// Where the cursor point is at `t`, going from `start` to the icon's latest place `end`.
  public static func pivot(from start: CGPoint, to end: CGPoint, at t: Double) -> CGPoint {
    let e = CGFloat(eased(t))
    return CGPoint(x: start.x + (end.x - start.x) * e, y: start.y + (end.y - start.y) * e)
  }

  /// Where a point `q` of the preview at the drop is at `t` (the preview scaled about its cursor point, which is on its
  /// way from `start` to `end`).
  public static func place(_ q: CGPoint, from start: CGPoint, to end: CGPoint, at t: Double) -> CGPoint {
    let p = pivot(from: start, to: end, at: t)
    let s = scale(at: t)
    return CGPoint(x: p.x + (q.x - start.x) * s, y: p.y + (q.y - start.y) * s)
  }

  /// The translation a layer's transform needs, besides its `scale`, to scale it about `pivot` rather than about its
  /// anchor (at `position`, in the same space): q' = position + s (q − position) + t = pivot + s (q − pivot).
  public static func pivotTranslation(scale s: CGFloat, pivot: CGPoint, position: CGPoint) -> CGVector {
    CGVector(dx: (1 - s) * (pivot.x - position.x), dy: (1 - s) * (pivot.y - position.y))
  }

  /// The preview's rect at the end, heading for `end`: shrunk to `endScale` about its cursor point, which is on `end`.
  public static func endRect(of content: CGRect, cursor: CGPoint, end: CGPoint) -> CGRect {
    CGRect(x: end.x + (content.minX - cursor.x) * endScale, y: end.y + (content.minY - cursor.y) * endScale,
           width: content.width * endScale, height: content.height * endScale)
  }

  /// Everywhere the preview is drawn on its way to `end`. At every `t`, each of its points is the point at the drop and
  /// the point at the end mixed by `eased(t)` (`place`), so it stays inside the box around both rects.
  public static func coverage(of content: CGRect, cursor: CGPoint, end: CGPoint) -> CGRect {
    content.union(endRect(of: content, cursor: cursor, end: end))
  }
}
