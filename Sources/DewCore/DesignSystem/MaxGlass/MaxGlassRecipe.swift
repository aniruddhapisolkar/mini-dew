import AppKit
import QuartzCore

/// What our glass asks WindowServer to draw, through the private Core Animation classes it uses (`CABackdropLayer`,
/// `CAFilter`; Dew already edits an NSVisualEffectView's backdrop filters, CommandSurfaces.swift).
///
/// Starting values come from Apple's `glassBackground` as SwiftUI sets it on macOS 27.0.1 (probe): blur radius 5
/// at half resolution; the face color matrix white 0.96 / black 0.4 / saturation 1.2 with a white 20 % fill in light
/// glass, white 1.125 / black 0.08 / saturation 1.3 and a luma cap of 0.35 in dark glass. They are hints for our own
/// chain, not its parameters: the fit against system glass (step edge, color patches) sets the numbers below.
enum MaxGlassRecipe {
  /// Whether this macOS has the private classes; without them every glass draws our flat color (`drawsFlat`), never
  /// Apple's glass. The lab's `unsupported` test switch forces it off, for the fallback's proof (the product reads no
  /// switch: `MaxGlass.tests` is empty there).
  static let isSupported: Bool = {
    let found = NSClassFromString("CABackdropLayer") != nil && filterClass != nil
      && (NSClassFromString("CABackdropLayer") as? NSObject.Type)?.instancesRespond(to: NSSelectorFromString("setWindowServerAware:")) == true
    let ok = found && !MaxGlass.tests.contains("unsupported")
    if !ok {
      MaxGlass.log(found ? "unsupported forced (test switch); this run draws our flat color"
                   : "CABackdropLayer/CAFilter missing; this run draws our flat color (unsupported)")
    }
    return ok
  }()

  /// Our flat color (`reducedFill`) in place of every glass: with Reduce Transparency on, or on a macOS without the
  /// private classes (`isSupported`). Never Apple's glass, never an empty window.
  static var drawsFlat: Bool { drawsFlat(reduceTransparency: MaxGlass.reducesTransparency, supported: isSupported) }
  static func drawsFlat(reduceTransparency: Bool, supported: Bool) -> Bool { reduceTransparency || !supported }

  // MARK: The fitted values

  /// One appearance's glass: a gaussian blur, a color matrix (each output channel = r, g, b weights + bias), then a
  /// curve per channel (`curves`: a cubic Bézier through 4 values at 0, ⅓, ⅔ and 1, decoded on the test Mac), in the
  /// gamma-encoded values Core Animation filters work in. Fitted against Apple's glass over a 136-color test pattern
  /// (look-fit runs 2 and 4, a test Mac, macOS 27.0): error after Dew's fill at most 3.4 (light) and
  /// 6.1 (dark, one saturated patch) of 255, mean 0.5 and 1.3. The wallpaper glass uses `MaxGlassColor`'s finer fit.
  struct Face: Sendable {
    /// The gaussian's sigma, in points (`gaussianBlur`'s `inputRadius` is in the layer's points, whatever its scale).
    var blurRadius: Double
    var matrix: [[Double]]
    var curves: [[Double]]
  }
  /// The face for a look (`MaxGlassKeyLook`): run 4's (a color rig, 15 Nov: fitted on Apple's glass over
  /// flat colors, one color behind the whole frame panel, key and non-key, `MaxGlassColor.Run4`), or the ones
  /// before it with `--dew-glass-test=oldcolor` (one face per appearance, the same key or not).
  static func face(dark: Bool, key: Bool, _ set: MaxGlassColor.Constants = MaxGlassColor.constants) -> Face {
    switch (set.maps, dark, key) {
    case (.run4Spatial, _, _): preconditionFailure("maps is never c3")
    case (.before, false, _): Before.lightFace
    case (.before, true, _): Before.darkFace
    case (.run4, false, true): Run4.lightKeyFace
    case (.run4, false, false): Run4.lightNonKeyFace
    case (.run4, true, true): Run4.darkKeyFace
    case (.run4, true, false): Run4.darkNonKeyFace
    case (.run4Exact, false, true): Run4Exact.lightKeyFace
    case (.run4Exact, false, false): Run4.lightNonKeyFace
    case (.run4Exact, true, true): Run4.darkKeyFace
    case (.run4Exact, true, false): Run4.darkNonKeyFace
    }
  }

