import Accelerate
import AppKit
import DewCore
import QuartzCore

/// The emboss on favorite tiles and the selected pages' pills (Embossed.swift's `EmbossedEdges`, on Core Animation): a very
/// soft shadow outside the shape only (black 11.5 % light / 45 % dark, blur 1.5, 0.75 right and 1.25 down, cut out by
/// the shape), and a thin light inside the edge from the bottom-right corner up the right side and along the top to the
/// top-left corner (0.75 pt, white at 55 % light / 20 % dark at its peak, the same stops along the diagonal), 1.2 pt
/// around the top-right corner. Layers of their own, added under and over a pill.
///
/// Both are baked pictures (nothing costly at rest: no Core Image filter or mask). The shadow is blurred on the CPU
/// once per radius, appearance and scale into a slice just big enough for its corners and stretched between them
/// (`contentsCenter`, as `CardShadow` does), with the cut-out baked in; an axis too short for a slice gets the exact
/// size. The light's stops follow the size, so it's drawn per size (cached). `update` with what it showed last does
/// nothing, so a row laid out for its title alone sends no layer change.
@MainActor
final class Emboss {
  let shadow = StillLayer()
  let light = StillLayer()

  private struct Shown: Equatable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var dark: Bool
    var isOn: Bool
    var scale: CGFloat
    var circle: Bool
    var circular: Bool
    var peak: Double?
    var withShadow: Bool
  }

  private var shown: Shown?

  init() {
    for layer in [shadow, light] {
      layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "contentsCenter": NSNull(),
                       "contentsScale": NSNull(), "hidden": NSNull()]
    }
  }

  /// Lays it on `rect` (in the layers' superlayer coordinates, top-down), with `cornerRadius`, in `dark` or light.
  /// `scale`: the backing scale (nil: the scale of the view the layers are in). `circle`: the shadow of a circle (a
  /// square `rect`), as a continuous rounded rect at half its side is (the update card's restart button); the
  /// continuous path here caps the corners at a third of the side instead. `circular`: the shadow's shape with circular
  /// corners, for a round shape (the workspace title's bubble: `.embossed(cornerRadius: 15)` on a 30 pt circle; a pixel
  /// sweep, 20 Nov 2026). Both off by default. `peak`: the light's brightest white instead of the page rows'
  /// (`EmbossedEdges.peak`: Lazy Search's highlighted row takes full white in light). `withShadow` false: the light
  /// alone (Ask Dew's key, design rule X13).
  func update(rect: CGRect, cornerRadius: CGFloat, dark: Bool, isOn: Bool, scale: CGFloat? = nil, circle: Bool = false,
              circular: Bool = false, peak: Double? = nil, withShadow: Bool = true) {
    let on = isOn && rect.width > 0 && rect.height > 0
    let now = Shown(rect: rect, cornerRadius: cornerRadius, dark: dark, isOn: on, scale: scale ?? hostScale, circle: circle,
                    circular: circular, peak: peak, withShadow: withShadow)
    guard now != shown else { return }
    shown = now
    let shadowOn = on && withShadow
    if shadow.isHidden == shadowOn { shadow.isHidden = !shadowOn }
    if light.isHidden == on { light.isHidden = !on }
    guard on else { return }
    let scale = now.scale
    // The shadow.
    let reach = Self.reach
    if !shadowOn {
      // Left as it was, hidden.
    } else if let slice = Self.shadowSlice(for: rect.size, cornerRadius: cornerRadius, dark: dark, scale: scale, circle: circle,
                                    circular: circular) {
      if shadow.contents as AnyObject? !== slice.image { shadow.contents = slice.image }
      if shadow.contentsScale != scale { shadow.contentsScale = scale }
      if shadow.contentsCenter != slice.center { shadow.contentsCenter = slice.center }
      let width = slice.stretchesAcross ? rect.width + 2 * reach : CGFloat(slice.image.width) / scale
      let height = slice.stretchesDown ? rect.height + 2 * reach : CGFloat(slice.image.height) / scale
      shadow.frame = CGRect(x: rect.minX - reach, y: rect.minY - reach, width: width, height: height)
    } else {
      shadow.contents = nil
    }
    // The light.
    if let image = Self.lightImage(size: rect.size, cornerRadius: cornerRadius, dark: dark, scale: scale, peak: peak) {
      if light.contents as AnyObject? !== image { light.contents = image }
      if light.contentsScale != scale { light.contentsScale = scale }
      light.frame = CGRect(x: rect.minX, y: rect.minY, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
    } else {
      light.contents = nil
    }
  }

  /// The scale of the first view-backed layer above the emboss (AppKit keeps a view's layer at its window's scale).
  private var hostScale: CGFloat {
    var layer = shadow.superlayer ?? light.superlayer
    while let current = layer {
      if let view = current.delegate as? NSView { return view.window?.backingScaleFactor ?? current.contentsScale }
      layer = current.superlayer
    }
    return NSScreen.main?.backingScaleFactor ?? 2
  }

  // MARK: The baked pictures

  /// How far past the shape the shadow's picture reaches (its offset plus three blurs fit well inside).
  static let reach: CGFloat = 8
  private static let shadowBlur: CGFloat = 1.5
  private static let shadowOffset = CGSize(width: 0.75, height: 1.25)

  private struct ShadowKey: Hashable {
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat
    var dark: Bool
    var scale: CGFloat
    var circle = false
    var circular = false
  }

  struct ShadowSlice {
    var image: CGImage
    var center: CGRect
    var stretchesAcross: Bool
    var stretchesDown: Bool
  }

  private static var shadowImages: [ShadowKey: CGImage] = [:]

  /// From each edge of the shape, how far its corners change the shadow: the continuous corner (1.52866 × radius), the
  /// offset and three blurs. Past that, along the edge, every line of the shadow is the same.
  private static func cornerZone(_ cornerRadius: CGFloat) -> CGFloat {
    (1.52866483 * max(0, cornerRadius) + max(shadowOffset.width, shadowOffset.height) + 3 * shadowBlur).rounded(.up)
  }

  /// The shadow for a shape of `size`: a slice whose middle stretches along each axis long enough to have one.
  static func shadowSlice(for size: CGSize, cornerRadius: CGFloat, dark: Bool, scale: CGFloat, circle: Bool = false,
                          circular: Bool = false) -> ShadowSlice? {
    guard size.width > 0, size.height > 0, scale > 0 else { return nil }
    let zone = cornerZone(cornerRadius)
    let sliceSide = 2 * zone + 2
    // A circle is drawn whole (no straight edge to stretch).
    let across = !circle && size.width > sliceSide, down = !circle && size.height > sliceSide
    let key = ShadowKey(width: across ? sliceSide : size.width, height: down ? sliceSide : size.height,
                        cornerRadius: cornerRadius, dark: dark, scale: scale, circle: circle, circular: circular)
    let image: CGImage
    if let cached = shadowImages[key] {
      image = cached
    } else {
      guard let drawn = drawShadow(key) else { return nil }
      if shadowImages.count >= 64 { shadowImages.removeAll() }
      shadowImages[key] = drawn
      image = drawn
    }
    let w = CGFloat(image.width) / scale, h = CGFloat(image.height) / scale
    let cap = reach + zone
    let center = CGRect(x: across ? cap / w : 0, y: down ? cap / h : 0,
                        width: across ? max(0, 1 - 2 * cap / w) : 1, height: down ? max(0, 1 - 2 * cap / h) : 1)
    return ShadowSlice(image: image, center: center, stretchesAcross: across, stretchesDown: down)
  }

  /// The whole shadow for a shape of `size`, unsliced: `reach` past each edge, its top left `reach` up and left of the
  /// shape's. For a picture drawn off screen too (`render(in:)`, the theme cards' stills), where a stretched slice
  /// (`contentsCenter`) isn't sure to draw as on screen.
  static func shadowImage(size: CGSize, cornerRadius: CGFloat, dark: Bool, scale: CGFloat) -> CGImage? {
    guard size.width > 0, size.height > 0, scale > 0 else { return nil }
    let key = ShadowKey(width: size.width, height: size.height, cornerRadius: cornerRadius, dark: dark, scale: scale)
    if let cached = shadowImages[key] { return cached }
    guard let drawn = drawShadow(key) else { return nil }
    if shadowImages.count >= 64 { shadowImages.removeAll() }
    shadowImages[key] = drawn
    return drawn
  }

  /// The shape at the shadow's opacity, moved by its offset, blurred (a Gaussian with the blur as its sigma, Core Image's
  /// `CIGaussianBlur` on the shape layer before), times what's outside the shape (the even-odd mask before).
  private static func drawShadow(_ key: ShadowKey) -> CGImage? {
    let reach = Self.reach, scale = key.scale
    let pixelsW = Int(((key.width + 2 * reach) * scale).rounded(.up))
    let pixelsH = Int(((key.height + 2 * reach) * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0 else { return nil }
    let count = pixelsW * pixelsH
    let shape = CGRect(x: reach, y: reach, width: key.width, height: key.height)
    /// The coverage of `path` (top-down points) as 0…1 per pixel, row 0 at the top.
    func coverage(_ path: CGPath, alpha: CGFloat) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.translateBy(x: 0, y: CGFloat(pixelsH))
        context.scaleBy(x: scale, y: -scale)
        context.setAlpha(alpha)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return true
      }
      return drawn ? mask.map { Float($0) / 255 } : nil
    }
    // The offset (0.75, 1.25) on the blurred shape goes to whole device pixels: at 1x the shadow lies 1 pixel right and
    // 1 down (the reference capture's edges read 18/11/4/1 levels below the shape and right of it, a 1.5 sigma Gaussian
    // 1 pixel out; the exact 1.25 read 20/13/6/2). So the offset goes to the nearest pixel.
    let offset = shape.offsetBy(dx: (shadowOffset.width * scale).rounded() / scale, dy: (shadowOffset.height * scale).rounded() / scale)
    func outline(_ rect: CGRect) -> CGPath {
      key.circle ? CGPath(ellipseIn: rect, transform: nil)
        : key.circular ? Shapes.circular(rect, radius: key.cornerRadius) : Shapes.continuous(rect, radius: key.cornerRadius)
    }
    guard var plane = coverage(outline(offset), alpha: key.dark ? 0.45 : 0.115),
          let inside = coverage(outline(shape), alpha: 1) else { return nil }
    gaussianBlur(&plane, width: pixelsW, height: pixelsH, sigma: Float(shadowBlur * scale))
    // Premultiplied black: only the alpha byte carries anything.
    var rgba = [UInt8](repeating: 0, count: count * 4)
    for i in 0..<count { rgba[i * 4 + 3] = UInt8(max(0, min(255, (plane[i] * (1 - inside[i]) * 255).rounded()))) }
    return rgba.withUnsafeMutableBytes { bytes in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      return context.makeImage()
    }
  }

  /// A separable Gaussian of `sigma` pixels, 3 sigma each way; the plane's edges are clear, so extending them adds nothing.
  nonisolated static func gaussianBlur(_ plane: inout [Float], width: Int, height: Int, sigma: Float) {
    guard sigma > 0 else { return }
    let radius = Int((3 * sigma).rounded(.up))
    var kernel = (-radius...radius).map { x -> Float in exp(-Float(x * x) / (2 * sigma * sigma)) }
    let sum = kernel.reduce(0, +)
    kernel = kernel.map { $0 / sum }
    var scratch = [Float](repeating: 0, count: plane.count)
    let rowBytes = width * MemoryLayout<Float>.stride
    plane.withUnsafeMutableBytes { src in
      scratch.withUnsafeMutableBytes { dst in
        var a = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        var b = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        let n = UInt32(kernel.count)
        // Across, into the scratch plane; then down, back into the plane.
        vImageConvolve_PlanarF(&a, &b, nil, 0, 0, kernel, 1, n, 0, vImage_Flags(kvImageEdgeExtend))
        vImageConvolve_PlanarF(&b, &a, nil, 0, 0, kernel, n, 1, 0, vImage_Flags(kvImageEdgeExtend))
      }
    }
  }

  private struct LightKey: Hashable {
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat
    var dark: Bool
    var scale: CGFloat
    var peak: Double?
  }

  private static var lightImages: [LightKey: CGImage] = [:]

  /// The light for a shape of `size` (its stops follow the size): the 0.75 pt line from the bottom-right corner to the
  /// top-left one with the diagonal stops, and the 1.2 pt arc around the top-right corner with SwiftUI's
  /// `RadialGradient(startRadius: 4, endRadius: 12)` there; the gradient layers and stroke masks of before, drawn once.
  /// `peak`: another brightest white than the page rows' (`EmbossedEdges.peak`).
  /// `cached`: kept for the next ask of the same size (the page rows', the same few sizes again and again); off for a
  /// one-off size (a popover's body), which would only fill the cache.
  static func lightImage(size: CGSize, cornerRadius: CGFloat, dark: Bool, scale: CGFloat, peak: Double? = nil,
                         cached: Bool = true) -> CGImage? {
    guard size.width > 0, size.height > 0, scale > 0 else { return nil }
    let key = LightKey(width: size.width, height: size.height, cornerRadius: cornerRadius, dark: dark, scale: scale, peak: peak)
    if cached, let kept = lightImages[key] { return kept }
    let pixelsW = Int((size.width * scale).rounded(.up)), pixelsH = Int((size.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Top-down points, as the layers had them.
    context.translateBy(x: 0, y: CGFloat(pixelsH))
    context.scaleBy(x: scale, y: -scale)
    let bounds = CGRect(origin: .zero, size: size)
    let peak = peak ?? (dark ? 0.2 : 0.55)
    func white(_ opacity: Double) -> CGColor { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat(opacity)) }
    func clip(to path: CGPath, lineWidth: CGFloat) {
      context.addPath(path)
      context.setLineWidth(lineWidth)
      context.setLineCap(.round)
      context.replacePathWithStrokedPath()
      context.clip()
    }
    // The line, its stops along the top-left → bottom-right diagonal.
    let stops = lightStops(for: size, peak: peak)
    if let line = CGGradient(colorsSpace: space, colors: stops.map { white($0.opacity) } as CFArray,
                             locations: stops.map { $0.location }) {
      context.saveGState()
      clip(to: lightPath(in: bounds, radius: cornerRadius, inset: 0.375, cornerOnly: false), lineWidth: 0.75)
      context.drawLinearGradient(line, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
      context.restoreGState()
    }
    // The corner: full from the corner to 4 pt, clear at 12 pt.
    if let corner = CGGradient(colorsSpace: space, colors: [white(peak), white(peak), white(0)] as CFArray, locations: [0, 4.0 / 12, 1]) {
      context.saveGState()
      clip(to: lightPath(in: bounds, radius: cornerRadius, inset: 0.6, cornerOnly: true), lineWidth: 1.2)
      let center = CGPoint(x: size.width, y: 0)
      context.drawRadialGradient(corner, startCenter: center, startRadius: 0, endCenter: center, endRadius: 12, options: [])
      context.restoreGState()
    }
    guard let image = context.makeImage() else { return nil }
    guard cached else { return image }
    if lightImages.count >= 64 { lightImages.removeAll() }
    lightImages[key] = image
    return image
  }

  /// `EmbossedEdges.lightStops`: the light's stops along the top-left → bottom-right diagonal, placed from the size.
  static func lightStops(for size: CGSize, peak: Double) -> [(opacity: Double, location: CGFloat)] {
    let w = size.width, h = size.height, d = w * w + h * h
    func onTop(_ x: CGFloat) -> CGFloat { x * w / d }
    func onRight(_ y: CGFloat) -> CGFloat { (w * w + y * h) / d }
    let places: [CGFloat] = w > 9 && h > 2 ? [onTop(8.7), onRight(0.9), onRight(0.61 * h)] : [0.09, 0.75, 0.9]
    return [(0, 0), (peak * 0.85, places[0]), (peak, places[1]), (peak * 0.85, places[2]), (peak * 0.25, 1)]
  }

  /// `EmbossLightPath`: from the middle of the bottom-right corner's curve, up the right side, around the top-right
  /// corner, along the top, to the middle of the top-left corner's curve (top-down coordinates).
  static func lightPath(in rect: CGRect, radius: CGFloat, inset: CGFloat, cornerOnly: Bool) -> CGPath {
    let r = rect.insetBy(dx: inset, dy: inset)
    let cr = max(0, min(radius - inset, r.width / 2, r.height / 2))
    let p = CGMutablePath()
    let topRight = CGPoint(x: r.maxX - cr, y: r.minY + cr)
    func rad(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }
    if cornerOnly {
      p.addArc(center: topRight, radius: cr, startAngle: rad(10), endAngle: rad(-100), clockwise: true)
      return p
    }
    p.addArc(center: CGPoint(x: r.maxX - cr, y: r.maxY - cr), radius: cr, startAngle: rad(45), endAngle: 0, clockwise: true)
    p.addLine(to: CGPoint(x: r.maxX, y: r.minY + cr))
    p.addArc(center: topRight, radius: cr, startAngle: 0, endAngle: rad(-90), clockwise: true)
    p.addLine(to: CGPoint(x: r.minX + cr, y: r.minY))
    p.addArc(center: CGPoint(x: r.minX + cr, y: r.minY + cr), radius: cr, startAngle: rad(-90), endAngle: rad(-135), clockwise: true)
    return p
  }
}

/// The bottom of a key under a raised face (Rows/Embossed.swift's `KeyEdge`, on Core Animation): on Lazy Search's
/// highlighted row and the selected page rows, from the landing page's keys
/// (half their 3 pt depth). The key's side shows below the face, outside it only (slate 24 % in light, black 55 % in dark:
/// the shape moved `depth` down, cut out by the shape), and a line pressed in along the face's bottom (the foot: black,
/// `EmbossMetrics.keyFootOpacity`; the shape less the shape moved 2 pt up, inside it). In dark the foot is on the page rows
/// only (`darkFoot`); Lazy Search's face stays flat in dark. It goes under the emboss
/// (`Emboss`), which keeps the light along the top and the shadow: `side` sits over the emboss's shadow and under the
/// face, `foot` over the face and under the emboss's light.
///
/// Both are baked pictures, as the emboss's (no mask at rest), one per size, appearance and scale (cached);
/// `update` with what it showed last does nothing.
@MainActor
final class KeyEdge {
  let side = StillLayer()
  let foot = StillLayer()

  /// How far the side shows below the face (`KeyEdge.depth`, the landing page's is 3).
  static let depth: CGFloat = 1.5
  /// How tall the foot is, pressed in along the face's bottom.
  static let footHeight: CGFloat = 2
  /// How far past the shape the pictures reach: the side's depth and its edge's smoothing.
  private static let margin: CGFloat = 3

  private struct Shown: Equatable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var dark: Bool
    var isOn: Bool
    var scale: CGFloat
    var darkFoot: Bool
    var withSide: Bool
  }

  private var shown: Shown?

  init() {
    for layer in [side, foot] {
      layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "contentsScale": NSNull(), "hidden": NSNull()]
    }
  }

  /// Lays it on `rect` (in the layers' superlayer coordinates, top-down), with `cornerRadius`, in `dark` or light, while
  /// `isOn` (`KeyEdge.isOn`: off, nothing is drawn). `scale`: the backing scale. `darkFoot`: the foot in dark too
  /// (`KeyEdge.darkFoot`, the page rows). `withSide` false: the foot alone, no side under the face (Ask Dew's key,
  /// design rule X13).
  func update(rect: CGRect, cornerRadius: CGFloat, dark: Bool, isOn: Bool, scale: CGFloat, darkFoot: Bool = false,
              withSide: Bool = true) {
    let on = isOn && rect.width > 0 && rect.height > 0 && scale > 0
    let now = Shown(rect: rect, cornerRadius: cornerRadius, dark: dark, isOn: on, scale: scale, darkFoot: darkFoot, withSide: withSide)
    guard now != shown else { return }
    shown = now
    let footOn = on && (!dark || darkFoot)
    let sideOn = on && withSide
    if side.isHidden == sideOn { side.isHidden = !sideOn }
    if foot.isHidden == footOn { foot.isHidden = !footOn }
    guard on else { return }
    // Sized from the picture (whole pixels), as the emboss's light: a fractional width isn't stretched by part of a pixel.
    func frame(of image: CGImage) -> CGRect {
      CGRect(x: rect.minX - Self.margin, y: rect.minY - Self.margin, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
    }
    if !sideOn {
      // Left as it was, hidden.
    } else if let image = Self.image(.side, size: rect.size, cornerRadius: cornerRadius, dark: dark, scale: scale) {
      if side.contents as AnyObject? !== image { side.contents = image }
      if side.contentsScale != scale { side.contentsScale = scale }
      side.frame = frame(of: image)
    } else {
      side.contents = nil
    }
    guard footOn else { return }
    if let image = Self.image(.foot, size: rect.size, cornerRadius: cornerRadius, dark: dark, scale: scale) {
      if foot.contents as AnyObject? !== image { foot.contents = image }
      if foot.contentsScale != scale { foot.contentsScale = scale }
      foot.frame = frame(of: image)
    } else {
      foot.contents = nil
    }
  }

  private enum Part: Hashable { case side, foot }

  private struct Key: Hashable {
    var part: Part
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat
    var dark: Bool
    var scale: CGFloat
  }

  private static var images: [Key: CGImage] = [:]

  /// The side: the shape `depth` down times what's outside the shape (`maskedOutside { shape }`). The foot: the shape
  /// times what's outside the shape 2 pt up (`maskedOutside { shape.offset(y: -2) }`, then `clipShape(shape)`).
  /// `margin` past each edge. An offset goes to whole device pixels (as `Emboss`'s shadow): the side's depth goes to
  /// the nearest pixel.
  private static func image(_ part: Part, size: CGSize, cornerRadius: CGFloat, dark: Bool, scale: CGFloat) -> CGImage? {
    let key = Key(part: part, width: size.width, height: size.height, cornerRadius: cornerRadius, dark: dark, scale: scale)
    if let cached = images[key] { return cached }
    let m = margin
    let pixelsW = Int(((size.width + 2 * m) * scale).rounded(.up)), pixelsH = Int(((size.height + 2 * m) * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0 else { return nil }
    let count = pixelsW * pixelsH
    let shape = CGRect(x: m, y: m, width: size.width, height: size.height)
    func coverage(_ rect: CGRect) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.translateBy(x: 0, y: CGFloat(pixelsH))
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(Shapes.continuous(rect, radius: cornerRadius))
        context.fillPath()
        return true
      }
      return drawn ? mask.map { Float($0) / 255 } : nil
    }
    let filled: CGRect, cut: CGRect, color: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
    switch part {
    case .side:
      filled = shape.offsetBy(dx: 0, dy: (depth * scale).rounded() / scale)
      cut = shape
      color = dark ? (0, 0, 0, 0.55) : (30 / 255, 40 / 255, 70 / 255, 0.24)
    case .foot:
      filled = shape
      cut = shape.offsetBy(dx: 0, dy: -(footHeight * scale).rounded() / scale)
      color = (0, 0, 0, CGFloat(EmbossMetrics.keyFootOpacity(dark: dark)))
    }
    guard let inside = coverage(filled), let outside = coverage(cut) else { return nil }
    var rgba = [UInt8](repeating: 0, count: count * 4)
    for i in 0..<count {
      let alpha = color.a * CGFloat(inside[i] * (1 - outside[i]))
      guard alpha > 0 else { continue }
      // Premultiplied.
      rgba[i * 4] = UInt8((color.r * alpha * 255).rounded())
      rgba[i * 4 + 1] = UInt8((color.g * alpha * 255).rounded())
      rgba[i * 4 + 2] = UInt8((color.b * alpha * 255).rounded())
      rgba[i * 4 + 3] = UInt8((alpha * 255).rounded())
    }
    let image = rgba.withUnsafeMutableBytes { bytes -> CGImage? in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      return context.makeImage()
    }
    if let image {
      if images.count >= 64 { images.removeAll() }
      images[key] = image
    }
    return image
  }
}
