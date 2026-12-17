import AppKit
import ObjectiveC
import QuartzCore

/// A gradient fill drawn exactly as SwiftUI draws one (`GraphicsContext.fill(_:with: .linearGradient /
/// .radialGradient)`), byte for byte. SwiftUI renders through RenderBox
/// (`RBDrawingLayer`), whose gradient shader dithers each channel with a 32 × 32 noise tile anchored at the layer's own
/// origin, from colors SwiftUI resolves to linear and back. Core Graphics and `CAGradientLayer` can't make the same
/// bytes (no dither, or Core Animation's own one anchored to the window, from other values), so this draws with
/// RenderBox itself: an `RBLayer` (the class SwiftUI's drawing layer is built on) whose display list gets one `RBShape`
/// filled by one `RBFill` gradient, the calls SwiftUI makes for the fill, with the stop colors turned the way SwiftUI
/// turns them. Checked (19 Nov 2026) against SwiftUI's own drawing of every New Page look and a 9-stop Custom
/// one at four sizes: 0 of 19.1M pixels differ.
///
/// RenderBox is a private system framework (`/System/Library/PrivateFrameworks/RenderBox.framework`, loaded by every
/// SwiftUI app), reached only through the Objective-C runtime. `layer()` is nil when a class or method isn't there (a
/// later macOS): callers then keep their own drawing. Not main-actor bound: RenderBox may ask a layer for its display
/// list off the main thread.
enum SwiftUIGradient {
  /// A stop: where along the gradient (0...1) and its color's sRGB components as SwiftUI gets them (`Color(rgba:)`).
  struct Stop: Equatable, Sendable {
    var location: Double
    var r, g, b, a: Double
  }

  /// What one fill draws, in the layer's points (top-left origin, y down, as a `Canvas`).
  struct Fill: Equatable, Sendable {
    enum Shading: Equatable, Sendable {
      case axial(start: CGPoint, end: CGPoint)
      case radial(center: CGPoint, startRadius: CGFloat, endRadius: CGFloat)
    }

    /// Where the drawing's origin is in the layer: a `Canvas` whose view reaches past the layer (`ignoresSafeArea`, clipped
    /// to the layer) is drawn moved by this, which SwiftUI concatenates on its own before the drawing's transform. The
    /// dither stays anchored at the layer's origin.
    var origin: CGPoint = .zero
    /// The rect filled, in the drawing's own space (before `transform`).
    var rect: CGRect
    /// The drawing's transform (a `GraphicsContext`'s after its `translateBy` / `scaleBy`), on the rect and the shading.
    var transform: CGAffineTransform = .identity
    var shading: Shading
    var stops: [Stop]
  }

  /// A layer that draws `fill` (set with `set(_:on:)`), or nil when RenderBox can't be reached. Its `contentsScale`
  /// must follow the window's backing scale, as any layer's.
  static func layer() -> CALayer? {
    // Only the renderbox route ever reaches RenderBox (`DEW_RENDER`, RenderPath): under the default every caller
    // gets nil and draws its own public picture (the setup preview's New Page asked here unconditionally, so the
    // default build opened RenderBox and drew that backdrop with it).
    guard GradientPath.chosen == .renderbox, !publicPath, let cls = layerClass else { return nil }
    let layer = cls.init()
    layer.needsDisplayOnBoundsChange = true
    layer.isOpaque = false
    // As SwiftUI's drawing layer: its pictures pinned top-left (the same frame either way).
    layer.contentsGravity = .topLeft
    return layer
  }

  /// `DEW_GRADIENT_PUBLIC=1` (environment): the app draws its SwiftUI gradients with its public Core Graphics path
  /// instead of RenderBox (RenderBox is a private framework; this keeps the public path built and
  /// measured every wave). Read once at launch.
  static let publicPath = ProcessInfo.processInfo.environment["DEW_GRADIENT_PUBLIC"] == "1"

  /// Which path draws, from the chosen route (`DEW_RENDER`): `public (DEW_RENDER=public)`, `cg (…)`, or under
  /// the renderbox route `RenderBox` / `fallback (RenderBox unavailable)`. Only the renderbox route looks RenderBox up:
  /// naming the default must not open it (this line opened RenderBox at every launch and printed "RenderBox" for
  /// the public route).
  static var pathName: String {
    switch GradientPath.chosen {
    case .renderbox: return publicPath ? "public (DEW_GRADIENT_PUBLIC=1)" : layerClass != nil ? "RenderBox" : "fallback (RenderBox unavailable)"
    case .public: return "public (DEW_RENDER=public)"
    case .cg: return "cg (DEW_RENDER=cg)"
    }
  }

  /// Draws `fill` in `layer` (one made by `layer()`) from now on; nil draws nothing.
  static func set(_ fill: Fill?, on layer: CALayer) {
    let box = layer.value(forKey: fillKey) as? FillBox
    guard box?.fill != fill else { return }
    layer.setValue(fill.map(FillBox.init), forKey: fillKey)
    layer.setNeedsDisplay()
  }