  /// Run 4's first fit (`c1`), exact on flat colors: only the light key look differs from `Run4`'s.
  enum Run4Exact {
    static let lightKeyFace = Face(blurRadius: MaxGlassColor.lightBlur,
                             matrix: [[0.57008, -0.6323, -0.00337, 0.56677],
                                      [0.16039, 0.70855, -0.00471, 0.14017],
                                      [-0.08195, -0.49574, 0.4929, 0.72499]],
                             curves: [[0.00933, 0.36123, 0.64753, 0.95915],
                                      [0.001, 0.36698, 0.74522, 0.96052],
                                      [0.00002, 0.36564, 0.66244, 0.9675]])
    static let lightKeyAfter: [[Double]]? = [[1.4505, 0.6613, -0.08168, -0.3178],
                                           [-0.36727, 0.54589, -0.07633, 0.71084],
                                           [-0.13038, 0.7607, 2.07867, -1.00038]]
  }

  enum Run4 {
    static let lightKeyFace = Face(blurRadius: MaxGlassColor.lightBlur,
                             matrix: [[0.5559, -0.69979, 0.00125, 0.5322],
                                      [0.22547, 0.68951, -0.03843, 0.09768],
                                      [-0.18615, -0.49786, 0.54628, 0.72113]],
                             curves: [[0.00215, 0.46325, 0.49482, 0.93302],
                                      [0.03988, 0.3258, 0.74323, 0.96654],
                                      [0.01003, 0.421, 0.63552, 0.90176]])
    /// The light key look's frame-size lift, refitted as a full matrix in its stage. Held to `before`'s mean error and
    /// murk on run 1's patches (`MaxGlassColor.Run4`).
    static let lightKeyAfter: [[Double]]? = [[1.46014, 0.72249, -0.0193, -0.2498],
                                           [-0.39595, 0.50427, -0.02234, 0.69936],
                                           [0.08469, 0.80957, 2.05137, -0.99161]]
    static let lightNonKeyFace = Face(blurRadius: MaxGlassColor.lightBlur,
                             matrix: [[0.95274, -0.42525, -0.04188, 0.45898],
                                      [-0.11412, 0.59534, -0.03905, 0.49654],
                                      [-0.10626, -0.34548, 0.84618, 0.55273]],
                             curves: [[0.00149, 0.48744, 0.68872, 0.99638],
                                      [0.02903, 0.36636, 0.70316, 0.99913],
                                      [0.00782, 0.26715, 0.66151, 0.99991]])
    static let lightNonKeyAfter: [[Double]]? = nil
    /// Dark, key: the face from before run 4. Matrix and curves alone can't follow Apple's dark glass over flat colors
    /// better (30 of 255 at best, as before); a matrix after the curves would (9), but that is a stage more, every
    /// frame.
    static let darkKeyFace = Before.darkFace
    static let darkKeyAfter: [[Double]]? = nil
    static let darkNonKeyFace = Face(blurRadius: MaxGlassColor.darkBlur,
                             matrix: [[0.62947, -0.61419, -0.02177, 0.42277],
                                      [0.12318, 0.38359, 0.07891, 0.0821],
                                      [-0.13525, -0.47158, 0.61181, 0.40855]],
                             curves: [[0.06405, 0.09278, 0.63649, 0.97902],
                                      [0.00652, 0.74947, 0.78707, 0.40883],
                                      [0.09407, 0.11418, 0.5796, 0.99354]])
    /// In the stage that held the non-key saturation step.
    static let darkNonKeyAfter: [[Double]]? = [[1.14251, 0.777, -0.1372, -0.35177],
                                           [-0.33344, 0.79341, -0.17439, 0.12761],
                                           [-0.017, 0.73579, 1.51661, -0.48284]]
  }

