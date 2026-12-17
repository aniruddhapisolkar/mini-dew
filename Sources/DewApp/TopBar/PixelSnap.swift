import AppKit

/// Where a drawn image (a symbol's, a favicon's) goes: its frame's top-left corner rounded to the window's device
/// pixels, and the image drawn there at its own size. The app's glyphs are bitmaps made at the symbol's size rounded up
/// to whole pixels; laid at the unrounded frame (a center between two pixels, a size a fraction short of the bitmap's),
/// Core Animation resampled them half a pixel over and a little smaller, so every top bar glyph came out softer and
/// lighter (19 Nov: the sidebar button's three marks ran into one bar). `snap` gives the frame that draws
/// the bitmap 1:1 on whole device pixels. `Pixel` (Support/) rounds a frame the same way in a view's own space; this
/// rounds in the window's (for views on a fraction of a point) and sizes the frame to the bitmap's pixels, so the
/// picture isn't resampled either.
@MainActor
enum PixelSnap {
  /// `rect` (in `view`'s coordinates, the image's unrounded frame) with its top-left corner on the nearest device pixel
  /// of the window (top-down) and its size the bitmap's (`rect`'s size rounded up to whole pixels). Unchanged outside a
  /// window. Ignores layer transforms between the view and the window: it's for the resting frame, the one a capture
  /// compares.
  static func snap(_ rect: CGRect, in view: NSView) -> CGRect {
    guard let window = view.window, rect.width.isFinite, rect.height.isFinite else { return rect }
    let s = window.backingScaleFactor
    let size = CGSize(width: ceil(rect.width * s - 0.001) / s, height: ceil(rect.height * s - 0.001) / s)
    let corner = CGPoint(x: rect.minX, y: view.isFlipped ? rect.minY : rect.maxY)
    let inWindow = view.convert(corner, to: nil)
    let top = window.frame.height - inWindow.y
    // SwiftUI's rounding (`Pixel.round`: a half going down the screen and right), in the window's top-down space.
    let dx = Pixel.round(inWindow.x, scale: s) - inWindow.x
    let dTop = Pixel.round(top, scale: s) - top
    let x = rect.minX + dx
    let y = view.isFlipped ? rect.minY + dTop : rect.maxY - dTop - size.height
    return CGRect(x: x, y: y, width: size.width, height: size.height)
  }

  /// `layer` (a direct sublayer of `view`'s layer, or of a layer laid at `offset` in it with no transform at rest) at
  /// `snap(rect)`: bounds and position (it keeps its anchor point at its center, so a scale or turn stays about it).
  static func place(_ layer: CALayer, _ rect: CGRect, in view: NSView, offset: CGPoint = .zero) {
    let r = snap(rect, in: view).offsetBy(dx: -offset.x, dy: -offset.y)
    let bounds = CGRect(origin: .zero, size: r.size)
    let position = CGPoint(x: r.midX, y: r.midY)
    if layer.bounds != bounds { layer.bounds = bounds }
    if layer.position != position { layer.position = position }
  }

  /// Every view under `view` lays out again: what snapped in it moved on the screen with it.
  static func relayout(_ view: NSView) {
    for sub in view.subviews {
      sub.needsLayout = true
      relayout(sub)
    }
  }
}