  // MARK: Colors, as SwiftUI hands them to RenderBox

  /// One component on its way from SwiftUI's `Color` to RenderBox: `Color.Resolved` keeps it linear (its sRGB → linear,
  /// in Float), and SwiftUI hands a gradient's stops to RenderBox through `RBColorFromLinear`. Both measured bit for bit
  /// (19 Nov 2026): the first against `Color.Resolved(red:green:blue:).linearRed` over 2.1M Floats in
  /// -0.3...1.3, the second against `RBColorFromLinear` over 153M Floats in -1.5...2.5 (its constants read from
  /// RenderBox: threshold 0.0031308, slope 12.92, exponent 0.41667, then 1.055 × p − 0.055 fused).
  static func renderBoxComponent(_ value: Double) -> Float {
    encoded(linear(Float(value)))
  }

  /// SwiftUI's sRGB → linear (`Color.Resolved`).
  static func linear(_ v: Float) -> Float {
    let a = abs(v)
    let r: Float = a <= 0.04045 ? a * (1 / 12.92) : powf(a * (1 / 1.055) + (0.055 / 1.055), 2.4)
    return Float(signOf: v, magnitudeOf: r)
  }

  /// RenderBox's linear → sRGB (`RBColorFromLinear`).
  static func encoded(_ v: Float) -> Float {
    let a = abs(v)
    let r: Float = a <= 0.0031308 ? a * 12.92 : fmaf(powf(a, 0.41667), 1.055, -0.055)
    return Float(signOf: v, magnitudeOf: r)
  }

  // MARK: RenderBox

  private static let fillKey = "swiftUIGradientFill"

  private final class FillBox: NSObject {
    let fill: Fill
    init(_ fill: Fill) { self.fill = fill }
  }