  /// Before run 4: fitted against Apple's glass over a 136-color test pattern (look-fit runs 2 and 4, a
  /// test Mac, macOS 27.0): error after Dew's fill at most 3.4 (light) and 6.1 (dark, one saturated patch) of 255, mean
  /// 0.5 and 1.3.
  enum Before {
    static let lightFace = Face(blurRadius: MaxGlassColor.lightBlur,
                                matrix: [[0.7083, -0.29546, -0.03637, 0.5612],
                                        [-0.118, 0.56239, -0.04294, 0.5404],
                                        [-0.09397, -0.29148, 0.75687, 0.49343]],
                                curves: [[0.3011, 0.04512, 0.72309, 1],
                                        [0, 0.35136, 0.66719, 0.99011],
                                        [0.34937, 0, 0.94606, 1]])
    static let darkFace = Face(blurRadius: MaxGlassColor.darkBlur,
                               matrix: [[0.80068, -0.42865, -0.04032, 0.24434],
                                       [-0.08612, 0.45445, -0.02188, 0.22431],
                                       [-0.12461, -0.42291, 0.85843, 0.26498]],
                               curves: [[0.0843, 0.22779, 0.70802, 1],
                                       [0, 0.23351, 1, 0.23482],
                                       [0.09017, 0.17044, 0.7419, 1]])
    static let nonKeyDarkSaturationLive = 1.055
  }
  /// With Reduce Transparency, or where our glass can't draw (`drawsFlat`): no backdrop, this solid color in its place.
  static func reducedFill(dark: Bool) -> CGColor { dark ? CGColor(gray: 0.17, alpha: 1) : CGColor(gray: 0.93, alpha: 1) }

  /// With Increase Contrast (System Settings › Accessibility › Display), what our glass adds, as Apple's glass does by
  /// itself: a veil of Reduce Transparency's color over the glass, under the surface's own fill, so little of what's
  /// behind shows and text on the glass keeps its contrast; and a 1 pt edge in a contrasting color round it, over the
  /// fill (dark gray in light glass, light gray in dark). With Reduce Transparency too the glass is already that flat
  /// color: the edge alone. None without Increase Contrast. Applied by `MaxGlassModifier`, live (`MaxGlassDisplay`).
  struct Contrast: Equatable {
    /// Over the glass, under the fill; nil when the glass is flat already (Reduce Transparency).
    var veil: CGColor?
    var edgeWhite: CGFloat
    var edgeAlpha: CGFloat
    var edgeWidth: CGFloat = 1
  }
  /// How much of the veil's color covers the glass: under Dew's 65 % light / 85 % dark fill, 10 % / 4.5 % of the backdrop
  /// is left showing (35 % / 15 % without it).
  static let contrastVeilAlpha: CGFloat = 0.7

  static func contrast(increase: Bool, dark: Bool, reduceTransparency: Bool) -> Contrast? {
    guard increase else { return nil }
    return Contrast(veil: reduceTransparency ? nil : reducedFill(dark: dark).copy(alpha: contrastVeilAlpha),
                    edgeWhite: dark ? 1 : 0, edgeAlpha: dark ? 0.55 : 0.6)
  }

  /// A material's fill (`MaxGlassMaterial`) with Increase Contrast: the veil's share of what it let through filled too.
  static func contrastFill(_ fill: CGColor?) -> CGColor? {
    fill.map { $0.copy(alpha: $0.alpha + (1 - $0.alpha) * contrastVeilAlpha) ?? $0 }
  }

  // MARK: Layers

  /// A backdrop layer: WindowServer-aware (it sees what's behind the window) unless `windowServerAware` is false, when
  /// it samples only the window's own layers under it, in Dew's process.
  static let noBackdrop = MaxGlass.tests.contains("nobackdrop")

  static func makeBackdrop(windowServerAware: Bool = true) -> CALayer {
    guard isSupported, let type = NSClassFromString("CABackdropLayer") as? CALayer.Type else { return CALayer() }
    let layer = type.init()
    if noBackdrop { layer.setValue(false, forKey: "enabled") }
    layer.setValue(windowServerAware, forKey: "windowServerAware")
    layer.setValue(MaxGlass.scale, forKey: "scale")
    layer.setValue("DewMaxGlass.\(UUID().uuidString)", forKey: "groupName")
    return layer
  }

  static func setEnabled(_ backdrop: CALayer, _ enabled: Bool) {
    // Measuring switch `nobackdrop`: every one of our backdrops off (fills and tones kept), the matched control that says
    // what the backdrops themselves cost in a move (a filter-off control for attribution).
    let enabled = enabled && !noBackdrop
    guard isSupported, (backdrop.value(forKey: "enabled") as? Bool) != enabled else { return }
    backdrop.setValue(enabled, forKey: "enabled")
  }

