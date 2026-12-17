import AppKit

/// A switch's track fills in its tint's own color when that is past sRGB. AppKit's switch (macOS 26 and 27) reads the
/// tint's `CGColor` and fills its track layers with it clipped to sRGB: mandarin, Display P3 (247, 92, 0), drew as
/// (236, 90, 41) and duller, beside setup's switch and every other mandarin fill (seen on macOS 27.2: every form of
/// the color, P3, extended sRGB or dynamic, came out `[1, 0.298, 0]`; a slider or segmented control kept
/// `[1.049, 0.298, -0.178]`). The fills are plain layers of the switch's hosting view; this watches them and puts the
/// tint back on each one whose color is the clipped tint, at that fill's alpha. Nothing else changes: the switch's own
/// shading, knob, motion and every gray stay AppKit's. A tint inside sRGB (grays, the system's colors), or none, is
/// left alone. If AppKit draws the track some other way, nothing matches and the switch keeps AppKit's color.
///
/// AppKit sets a fill's color on every frame of a flip, a few hundred times a flip, so a change costs a compare and
/// little more: the tint is resolved and clipped once per tint and appearance, a change looks only at its own fill, the
/// clipped tint's components are kept per color space the fills come in, and the P3 color per alpha, so a frame
/// compares numbers and allocates nothing of ours. Each fill is observed with a plain `observeValue` override, which
/// costs Foundation less per change than a block observation. All the fills are looked at only when they come and go,
/// the tint changes or the appearance does.
@MainActor
public final class SwitchTrackP3: NSObject {
  private static var key: UInt8 = 0
  #if DEBUG
  /// Tint resolves so far, for tests: one per tint and appearance, none per fill change.
  static var resolves = 0
  #endif

  private weak var toggle: NSView?
  private var tint: NSColor?
  private weak var root: CALayer?
  private var rootObservation: NSKeyValueObservation?
  private var appearanceObservation: NSKeyValueObservation?
  /// One per fill on the track, each holding its fill until the fill leaves.
  private var fills: [FillObserver] = []
  /// The tint as the toggle's appearance draws it; nil until a fill needs it, and again when the tint or appearance
  /// changes.
  private var resolved: Resolved?
  /// In our own set: it reports a change too.
  private var busy = false

  private struct Resolved {
    /// The tint in extended sRGB, opaque: what a clipped fill gets back, at its alpha.
    let wanted: CGColor
    /// The tint clipped to sRGB, as AppKit fills the track with it.
    let clipped: CGColor
    /// `clipped`'s red, green and blue in each color space a fill has come in, found by identity: a few at most.
    var rgb: [(space: CGColorSpace, r: CGFloat, g: CGFloat, b: CGFloat)] = []
    /// `wanted` at the alphas fills have held it (a full fill and its 75 % twin): AppKit sets the same ones each frame.
    var atAlpha: [(alpha: CGFloat, color: CGColor)] = []
  }

  /// Observes one fill's color for its follower, and stops when it goes.
  private final class FillObserver: NSObject, @unchecked Sendable {
    nonisolated(unsafe) static var context: UInt8 = 0
    let fill: CALayer
    weak var follower: SwitchTrackP3?

    init(_ fill: CALayer, for follower: SwitchTrackP3) {
      self.fill = fill
      self.follower = follower
      super.init()
      fill.addObserver(self, forKeyPath: "backgroundColor", options: [], context: &Self.context)
    }

    deinit { fill.removeObserver(self, forKeyPath: "backgroundColor", context: &Self.context) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
      guard context == &Self.context else {
        super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        return
      }
      // AppKit sets fills on the main thread, every frame of a flip: this one fill, at once.
      if Thread.isMainThread {
        MainActor.assumeIsolated { follower?.retint(fill) }
      } else {
        DispatchQueue.main.async { [weak self] in self?.follower?.watchFills() }
      }
    }
  }

  private init(_ toggle: NSView) { self.toggle = toggle }

