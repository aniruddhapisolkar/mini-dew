import AppKit

/// Frames go on whole device pixels: a frame's origin goes to the nearest pixel, a half going down the screen and to
/// the right (a 15 pt favicon centered in a 40 pt row lands 13 pt down, not 12.5). Core Animation draws a layer at a
/// half-pixel origin a pixel short (up), and blurs a picture's edges over two pixels. The app rounds the frames it
/// centers so, in a flipped (top-left) view's space. Pixel sweep, 19 Nov 2026: a favicon, the New Page ＋ and the
/// workspace title's icon each sat 1 px higher than the reference capture at 1x; the new-workspace ＋ was blurred.
enum Pixel {
  /// `value` on the nearest pixel at `scale`, a half going up (SwiftUI's rounding).
  static func round(_ value: CGFloat, scale: CGFloat) -> CGFloat {
    (value * scale).rounded(.toNearestOrAwayFromZero) / scale
  }

  /// `rect` moved so its origin is on a pixel (its size kept).
  static func origin(_ rect: CGRect, scale: CGFloat) -> CGRect {
    CGRect(x: round(rect.minX, scale: scale), y: round(rect.minY, scale: scale), width: rect.width, height: rect.height)
  }

  /// `size` centered on `center`, its origin on a pixel.
  static func centered(_ size: CGSize, on center: CGPoint, scale: CGFloat) -> CGRect {
    origin(CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height), scale: scale)
  }

  /// A thin shape's frame: both of its edges on pixels, so a 0.5 pt line has no height at 1x (it isn't drawn) and one
  /// pixel at 2x. Rounded in `layer`'s window space (the root layer's), back in `superlayer`'s; nil when it rounds to
  /// nothing.
  static func edges(_ rect: CGRect, in superlayer: CALayer?, scale: CGFloat) -> CGRect? {
    var root = superlayer
    while let up = root?.superlayer { root = up }
    guard let superlayer, let root else {
      let top = round(rect.minY, scale: scale), bottom = round(rect.maxY, scale: scale)
      return bottom > top ? CGRect(x: rect.minX, y: top, width: rect.width, height: bottom - top) : nil
    }
    let r = superlayer.convert(rect, to: root)
    let top = round(r.minY, scale: scale), bottom = round(r.maxY, scale: scale)
    guard bottom > top else { return nil }
    let back = root.convert(CGRect(x: r.minX, y: top, width: r.width, height: bottom - top), to: superlayer)
    return CGRect(x: rect.minX, y: back.minY, width: rect.width, height: back.height)
  }

  /// A thin shape's frame in `view` (`rect` in its coordinates): both edges on whole pixels of its grid (`PixelRoot`:
  /// the window's, or a list cell's own). nil when it rounds to nothing (a 0.5 pt line at 1x).
  @MainActor
  static func swiftUIEdges(_ rect: CGRect, in view: NSView) -> CGRect? {
    guard let window = view.window, let height = window.contentView?.bounds.height else {
      let top = round(rect.minY, scale: 2), bottom = round(rect.maxY, scale: 2)
      return bottom > top ? CGRect(x: rect.minX, y: top, width: rect.width, height: bottom - top) : nil
    }
    let scale = window.backingScaleFactor
    // The grid's top in window y from the top of the content.
    let origin = gridTopLeftInWindow(of: view).map { height - $0.y } ?? 0
    func fromTop(_ y: CGFloat) -> CGFloat { height - view.convert(NSPoint(x: 0, y: y), to: nil).y }
    func back(_ t: CGFloat) -> CGFloat { view.convert(NSPoint(x: 0, y: height - t), from: nil).y }
    let a = fromTop(rect.minY) - origin, b = fromTop(rect.maxY) - origin
    let top = round(min(a, b), scale: scale) + origin, bottom = round(max(a, b), scale: scale) + origin
    guard bottom > top else { return nil }
    let y0 = back(top), y1 = back(bottom)
    return CGRect(x: rect.minX, y: min(y0, y1), width: rect.width, height: abs(y1 - y0))
  }
}

/// A view whose content is laid out on a pixel grid of its own, starting at its top-left corner, instead of the
/// window's: a list cell (`HostingCellView`). A row under a section's 24.5 / 32.5 pt label starts on a half point; its
/// text, icons and thin lines round from there, so they're drawn on the half point too (20 Nov: rounded in
/// the window, they came out a pixel apart and sharper, and Main's hairline, which rounds away at 1x, was drawn).
/// `TextPixels` and `Pixel.swiftUIEdges` round from the nearest one.
@MainActor
protocol PixelRoot: NSView {}

extension Pixel {
  /// The top-left corner (in the window, y up) of the grid `view` is laid out on: the nearest `PixelRoot` around it;
  /// nil for the window's own.
  @MainActor
  static func gridTopLeftInWindow(of view: NSView) -> NSPoint? {
    var up: NSView? = view
    while let v = up {
      if v is PixelRoot { return v.convert(NSPoint(x: 0, y: v.isFlipped ? 0 : v.bounds.height), to: nil) }
      up = v.superview
    }
    return nil
  }
}