  /// The color matrix after the curves, if any (one stage fewer without). Before run 4: the light frame-size lift in a
  /// key window, the dark saturation step in a window that isn't key. Run 4: the same stages, a full matrix in each (light key, dark non-key), none in the
  /// others.
  static func afterCurves(dark: Bool, key: Bool, _ set: MaxGlassColor.Constants = MaxGlassColor.constants) -> [[Double]]? {
    switch (set.maps, dark, key) {
    case (.run4Spatial, _, _): preconditionFailure("maps is never c3")
    case (.before, false, true): MaxGlassColor.liftMatrix(MaxGlassColor.Before.lightLift)
    case (.before, true, false): MaxGlassColor.saturationMatrix(Before.nonKeyDarkSaturationLive)
    case (.before, _, _): nil
    case (.run4, false, true): Run4.lightKeyAfter
    case (.run4, false, false): Run4.lightNonKeyAfter
    case (.run4, true, true): Run4.darkKeyAfter
    case (.run4, true, false): Run4.darkNonKeyAfter
    case (.run4Exact, false, true): Run4Exact.lightKeyAfter
    case (.run4Exact, false, false): Run4.lightNonKeyAfter
    case (.run4Exact, true, true): Run4.darkKeyAfter
    case (.run4Exact, true, false): Run4.darkNonKeyAfter
    }
  }

  /// Our filter chain on `backdrop` and the tone over it, for light or dark glass, in a key window or not. `tail`: the
  /// spatial trial's second backdrop (`MaxGlassSpatial.live`, `--dew-glass-test=spatial`, never by default), in
  /// `backdrop`'s group above it: with the switch on, `c3` and the key look, the core and the tail each take their own
  /// chain; otherwise it's hidden and `backdrop` draws the set's chain (`c3`: `c2`'s).
  static func apply(to backdrop: CALayer, tail: CALayer? = nil, tone: CALayer, dark: Bool, key: Bool = true,
                    reduceTransparency: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let spatial = isSupported && !reduceTransparency && MaxGlass.filter == .own ? MaxGlassSpatial.live(dark: dark, key: key) : nil
    if let tail {
      tail.isHidden = spatial == nil
      if let spatial {
        tail.setValue(spatial.tail.scale, forKey: "scale")
        tail.filters = chain(blurRadius: spatial.tail.blurRadius, matrix: spatial.tail.matrix, curves: spatial.tail.curves, after: nil)
        tail.opacity = spatial.tailOpacity
      } else {
        tail.filters = nil
      }
      if isSupported { backdrop.setValue(spatial?.core.scale ?? MaxGlass.scale, forKey: "scale") }
    }
    guard isSupported, !reduceTransparency else {
      backdrop.filters = nil
      tone.backgroundColor = reducedFill(dark: dark)
      return
    }
    if tail != nil, let spatial {
      backdrop.filters = chain(blurRadius: spatial.core.blurRadius, matrix: spatial.core.matrix, curves: spatial.core.curves, after: nil)
      tone.backgroundColor = nil
      return
    }
    let face = Self.face(dark: dark, key: key)
    #if DEW_MAX_GLASS_LAB   // APPLE-ARM
    if MaxGlass.filter == .apple, let glass = filter("glassBackground") {
      // Calibration arm: Apple's own filter on our layer, its inputs as SwiftUI sets them (scored only if it
      // matches the system's key for key and passes the picture gate).
      glass.setValue(5, forKey: "inputBlurRadius")
      glass.setValue(dark ? 1.125 : 0.96, forKey: "inputFaceColorMatrixWhite")
      glass.setValue(dark ? 0.08 : 0.4, forKey: "inputFaceColorMatrixBlack")
      glass.setValue(dark ? 1.3 : 1.2, forKey: "inputFaceColorMatrixSaturation")
      glass.setValue(dark ? 0.35 : 1, forKey: "inputFaceColorMatrixMaxLuma")
      backdrop.filters = [glass]
      tone.backgroundColor = nil
      return
    }
    #endif
    // The light lift (key) or the dark non-key saturation, after the curve.
    backdrop.filters = chain(blurRadius: face.blurRadius, matrix: face.matrix, curves: face.curves,
                             after: afterCurves(dark: dark, key: key))
    tone.backgroundColor = nil
  }

