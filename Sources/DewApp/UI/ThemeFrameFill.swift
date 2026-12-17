import AppKit
import DewCore

/// What fills the window's frame (`ThemeFrameFill`): the palette's frame color, or the Custom theme's gradient (from
/// the top-left corner to halfway along the bottom, its stops evenly spaced), with the theme's grain over it at
/// `frameGrain`. `FrameBackground` has it inside the glass at `frameGlassFillOpacity` or as the solid frame, and the
/// floating sidebar's background clipped to the panel: two still sublayers of the layer that already carries the frame
/// color and that opacity (`apply(_:to:appearance:)`), following its bounds and clipped to its corners.
@MainActor
enum ThemeFrameFill {
  private static let gradientName = "dew.themeFrame.gradient"
  private static let grainName = "dew.themeFrame.grain"
  /// How far the grain's tiles reach: past any window (the host clips them).
  private static let grainReach = CGSize(width: 8192, height: 8192)

  /// Whether `layer`'s sublayers lay out top-down on screen: each geometry-flipped layer up its tree turns them over.
  /// The frame's fill views aren't flipped, so there they run bottom-up (measured: a gradient set from (0, 0) to (0.5,
  /// 1) drew upside down, and the grain's tiles started from the bottom edge, 44 px off the reference in the snapshot
  /// pairs).
  static func laysOutTopDown(_ layer: CALayer) -> Bool {
    var flips = 0
    var next: CALayer? = layer
    while let current = next {
      if current.isGeometryFlipped { flips += 1 }
      next = current.superlayer
    }
    return flips % 2 == 1
  }

  /// Fills `layer` (whose own background is the frame color) with the palette's gradient and grain, or takes them away
  /// when the theme has none. Safe to call on every layout: it changes only what changed.
  static func apply(_ palette: Palette, to layer: CALayer?, appearance: NSAppearance) {
    guard let layer else { return }
    let gradient = sublayer(of: layer, named: gradientName) { StillGradientLayer() }
    let grain = sublayer(of: layer, named: grainName) { StillLayer() }
    let topDown = laysOutTopDown(layer)
    if let stops = palette.frameGradient, !stops.isEmpty {
      gradient.isHidden = false
      // `LinearGradient(colors:startPoint: (0, 0), endPoint: (0.5, 1))` (top-leading to halfway along the bottom), the
      // stops evenly spaced; in a bottom-up layer the unit square's y runs the other way.
      let (start, end) = unitPoints(topDown: topDown)
      gradient.startPoint = start
      gradient.endPoint = swiftUIEndPoint(from: start, to: end, in: layer.bounds.size)
      let colors = stops.map { $0.cgColor(in: appearance) }
      gradient.colors = colors.count > 1 ? colors : colors + colors
    } else {
      gradient.isHidden = true
    }
    if palette.frameGrain > 0, let tile = ThemeGrain.tile {
      grain.isHidden = false
      // `Image(decorative: tile, scale: 2).resizable(resizingMode: .tile)`: 96 pt tiles from the top-left corner. The
      // tiles live in a box whose sublayers lay out top-down (turned over here when the host's run bottom-up), so they
      // start at the top whatever the host's height (the pattern itself stays upright: matched in the snapshot pairs).
      grain.isGeometryFlipped = !topDown
      let tiles: CALayer
      if let existing = grain.sublayers?.first {
        tiles = existing
      } else {
        tiles = StillLayer()
        grain.addSublayer(tiles)
        let image = NSImage(cgImage: tile, size: NSSize(width: CGFloat(tile.width) / 2, height: CGFloat(tile.height) / 2))
        tiles.backgroundColor = NSColor(patternImage: image).cgColor
      }
      tiles.frame = CGRect(origin: .zero, size: grainReach)
      grain.opacity = Float(palette.frameGrain)
    } else {
      grain.isHidden = true
    }
    // `clipShape`: the gradient and grain inside the layer's own corners.
    layer.masksToBounds = !gradient.isHidden || !grain.isHidden
    // `ThemeFrameFill().opacity(a)` fades the fill as one picture: the gradient covers the frame color under it, then the
    // whole is at the host's opacity (the glass's fill, the floating panel's, the focus glass fade), not each layer apart.
    layer.allowsGroupOpacity = true
  }

