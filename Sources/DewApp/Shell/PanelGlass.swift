import AppKit
import DewCore

/// A panel's glass: Apple's Liquid Glass in the panel's continuous corners, the theme's frame color inside it at the
/// appearance's glass fill (incognito's 94 %), and the rim: a 0.75 pt dark line on the edge (black 14 % light / 30 %
/// dark) and a 1 pt light line just inside it, white fading down (90 / 45 / 20 / 35 % light, 32 % at the peak dark).
/// The same on every macOS: our glass (`GlassView`) draws on macOS 15 too. No noise texture, and its rims are layers:
/// nothing of the glass is in VoiceOver's tree.
@MainActor
final class PanelGlass: NSView {
  /// Fading out on its close (`RootView.fadeOutSidePanel`): still drawn, but the pointer goes through it and
  /// VoiceOver doesn't find it. Keys are left alone: the chat's field keeps the keyboard until the fade ends on
  /// purpose.
  var leaving = false
  override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }
  override func accessibilityChildren() -> [Any]? { leaving ? [] : super.accessibilityChildren() }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { leaving ? nil : super.accessibilityHitTest(point) }

  private let app: AppState
  var cornerRadius: CGFloat = 14 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  var rimInset: CGFloat = 0 { didSet { if rimInset != oldValue { needsLayout = true } } }
  /// The color inside the glass instead of the theme's frame color (the sign-in card's: the static background).
  var fillColor: NSColor? { didSet { if fillColor != oldValue { needsLayout = true } } }
  /// Without the rim (`PageFrost`: the frame's glass over a stuck page, a plain rectangle).
  var showsRim = true { didSet { if showsRim != oldValue { needsLayout = true } } }
  /// For max glass: this panel is the window, right on the desktop (the sign-in and setup cards), so over the desktop
  /// picture it's clear (`MaxGlassSurfaceView.overDesktop`).
  var maxGlassOverDesktop = false {
    didSet { glass.overDesktop = maxGlassOverDesktop }
  }
  private let fill = GlassFillView()
  /// The view the glass's fill is: what's drawn over it blends with the fill.
  var contentView: NSView { fill }
  private let glass = GlassView()
  /// `panelOverlay`'s clip (`smoothCornerRadius(_, insetBy: 1)`) round the glass while `rimInset` is set: the glass and
  /// what's on it end on the rim's edge. Without it the glass painted the panel's outer point too, where only the
  /// outline over what's behind belongs (Shelves, the workspace overview: light 211 against the reference capture's 153
  /// on the edge's pixel). Callers that clip themselves (Settings, Lazy Search) clip the same rect.
  private let glassClip = NSView()
  private let darkRim = StillShapeLayer()
  private let lightRim = StillGradientLayer()
  private let lightRimMask = StillShapeLayer()
  private var observation: StateObservation?
  /// The palette's background and incognito, read in its observation: `layout()` reads only these.
  private var background: NSColor
  private var incognito: Bool

  /// A color equal across appearances (a dynamic one) resolves again in the new one: its setter compares first.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  init(app: AppState) {
    self.app = app
    background = app.palette.background
    incognito = app.palette.incognito
    super.init(frame: .zero)
    wantsLayer = true
    fill.wantsLayer = true
    glass.contentView = fill
    glassClip.wantsLayer = true
    glassClip.layer?.cornerCurve = .continuous
    addSubview(glassClip)
    glassClip.addSubview(glass)
    for layer in [darkRim, lightRim, lightRimMask] as [CALayer] {
      layer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "colors": NSNull(), "strokeColor": NSNull()]
    }
    // Both lines are filled bands (`Self.rimBands`), so each edge's can land where it was measured to.
    darkRim.strokeColor = nil
    darkRim.fillRule = .evenOdd
    lightRimMask.strokeColor = nil
    lightRimMask.fillRule = .evenOdd
    lightRimMask.fillColor = NSColor.black.cgColor
    lightRim.mask = lightRimMask
    lightRim.startPoint = CGPoint(x: 0.5, y: 0)
    lightRim.endPoint = CGPoint(x: 0.5, y: 1)
    lightRim.locations = [0, 0.25, 0.7, 1]
    // Over the glass: it's a subview, and a layer added by hand to this view's own layer is drawn under its subviews'
    // layers, so the rim sat under the glass and never showed (in a capture: the confirmation card has
    // its 1 pt lighter line, +11 in dark, and a dark one at its edge; here it had neither, nor had ⌘K's). As the
    // toast's icon (`Toasts.Card`). It's over what's in `contentView` too: only on the panel's outer 3 pt.
    darkRim.zPosition = 1
    lightRim.zPosition = 1
    layer?.addSublayer(darkRim)
    layer?.addSublayer(lightRim)
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      r.add(self?.app.palette.background)
      r.add(self?.app.palette.incognito)
      return r
    }, changed: { [weak self] _ in
      guard let self else { return }
      self.background = self.app.palette.background
      self.incognito = self.app.palette.incognito
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// How far in from the rim's edge (`rimInset` in from the bounds) each line's sides lie, in points, per edge.
  struct RimInsets: Equatable {
    var top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat
    static let zero = RimInsets(all: 0)
    init(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) {
      self.top = top
      self.left = left
      self.bottom = bottom
      self.right = right
    }
    init(all: CGFloat) { self.init(top: all, left: all, bottom: all, right: all) }
    func inset(_ rect: CGRect) -> CGRect {
      CGRect(x: rect.minX + left, y: rect.minY + top, width: max(0, rect.width - left - right),
             height: max(0, rect.height - top - bottom))
    }
    var mean: CGFloat { (top + left + bottom + right) / 4 }
  }

  /// The rim's two lines (0.75 pt dark on the edge, 1 pt light 0.75 pt in) where the reference rim lands on screen,
  /// edge by edge. At 2x the reference doesn't cover the half device pixels the strokes reach into the same way on
  /// every side (Lazy Search's panel on one test Mac against the reference on another, macOS 27, IC off
  /// and on, light and dark): its dark line covers 0.75 pt at the top and on the right and 0.5 pt (one device pixel) on
  /// the left and at the bottom; its light line starts 1 pt in at the top and left, 0.75 pt on the right and at the
  /// bottom, and ends 1.75 pt in everywhere. So the edge's inner device pixel shows the glass on the left (251 light,
  /// 34 dark), half the dark line alone at the top (232 / 27) and half of each on the right, as plain strokes drew
  /// everywhere before (236 / 40 on the left). Checked on a test Mac at 2x: left, right and bottom within 1
  /// level of the reference in all four states. At 1x (Settings on a test Mac, under `panelOverlay`'s 1 pt clip)
  /// the light line starts on the next whole pixel, 1 pt in, on every side: the edge's pixel is 0.75 of
  /// the dark line alone (light 222 / 224 / 225 on the left, top and right, where 0.25 of light over it read 225 / 231
  /// / 228), and the light line's 0.75 lands on the pixel inside. Other scales keep the strokes' own geometry (nothing
  /// measured there): dark 0 to 0.75, light 0.75 to 1.75 on every side.
  static func rimBands(scale: CGFloat) -> (darkInner: RimInsets, lightOuter: RimInsets, lightInner: RimInsets) {
    if scale == 1 { return (RimInsets(all: 0.75), RimInsets(all: 1), RimInsets(all: 1.75)) }
    guard scale == 2 else { return (RimInsets(all: 0.75), RimInsets(all: 0.75), RimInsets(all: 1.75)) }
    return (RimInsets(top: 0.75, left: 0.5, bottom: 0.5, right: 0.75),
            RimInsets(top: 1, left: 1, bottom: 0.75, right: 0.75),
            RimInsets(all: 1.75))
  }

  /// The band between `outer` inset by `from` and by `to` (even-odd), in continuous corners `radius` less each inset.
  static func band(_ outer: CGRect, from: RimInsets, to: RimInsets, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    path.addPath(Shapes.continuous(from.inset(outer), radius: max(0, radius - from.mean)))
    path.addPath(Shapes.continuous(to.inset(outer), radius: max(0, radius - to.mean)))
    return path
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    // A panel narrower or shorter than its rim (laid out at zero before it's sized) insets to the null rect, whose
    // infinite origin AppKit lays the clip at (2^44, 2^44): an empty clip at its corner instead.
    let clip = bounds.insetBy(dx: rimInset, dy: rimInset)
    glassClip.frame = clip.isNull ? CGRect(x: rimInset, y: rimInset, width: 0, height: 0) : clip
    glassClip.layer?.cornerRadius = rimInset > 0 ? max(0, cornerRadius - rimInset) : 0
    glassClip.layer?.masksToBounds = rimInset > 0
    glass.frame = CGRect(x: -rimInset, y: -rimInset, width: bounds.width, height: bounds.height)
    glass.cornerRadius = cornerRadius
    // Our glass's Increase Contrast edge on the edge the clip leaves.
    glass.edgeInset = rimInset
    fill.frame = glass.bounds
    fill.layer?.cornerRadius = cornerRadius
    fill.layer?.cornerCurve = .continuous
    let opacity = incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)
    // The opacity in the color (`shape.fill(fill.opacity(a))`), not on the view: a view faded by `alphaValue`
    // rounds its premultiplied channels the other way at a half (1 level off).
    fill.layer?.backgroundColor = (fillColor ?? background).opacity(opacity).cgColor(in: appearance)
    fill.alphaValue = 1
    darkRim.isHidden = !showsRim
    lightRim.isHidden = !showsRim
    // The lines inside the shape, each edge's where the reference lands on screen (`Self.rimBands`).
    let outer = bounds.insetBy(dx: rimInset, dy: rimInset)
    let radius = max(0, cornerRadius - rimInset)
    let bands = Self.rimBands(scale: window?.backingScaleFactor ?? 2)
    // Narrower or shorter than its rim, as before it's sized: `outer` is the null rect, whose paths aren't finite, so no
    // rim until it has room (the bands clamp at zero once `outer` is a real rect).
    guard !outer.isNull else {
      darkRim.path = nil
      lightRimMask.path = nil
      return
    }
    darkRim.frame = bounds
    darkRim.path = Self.band(outer, from: .zero, to: bands.darkInner, radius: radius)
    darkRim.fillColor = NSColor.black.withAlphaComponent(dark ? 0.3 : 0.14).cgColor
    lightRim.frame = bounds
    lightRimMask.frame = bounds
    lightRimMask.path = Self.band(outer, from: bands.lightOuter, to: bands.lightInner, radius: radius)
    let peak = dark ? 0.32 : 0.9
    lightRim.colors = [peak, peak * 0.45, peak * 0.2, peak * 0.35].map { NSColor.white.withAlphaComponent($0).cgColor }
  }
}