  /// Watches `toggle`'s track for `tint` (or stops, for a tint inside sRGB or none). The track is its first subview's
  /// layer, AppKit's hosting view.
  public static func follow(_ toggle: NSView, tint: NSColor?) {
    let existing = objc_getAssociatedObject(toggle, &key) as? SwitchTrackP3
    guard let tint, TintBitmap.isPastSRGB(tint, in: toggle.effectiveAppearance) else {
      existing?.stop()
      return
    }
    let follower = existing ?? SwitchTrackP3(toggle)
    if existing == nil { objc_setAssociatedObject(toggle, &key, follower, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    if follower.tint != tint { follower.resolved = nil }
    follower.tint = tint
    follower.watch()
  }

  private func stop() {
    tint = nil
    resolved = nil
    rootObservation = nil
    appearanceObservation = nil
    fills = []
    root = nil
  }

  /// Observes the hosting view's layer (fills come and go with the switch's state and key look), each fill on it, and
  /// the switch's appearance.
  private func watch() {
    guard let toggle else { return }
    // A switch makes its hosting view at its first layout, after its tint is usually set (as it's built, before it has a
    // window); a layout now makes it, with the layer it keeps once it's in a window.
    if toggle.subviews.first?.layer == nil { toggle.layoutSubtreeIfNeeded() }
    guard let layer = toggle.subviews.first?.layer else { return }
    if appearanceObservation == nil {
      appearanceObservation = toggle.observe(\.effectiveAppearance) { [weak self] _, _ in
        SwitchTrackP3.onMain { self?.appearanceChanged() }
      }
    }
    if layer !== root {
      root = layer
      rootObservation = layer.observe(\.sublayers) { [weak self] _, _ in SwitchTrackP3.onMain { self?.watchFills() } }
    }
    watchFills()
  }

  private func appearanceChanged() {
    resolved = nil
    watchFills()
  }

  /// Every fill: observed, and retinted if it holds the clipped tint.
  fileprivate func watchFills() {
    guard let root, !busy else { return }
    let layers = root.sublayers ?? []
    // A handful each: kept by identity, a fill that left stops being observed.
    fills.removeAll { observer in !layers.contains { $0 === observer.fill } }
    for fill in layers {
      if !fills.contains(where: { $0.fill === fill }) { fills.append(FillObserver(fill, for: self)) }
      retint(fill)
    }
  }

  /// `fill` in the tint, at its alpha, when it holds the tint clipped to sRGB.
  fileprivate func retint(_ fill: CALayer) {
    guard !busy, let current = fill.backgroundColor, holdsClipped(current) else { return }
    guard let replacement = wanted(at: current.alpha) else { return }
    busy = true
    defer { busy = false }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.backgroundColor = replacement
    CATransaction.commit()
  }

  /// Whether `color` is the clipped tint, alpha aside, within a level a channel: numbers compared in `color`'s own
  /// space, converted to only the first time a fill comes in it. Grays and colors not in an RGB space never are.
  private func holdsClipped(_ color: CGColor) -> Bool {
    guard let space = color.colorSpace, space.model == .rgb, color.numberOfComponents == 4,
          let c = color.__unsafeComponents, let rgb = clippedRGB(in: space) else { return false }
    let level: CGFloat = 1.5 / 255
    return abs(c[0] - rgb.r) < level && abs(c[1] - rgb.g) < level && abs(c[2] - rgb.b) < level
  }

  private func clippedRGB(in space: CGColorSpace) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
    if resolved == nil { resolve() }
    guard var r = resolved else { return nil }
    if let known = r.rgb.first(where: { $0.space === space }) { return (known.r, known.g, known.b) }
    guard let c = r.clipped.converted(to: space, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else { return nil }
    // A space AppKit makes afresh would add one each time: keep the latest few.
    if r.rgb.count >= 4 { r.rgb.removeFirst() }
    r.rgb.append((space, c[0], c[1], c[2]))
    resolved = r
    return (c[0], c[1], c[2])
  }

  /// The tint at `alpha`, made once per alpha.
  private func wanted(at alpha: CGFloat) -> CGColor? {
    guard let wanted = resolved?.wanted else { return nil }
    if let known = resolved?.atAlpha.first(where: { $0.alpha == alpha }) { return known.color }
    let color = wanted.copy(alpha: alpha) ?? wanted
    // In place: a copy of `resolved` held while it changes would copy its lists.
    if resolved?.atAlpha.count ?? 0 >= 4 { resolved?.atAlpha.removeFirst() }
    resolved?.atAlpha.append((alpha, color))
    return color
  }

  private func resolve() {
    guard let toggle, let tint, let wanted = Self.resolved(tint, in: toggle.effectiveAppearance),
          let clipped = Self.clipped(wanted) else { return }
    #if DEBUG
    Self.resolves += 1
    #endif
    resolved = Resolved(wanted: wanted, clipped: clipped)
  }

  /// `tint` as `appearance` draws it, in extended sRGB (past 0…1 where it's past sRGB), opaque.
  static func resolved(_ tint: NSColor, in appearance: NSAppearance) -> CGColor? {
    var color: NSColor?
    appearance.performAsCurrentDrawingAppearance { color = tint.usingColorSpace(.extendedSRGB) }
    return color?.withAlphaComponent(1).cgColor
  }

  /// `color` clipped to sRGB, as AppKit's switch fills its track with it.
  static func clipped(_ color: CGColor) -> CGColor? {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return color.converted(to: srgb, intent: .defaultIntent, options: nil)
  }

  /// SwiftUI updates the switch's layers on the main thread; a change from anywhere else waits for it.
  nonisolated private static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(body) } else { DispatchQueue.main.async(execute: body) }
  }
}