  private typealias SetRect = @convention(c) (AnyObject, Selector, CGRect) -> Void
  private typealias Concat = @convention(c) (AnyObject, Selector, CGAffineTransform) -> Void
  private typealias Plain = @convention(c) (AnyObject, Selector) -> Void
  private typealias GetCTM = @convention(c) (AnyObject, Selector) -> CGAffineTransform
  private typealias Axial = @convention(c) (AnyObject, Selector, CGPoint, CGPoint, Int, UnsafeRawPointer, UnsafePointer<Double>, UInt32) -> Void
  private typealias Radial = @convention(c) (AnyObject, Selector, CGPoint, Double, Double, Int, UnsafeRawPointer, UnsafePointer<Double>, UInt32) -> Void
  private typealias DrawShape = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, Float, Int32) -> Void

  private enum Sel {
    static let setRect = NSSelectorFromString("setRect:")
    static let axial = NSSelectorFromString("setAxialGradientStartPoint:endPoint:stopCount:colors:locations:flags:")
    static let radial = NSSelectorFromString("setRadialGradientCenter:startRadius:endRadius:stopCount:colors:locations:flags:")
    static let save = NSSelectorFromString("save")
    static let restore = NSSelectorFromString("restore")
    static let concat = NSSelectorFromString("concat:")
    static let ctm = NSSelectorFromString("CTM")
    static let setCTM = NSSelectorFromString("setCTM:")
    static let drawShape = NSSelectorFromString("drawShape:fill:alpha:blendMode:")
    static let drawInDisplayList = NSSelectorFromString("drawInDisplayList:")
    static let setOpaque = NSSelectorFromString("setOpaque:")
  }

  /// RenderBox's classes, each checked for the methods used; nil when any is missing.
  private static let classes: (shape: NSObject.Type, fill: NSObject.Type, layer: AnyClass)? = {
    // The one way into RenderBox: marked, so the pixel suite can prove the default never comes here ("no RenderBox
    // by default"; macOS loads RenderBox into every AppKit process itself, so "loaded" proves nothing).
    RenderPath.markTouched("gradient")
    _ = dlopen("/System/Library/PrivateFrameworks/RenderBox.framework/RenderBox", RTLD_NOW)
    guard let shape = NSClassFromString("RBShape") as? NSObject.Type, let fill = NSClassFromString("RBFill") as? NSObject.Type,
          let list = NSClassFromString("RBDisplayList"), let layer = NSClassFromString("RBLayer"), layer is CALayer.Type,
          shape.instancesRespond(to: Sel.setRect), fill.instancesRespond(to: Sel.axial), fill.instancesRespond(to: Sel.radial),
          [Sel.save, Sel.restore, Sel.concat, Sel.ctm, Sel.setCTM, Sel.drawShape].allSatisfy({ class_getInstanceMethod(list, $0) != nil }),
          class_getInstanceMethod(layer, Sel.drawInDisplayList) != nil else { return nil }
    return (shape, fill, layer)
  }()

  /// An `RBLayer` subclass made once at run time, whose `drawInDisplayList:` draws the layer's fill.
  private static let layerClass: CALayer.Type? = {
    guard let classes else { return nil }
    let name = "SwiftUIGradientLayer"
    if let existing = NSClassFromString(name) as? CALayer.Type { return existing }
    guard let cls = objc_allocateClassPair(classes.layer, name, 0) else { return nil }
    let drawList: @convention(block) (CALayer, AnyObject) -> Void = { layer, list in
      guard let box = layer.value(forKey: fillKey) as? FillBox, let list = list as? NSObject else { return }
      draw(box.fill, in: list, shapeClass: classes.shape, fillClass: classes.fill)
    }
    guard class_addMethod(cls, Sel.drawInDisplayList, imp_implementationWithBlock(drawList), "v@:@") else { return nil }
    // Never opaque. RenderBox marks a layer opaque when its fill covers it; SwiftUI's drawing layer stays non-opaque.
    // Core Animation then composites the two differently into a wide-gamut display (a test Mac's P3 screen at 2x: 1-level
    // flips on 0.5 % of a Custom dark backdrop, with identical RenderBox output). sRGB screens never showed it.
    if let method = class_getInstanceMethod(CALayer.self, Sel.setOpaque) {
      typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
      let setOpaque = unsafeBitCast(method_getImplementation(method), to: SetBool.self)
      let never: @convention(block) (CALayer, Bool) -> Void = { layer, _ in setOpaque(layer, Sel.setOpaque, false) }
      class_addMethod(cls, Sel.setOpaque, imp_implementationWithBlock(never), method_getTypeEncoding(method))
    }
    objc_registerClassPair(cls)
    return cls as? CALayer.Type
  }()

  /// The fill as SwiftUI records it: the drawing's transform on the display list (saved and restored around it), the
  /// rect as a plain rect shape, the gradient in the drawing's space with flags 0, drawn at full alpha in normal blending.
  /// Seen by hooking RenderBox under a Canvas, then checked byte for byte: putting the transform on the shape
  /// and the fill instead leaves 1-level differences on 14-58 pixels of a radial fill.
  private static func draw(_ fill: Fill, in list: NSObject, shapeClass: NSObject.Type, fillClass: NSObject.Type) {
    guard fill.stops.count >= 2 else { return }
    var colors: [Float] = []
    colors.reserveCapacity(fill.stops.count * 4)
    for stop in fill.stops {
      colors += [renderBoxComponent(stop.r), renderBoxComponent(stop.g), renderBoxComponent(stop.b), Float(stop.a)]
    }
    let locations = fill.stops.map(\.location)
    let shape = shapeClass.init()
    unsafeBitCast(shape.method(for: Sel.setRect), to: SetRect.self)(shape, Sel.setRect, fill.rect)
    let rbFill = fillClass.init()
    colors.withUnsafeBytes { colorBytes in
      locations.withUnsafeBufferPointer { locationBuffer in
        guard let colorBase = colorBytes.baseAddress, let locationBase = locationBuffer.baseAddress else { return }
        switch fill.shading {
        case let .axial(start, end):
          unsafeBitCast(rbFill.method(for: Sel.axial), to: Axial.self)(
            rbFill, Sel.axial, start, end, fill.stops.count, colorBase, locationBase, 0)
        case let .radial(center, startRadius, endRadius):
          unsafeBitCast(rbFill.method(for: Sel.radial), to: Radial.self)(
            rbFill, Sel.radial, center, Double(startRadius), Double(endRadius), fill.stops.count, colorBase, locationBase, 0)
        }
      }
    }
    unsafeBitCast(list.method(for: Sel.save), to: Plain.self)(list, Sel.save)
    // SwiftUI's sequence (logged at 2x): the list starts at identity and gets ONE pixel-space matrix, the drawing's
    // origin and the device scale together ((2, 0, 0, 2, 0, -18) for a 9 pt reach at 2x). The RBLayer's list starts at
    // the device scale instead; the same final matrix built in two steps left 1-2 level dither flips on a Custom dark
    // ramp at 2x (0 at 1x). So: take the starting CTM, reset to identity, concat the product once.
    let device = unsafeBitCast(list.method(for: Sel.ctm), to: GetCTM.self)(list, Sel.ctm)
    let start = CGAffineTransform(translationX: fill.origin.x, y: fill.origin.y).concatenating(device)
    unsafeBitCast(list.method(for: Sel.setCTM), to: Concat.self)(list, Sel.setCTM, .identity)
    unsafeBitCast(list.method(for: Sel.concat), to: Concat.self)(list, Sel.concat, start)
    if fill.transform != .identity {
      unsafeBitCast(list.method(for: Sel.concat), to: Concat.self)(list, Sel.concat, fill.transform)
    }
    unsafeBitCast(list.method(for: Sel.drawShape), to: DrawShape.self)(list, Sel.drawShape, shape, rbFill, 1, 0)
    unsafeBitCast(list.method(for: Sel.restore), to: Plain.self)(list, Sel.restore)
  }
}