/// A Liquid Glass content view (an `NSGlassEffectView`'s `contentView`, and what's in it) that changes with the theme
/// at once. On an appearance change the glass view crossfades its content for 0.6 s: a `CATransition` on the content
/// view's layer under "transition" (a layer probe in dew-agent-hindsight's "taken at once": 22 of 45 points changed 0.5 s
/// after a theme switch).
///
/// The glass doesn't add it through `-[CALayer addAnimation:forKey:]` (in three runs an override there never fired, a
/// swizzle of CALayer's never saw it, yet the layer had the transition each of 28 times), so refusing it in `add` did
/// nothing. It is on the layer by the time this view hears of the appearance
/// change (the glass view hears first, as its parent): it's taken off there, in the same turn, so Core Animation never
/// commits it. Once more on the next turn, for one added later in that turn. Explicit fades under the app's own keys
/// (`dew.*`) still run: only "transition" goes.
class GlassFillView: NSView {
  override func makeBackingLayer() -> CALayer { GlassFillLayer() }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    dropCrossfade()
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { self?.dropCrossfade() }
    }
  }

  private func dropCrossfade() {
    guard let layer, layer.animation(forKey: kCATransition) is CATransition else { return }
    layer.removeAnimation(forKey: kCATransition)
  }
}

/// `GlassFillView`'s layer: no "transition" action (the implicit crossfade's key) and a `CATransition` under it refused
/// when it does come through `add`, whoever asks; the view takes off one that reaches the layer another way.
final class GlassFillLayer: CALayer {
  override func add(_ anim: CAAnimation, forKey key: String?) {
    if key == kCATransition, anim is CATransition { return }
    super.add(anim, forKey: key)
  }

  override func action(forKey event: String) -> (any CAAction)? {
    if event == kCATransition { return NSNull() }
    return super.action(forKey: event)
  }
}