  /// Keeps the theme's sublayers on `layer`'s bounds, and the gradient's end point with them: SwiftUI's end point depends
  /// on the box's size (`swiftUIEndPoint`), so a frame laid out at a new size (a window resized, or the first layout after
  /// `apply` ran on a zero-size layer) needs it again. Call from the host's `layout`.
  static func fit(_ layer: CALayer) {
    for sub in layer.sublayers ?? [] where sub.name?.hasPrefix("dew.themeFrame.") == true {
      if sub.frame != layer.bounds { sub.frame = layer.bounds }
      guard sub.name == gradientName, !sub.isHidden, let gradient = sub as? CAGradientLayer else { continue }
      let (start, end) = unitPoints(topDown: gradient.startPoint.y == 0)
      let fitted = swiftUIEndPoint(from: start, to: end, in: layer.bounds.size)
      if gradient.endPoint != fitted { gradient.endPoint = fitted }
    }
  }

  /// `LinearGradient`'s unit points for the frame, top-leading to halfway along the bottom, in a layer whose sublayers run
  /// top-down or bottom-up.
  private static func unitPoints(topDown: Bool) -> (start: CGPoint, end: CGPoint) {
    (CGPoint(x: 0, y: topDown ? 0 : 1), CGPoint(x: 0.5, y: topDown ? 1 : 0))
  }

  /// The end point SwiftUI hands its `GradientLayer` (a `CAGradientLayer`) for a `LinearGradient` from `start` to `end`
  /// in a box of `size`: Core Animation lays a gradient out in the unit square, stretched to the box, while SwiftUI's lines
  /// of one color run square to the axis in points, so SwiftUI moves the end point to where Core Animation's stretched
  /// lines come out square (the diagonal's case: (1.2018, 0.4136) read for 1200 x 704). With the unit points
  /// as they are, the Custom theme's frame colors ran at Core Animation's 74° in a 1200 x 680 window, not at SwiftUI's
  /// 49°.
  static func swiftUIEndPoint(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGPoint {
    let dx = end.x - start.x, dy = end.y - start.y
    let w2 = size.width * size.width, h2 = size.height * size.height
    // The color's rise per unit of the box, square to the axis in points, then the unit end point that gives it.
    let n = dx * dx * w2 + dy * dy * h2
    guard n > 0 else { return end }
    let v = CGPoint(x: dx * w2 / n, y: dy * h2 / n)
    let m = v.x * v.x + v.y * v.y
    guard m > 0 else { return end }
    return CGPoint(x: start.x + v.x / m, y: start.y + v.y / m)
  }

  /// The named sublayer of `layer`, made (filling it, resizing with it) the first time.
  private static func sublayer<L: CALayer>(of layer: CALayer, named name: String, make: () -> L) -> L {
    if let existing = layer.sublayers?.first(where: { $0.name == name }) as? L {
      if existing.frame != layer.bounds { existing.frame = layer.bounds }
      return existing
    }
    let made = make()
    made.name = name
    made.frame = layer.bounds
    made.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    made.isHidden = true
    if name == gradientName {
      layer.insertSublayer(made, at: 0)
    } else if let gradient = layer.sublayers?.first(where: { $0.name == gradientName }) {
      layer.insertSublayer(made, above: gradient)
    } else {
      layer.insertSublayer(made, at: 0)
    }
    return made
  }
}

/// Film grain (`ThemeGrain`): a 192 px square (96 pt at 2×) of fine light and dark specks, each pixel white or black at
/// a low random alpha, from the same fixed seed, so it is the same picture every time.
enum ThemeGrain {
  nonisolated(unsafe) static let tile: CGImage? = {
    let side = 192
    var bytes = [UInt8](repeating: 0, count: side * side * 4)
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next() -> UInt64 {
      seed ^= seed << 13
      seed ^= seed >> 7
      seed ^= seed << 17
      return seed
    }
    for i in 0..<(side * side) {
      let r = next()
      let white = r & 1 == 0
      let alpha = UInt8((r >> 8) % 70)  // up to ~27 %
      // Premultiplied RGBA.
      let value: UInt8 = white ? alpha : 0
      bytes[i * 4] = value
      bytes[i * 4 + 1] = value
      bytes[i * 4 + 2] = value
      bytes[i * 4 + 3] = alpha
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                   decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }()
}