  /// Applies the glass filter chain to a single backdrop layer (used by cutout strip backdrops in `MaxGlassView`).
  static func applyBackdrop(_ backdrop: CALayer, dark: Bool, key: Bool = true, reduceTransparency: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard isSupported, !reduceTransparency else {
      backdrop.filters = nil
      return
    }
    let face = Self.face(dark: dark, key: key)
    #if DEW_MAX_GLASS_LAB   // APPLE-ARM
    if MaxGlass.filter == .apple, let glass = filter("glassBackground") {
      glass.setValue(5, forKey: "inputBlurRadius")
      glass.setValue(dark ? 1.125 : 0.96, forKey: "inputFaceColorMatrixWhite")
      glass.setValue(dark ? 0.08 : 0.4, forKey: "inputFaceColorMatrixBlack")
      glass.setValue(dark ? 1.3 : 1.2, forKey: "inputFaceColorMatrixSaturation")
      glass.setValue(dark ? 0.35 : 1, forKey: "inputFaceColorMatrixMaxLuma")
      backdrop.filters = [glass]
      return
    }
    #endif
    backdrop.filters = chain(blurRadius: face.blurRadius, matrix: face.matrix, curves: face.curves,
                             after: afterCurves(dark: dark, key: key))
  }

  /// A gaussian (edges normalized), a color matrix, a curve per channel, then a color matrix after it if any.
  private static func chain(blurRadius: Double, matrix: [[Double]], curves: [[Double]], after: [[Double]]?) -> [NSObject] {
    var filters: [NSObject] = []
    if let blur = filter("gaussianBlur") {
      blur.setValue(blurRadius, forKey: "inputRadius")
      blur.setValue(true, forKey: "inputNormalizeEdges")
      filters.append(blur)
    }
    if let stage = filter("colorMatrix") {
      stage.setValue(colorMatrix(matrix), forKey: "inputColorMatrix")
      filters.append(stage)
    }
    if let stage = filter("curves") {
      for (key, values) in zip(["inputRedValues", "inputGreenValues", "inputBlueValues"], curves) {
        stage.setValue(values.map { NSNumber(value: $0) }, forKey: key)
      }
      filters.append(stage)
    }
    if let after, let stage = filter("colorMatrix") {
      stage.setValue(colorMatrix(after), forKey: "inputColorMatrix")
      filters.append(stage)
    }
    return filters
  }

  // MARK: Private Core Animation

  private static var filterClass: NSObject.Type? { NSClassFromString("CAFilter") as? NSObject.Type }

  static func filter(_ type: String) -> NSObject? {
    filterClass?.perform(NSSelectorFromString("filterWithType:"), with: type)?.takeUnretainedValue() as? NSObject
  }

  /// A CAColorMatrix (4×5, row-major) from a 3×4 matrix (r, g, b weights and a bias per row); alpha passes through.
  private static func colorMatrix(_ matrix: [[Double]]) -> NSValue {
    var m: [Float] = []
    for row in matrix { m += [Float(row[0]), Float(row[1]), Float(row[2]), 0, Float(row[3])] }
    m += [0, 0, 0, 1, 0]
    return m.withUnsafeBytes { NSValue(bytes: $0.baseAddress!, objCType: "{CAColorMatrix=ffffffffffffffffffff}") }
  }
}

/// Whether a glass takes the key look or the non-key one (`MaxGlassColor`): key in the key window, and in the main
/// window while the app is active (a panel of its own being key keeps it); not key in any other window, or in every
/// window once the app is in the background. Apple's non-key look was measured with the app active and the glass's
/// window neither key nor main.
///
/// A child panel (a tooltip, a page's hover card, a folder peek) is judged by the window it belongs to, its top-level
/// owner: a tooltip panel is never key or main itself, yet Apple draws its glass active while its window is (measured
/// 2026-11-16: dark tooltip and hover card 32 against Apple's 41 with the non-key look). A main window is its
/// own owner, so its look is as before.
enum MaxGlassKeyLook {
  static func isKey(windowIsKey: Bool, windowIsMain: Bool, appActive: Bool) -> Bool {
    windowIsKey || (windowIsMain && appActive)
  }

  /// A glass's look in a window that may be a child panel: key if the panel itself is key (a peek takes the keyboard),
  /// else as its owner looks.
  static func isKey(windowIsKey: Bool, ownerIsKey: Bool, ownerIsMain: Bool, appActive: Bool) -> Bool {
    isKey(windowIsKey: windowIsKey || ownerIsKey, windowIsMain: ownerIsMain, appActive: appActive)
  }

  /// The top of a chain of parents (the window itself when it has none).
  @MainActor static func owner<W: AnyObject>(of window: W, parent: (W) -> W?) -> W {
    var top = window
    var seen = 0
    while let up = parent(top), up !== window, seen < 32 { top = up; seen += 1 }   // a cycle can't hang it
    return top
  }

  /// The window a glass in `window` follows: its top-level owner for a child panel, else the window itself.
  @MainActor static func owner(of window: NSWindow) -> NSWindow { owner(of: window) { $0.parent } }

  /// A window's look now (key for a glass not yet in a window).
  @MainActor static func of(_ window: NSWindow?) -> Bool {
    guard let window else { return true }
    let top = owner(of: window)
    return isKey(windowIsKey: window.isKeyWindow, ownerIsKey: top.isKeyWindow, ownerIsMain: top.isMainWindow,
                 appActive: NSApp.isActive)
  }

  /// What can change it, for a window (`object:` the window) and for the app (`object:` nil).
  static let windowNotifications: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                                         NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification]
  static let appNotifications: [Notification.Name] = [NSApplication.didBecomeActiveNotification,
                                                      NSApplication.didResignActiveNotification]
  /// Posted (`object:` the child) right after a panel is added to a parent (`NSWindow.addChildPanel`): its glass looks
  /// up the owner again at once, before the panel's first frame. Without it the owner came only with the occlusion
  /// change, which WindowServer sends later, so a new tooltip or a re-shown hover card started in the non-key look.
  static let ownerDidChange = Notification.Name("MaxGlassKeyLook.ownerDidChange")
  /// The owner is looked up again on these (`object:` the panel): the post above, and as a backstop a panel ordered in
  /// or out.
  static let orderNotifications: [Notification.Name] = [ownerDidChange, NSWindow.didChangeOcclusionStateNotification]
}

/// The 1 px line round Apple's small glass (compared 2026-11-16, Apple's Liquid Glass on a tooltip, a
/// page's hover card and a folder peek, light and dark, measured on the captures at 2×): one device pixel, on the first
/// pixel past our glass's edge, darker than the page in light (sides 184-191 over a 246-249 white page, 163-164 over a
/// 191-199 gray; top and bottom lighter, 204-232) and lighter than the backdrop over a dark one in dark (61 over 25, our
/// fill 37). Ours had none, so over a white page a tooltip's edge all but vanished (245 against 247 inside).
///
/// Ours (`MaxGlassRimOverlay`) is a one device pixel line (1 pt at 1×, 0.5 pt at 2×) on the glass's own edge pixel, over the fill (drawn once, no per-frame
/// work), black at 25 % in light (≈190 on our 253 fill; Apple's sides 184-191, top and bottom 204-211) and white at 14 % in
/// dark (≈70 on our 40 fill; Apple's 52-64 over a dark backdrop). It's uniform: Apple's is a touch lighter along the top
/// and bottom, where our emboss already draws the light inner line Apple's has there.
/// Only the small glass takes it (the tooltips' and hover card's `DewToolTipBackground`, the folder peek); the frame,
/// sidebar, mini-windows and the command panels don't (the same captures: those match Apple's without it).
enum MaxGlassRim {
  /// The stroke's width for a display scale: its inner half (the outer half is clipped off) is one device pixel, as
  /// Apple's at 2×; a fixed 0.5 pt was half a pixel on a 1× display, a soft line at about half strength.
  static func lineWidth(displayScale: CGFloat) -> CGFloat { 2 / max(1, displayScale) }
  static let lightAlpha: CGFloat = 0.25
  static let darkAlpha: CGFloat = 0.14

  /// The line's color: black in light glass, white in dark.
  static func color(dark: Bool) -> (white: CGFloat, alpha: CGFloat) { dark ? (1, darkAlpha) : (0, lightAlpha) }

  /// Drawn on our own glass: always in the product. In the lab, not on Apple's (`system`, or ⌃⌥⌘G's `apple`), which
  /// has its own, nor in the off arms, which have no glass (APPLE-ARM).
  static func drawn(mode: MaxGlass.Mode, backdrop: MaxGlass.Backdrop) -> Bool {
    #if DEW_MAX_GLASS_LAB
    mode == .own && backdrop != .apple
    #else
    true
    #endif
  }
}

public extension MaxGlass {
  /// A Core Animation gaussian blur named `name`, `radius` points (its `inputRadius`, in the layer's points), for a
  /// layer's `filters`, its radius animatable at `filters.<name>.inputRadius`. Nil without the private classes
  /// (`MaxGlassRecipe.isSupported`).
  static func blurFilter(named name: String, radius: CGFloat) -> NSObject? {
    guard MaxGlassRecipe.isSupported, let blur = MaxGlassRecipe.filter("gaussianBlur") else { return nil }
    blur.setValue(name, forKey: "name")
    blur.setValue(radius, forKey: "inputRadius")
    return blur
  }
}
