import AppKit
import CoreImage
import DewCore
import ImageIO
import Metal
import Observation
import QuartzCore
import Security
import UniformTypeIdentifiers
import os

// The sign-in card's first-launch intro. The glass intro itself (`GlassIntro`, `SignInIntroShader`, `FirstLaunchIntro`,
// `IntroTiming`, `IntroStage`) is shared; this is what drives the card from its clock: the model the card's views read
// (`SignInIntroModel`), the reveal they take (`SignInReveal`: only layer opacity, transforms, shadows, masks and
// filters, so a 60/120 Hz frame never lays out), the card's glass in the intro, Get started, the shadow window, and the
// intro's controller.

// MARK: - The card's moment

/// How far the card has come in (SignInCard.swift's `SignInCardReveal`): the intro's moment, one clock for every part. At
/// rest (no intro, or once it's over) everything is in place.
struct SignInCardReveal: Equatable {
  var frame = IntroFrame.settled

  static let shown = SignInCardReveal()

  var isComplete: Bool { frame.isFinished }

  /// `part` at this moment.
  func state(_ part: IntroPart) -> IntroRevealState {
    isComplete ? .shown : IntroTiming.current.state(part, at: frame.signTime)
  }
}

/// The name or the line written large on the ripple's glass (SignInCard.swift's `SignInIntroWord`).
enum SignInIntroWord { case name, title }

/// The sign-in card's moment in the intro, for its views (SignInIntro.swift's `SignInIntroModel`; `AppState.signInIntro`).
@MainActor
@Observable
final class SignInIntroModel {
  var reveal = SignInCardReveal(frame: .hidden)
  /// Get started, pressed: the welcome plays on to the sign-in.
  @ObservationIgnored var resume: (() -> Void)?
  /// The ring wiping the glass's dew, in the card's points: when it starts (the story's seconds), how fast it grows (a
  /// second) and its soft edge; nil: none.
  @ObservationIgnored var ring: (start: Double, speed: Double, soft: Double)?
}

extension AppState {
  /// `signInIntro` as the app's model. SharedNames.swift's `SignInIntroModel` is an empty stand-in until it becomes
  /// a typealias of `SignInIntroModel`; until then this reads nil and a set clears it (the intro plays without the
  /// card following it), and after it the casts are the identity.
  var signInIntroModel: SignInIntroModel? {
    get { signInIntro.flatMap { ($0 as AnyObject) as? SignInIntroModel } }
    set { signInIntro = newValue.flatMap { ($0 as AnyObject) as? SignInIntroModel } }
  }
}

/// The card's views under the intro's clock (SignInIntro.swift's `SignInIntroScope`, which put the moment in the
/// environment): calls `changed` now and on each change of the intro playing (`app.signInIntro`) or its moment, with
/// `.shown` when none plays. Only the views that keep one redraw on each frame. `cancel` when the view goes.
@MainActor
final class SignInIntroScope {
  private var observation: StateObservation?

  init(app: AppState, _ changed: @escaping @MainActor (SignInCardReveal, SignInIntroModel?) -> Void) {
    observation = StateObservation(read: { [weak app] in
      _ = app?.signInIntroModel?.reveal
    }, changed: { [weak app] _ in
      changed(app?.signInIntroModel?.reveal ?? .shown, app?.signInIntroModel)
    })
    changed(app.signInIntroModel?.reveal ?? .shown, app.signInIntroModel)
  }

  func cancel() {
    observation?.cancel()
    observation = nil
  }
}

// MARK: - The reveal on the card's views

/// The card's reveal modifiers (SignInCard.swift's `signInReveal`, `signInIntroGlide` and `signInIntroInkShadow`), for
/// AppKit views and layers. Each sets only what moves on a frame (opacity, the layer's transform, its shadow, its mask, a
/// blur), never a frame, so the intro doesn't lay out; apply them from a `SignInIntroScope`'s callback, and only when
/// the value changed. At rest each puts its view back as it is (identity, opacity 1, no shadow, no mask, no blur).
@MainActor
enum SignInReveal {
  // MARK: `signInReveal(_:)`

  /// `part` of the sign-in card as far in as the intro has brought it: faded, scaled about its middle, moved and blurred
  /// until it's in.
  static func apply(_ part: IntroPart, reveal: SignInCardReveal, to view: NSView) {
    apply(reveal.state(part), to: view)
  }

  static func apply(_ part: IntroPart, reveal: SignInCardReveal, to layer: CALayer) {
    apply(reveal.state(part), to: layer)
  }

  /// A view: its alpha, its layer's transform (about its middle; `dy` down in a flipped superview), its content filters
  /// (the blur; `layerUsesCoreImageFilters` is switched on the first time).
  static func apply(_ state: IntroRevealState, to view: NSView) {
    view.alphaValue = CGFloat(state.opacity)
    guard let layer = view.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = transform(scale: CGFloat(state.scale), dx: CGFloat(state.dx), dy: CGFloat(state.dy), of: layer,
                                pixel: view.window?.backingScaleFactor)
    CATransaction.commit()
    if state.blur > 0.01 {
      if !view.layerUsesCoreImageFilters { view.layerUsesCoreImageFilters = true }
      view.contentFilters = PreviewInk.blur(CGFloat(state.blur)).map { [$0] } ?? []
    } else if !view.contentFilters.isEmpty {
      view.contentFilters = []
    }
  }

  /// A layer of a layer tree (its view has `layerUsesCoreImageFilters`): opacity, transform, filters.
  static func apply(_ state: IntroRevealState, to layer: CALayer) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = Float(state.opacity)
    layer.transform = transform(scale: CGFloat(state.scale), dx: CGFloat(state.dx), dy: CGFloat(state.dy), of: layer)
    layer.filters = state.blur > 0.01 ? PreviewInk.blur(CGFloat(state.blur)).map { [$0] } : nil
    CATransaction.commit()
  }

  /// Scaled about the layer's middle, then moved (`.scaleEffect(scale).offset(x: dx, y: dy)`). The move on whole pixels
  /// at `pixel` (the window's backing scale; the layer's `contentsScale` if not given): off them, the intro's words and
  /// Get started sat a fraction of a pixel off.
  static func transform(scale: CGFloat, dx: CGFloat, dy: CGFloat, of layer: CALayer, pixel: CGFloat? = nil) -> CATransform3D {
    let p = max(1, pixel ?? layer.contentsScale)
    let dx = Pixel.round(dx, scale: p), dy = Pixel.round(dy, scale: p)
    guard scale != 1 || dx != 0 || dy != 0 else { return CATransform3DIdentity }
    let size = layer.bounds.size
    let pivot = CGPoint(x: (0.5 - layer.anchorPoint.x) * size.width, y: (0.5 - layer.anchorPoint.y) * size.height)
    var m = CATransform3DMakeTranslation(pivot.x + dx, pivot.y + dy, 0)
    m = CATransform3DScale(m, scale, scale, 1)
    return CATransform3DTranslate(m, -pivot.x, -pivot.y, 0)
  }

  // MARK: `signInIntroInkShadow()`

  /// The white type's soft shadow while it's on the ripple's glass (black at `inkShadowOpacity` × `inkShadow(at:)`, r3,
  /// 1 down), for its brighter parts; gone as the ink turns, and at rest.
  static func applyInkShadow(reveal: SignInCardReveal, to view: NSView) {
    guard let layer = view.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if reveal.isComplete {
      layer.shadowOpacity = 0
    } else {
      let timing = IntroTiming.current
      layer.shadowColor = NSColor.black.cgColor
      layer.shadowOpacity = Float(timing.inkShadowOpacity * timing.inkShadow(at: reveal.frame.rippleTime))
      layer.shadowRadius = 3
      layer.shadowOffset = CGSize(width: 0, height: PreviewShadow.down)
    }
    CATransaction.commit()
  }

  // MARK: `signInIntroGlide(_:)`

  /// Where the name or the line is at this moment (SignInCard.swift's `SignInIntroGlide`): it starts larger at its spot on
  /// the ripple's glass (`IntroTiming.nameY`/`titleY`, card points) and glides to where the column puts it. `frame`: its
  /// place in the card, unmoved (`frameInCard`); `titleFrame`: the line's ("welcome home", unmoved; `.zero` until laid
  /// out). Gives its scale, how far it's moved, and its middle now (card points).
  static func glide(_ word: SignInIntroWord, reveal: SignInCardReveal, frame: CGRect, titleFrame: CGRect)
    -> (scale: CGFloat, offset: CGVector, center: CGPoint) {
    let timing = IntroTiming.current
    let m = CGFloat(reveal.isComplete ? 1 : timing.glide(at: reveal.frame.signTime))
    let middle = Metrics.signInWindowSize.width / 2
    let nameScale = CGFloat(timing.nameScale), titleScale = CGFloat(timing.titleScale)
    // The name's left edge on the line's (the mark over "welcome", the line on one row on the glass), whatever the
    // wordmark's length; `nameX` until the line has a place.
    let lineWidth = titleFrame.width + oneRowExtra()
    let nameX: CGFloat = titleFrame == .zero ? CGFloat(timing.nameX)
      : middle - lineWidth * titleScale / 2 + frame.width * nameScale / 2
    let scale = word == .name ? nameScale : titleScale
    // `nameY` was tuned for a 22 pt logo: a taller one rises by its extra height, so its bottom keeps its gap to the line.
    let nameY = CGFloat(timing.nameY) - max(0, frame.height - 22) * scale / 2
    let to: CGPoint = word == .title ? CGPoint(x: middle, y: CGFloat(timing.titleY))
      : timing.dewType >= 0 ? dewPlace(timing, reveal: reveal, frame: frame, middle: middle, nameY: nameY, scale: scale)
      : CGPoint(x: nameX, y: nameY)
    let k = scale + (1 - scale) * m
    let offset = CGVector(dx: (to.x - frame.midX) * (1 - m), dy: (to.y - frame.midY) * (1 - m))
    return (k, offset, CGPoint(x: frame.midX + offset.dx, y: frame.midY + offset.dy))
  }

  /// The mark and "Dew" on the glass (`IntroTiming.dewType`): the mark alone at the glass's middle, the pair kept centered
  /// as "Dew" types in beside it, then rising to its place above the line, centered too.
  private static func dewPlace(_ timing: IntroTiming, reveal: SignInCardReveal, frame: CGRect, middle: CGFloat, nameY: CGFloat,
                               scale: CGFloat) -> CGPoint {
    let t = reveal.frame.writeTime
    // What isn't typed yet, right of the mark: the pair shifts right by half of it, so what shows is centered.
    let untyped = max(0, frame.width - 42) * CGFloat(1 - timing.dewTyped(at: t))
    let glassMiddle = Metrics.signInWindowSize.height / 2
    return CGPoint(x: middle + untyped / 2 * scale, y: glassMiddle + (nameY - glassMiddle) * CGFloat(timing.dewLift(at: t)))
  }

  /// The glide on `view` (`frame` its unmoved place in the card, `titleFrame` the line's): its layer's transform, and for
  /// the name the ring's mask (`ringMask`).
  static func applyGlide(_ word: SignInIntroWord, reveal: SignInCardReveal, model: SignInIntroModel?, frame: CGRect,
                         titleFrame: CGRect, to view: NSView) {
    guard let layer = view.layer else { return }
    let g = glide(word, reveal: reveal, frame: frame, titleFrame: titleFrame)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = transform(scale: g.scale, dx: g.offset.dx, dy: g.offset.dy, of: layer, pixel: view.window?.backingScaleFactor)
    if word == .name { ringMask(on: layer, reveal: reveal, model: model, frame: frame, center: g.center, scale: g.scale) }
    CATransaction.commit()
  }

  /// Reaching past the name's frame, so its shadows aren't cut.
  private static let maskRoom: CGFloat = 16

  /// The name in where the ring wiping the glass's dew has passed (`IntroTiming.nameByRing`): a disc from the card's
  /// middle as wide as the ring, soft-edged as its wipe, in the name's own space (drawn at `center`, `scale` times its
  /// size). None at rest (the line is never masked: a mask would cut it where its one row reaches past its frame).
  /// Hidden while the intro plays until the ring and the name's place are both known (`IntroNameMask`).
  private static func ringMask(on layer: CALayer, reveal: SignInCardReveal, model: SignInIntroModel?, frame: CGRect, center: CGPoint,
                               scale: CGFloat) {
    let room = maskRoom
    let card = Metrics.signInWindowSize
    // The card's middle in the name's space.
    let c = CGPoint(x: frame.width / 2 + (card.width / 2 - center.x) / scale, y: frame.height / 2 + (card.height / 2 - center.y) / scale)
    let far = [CGPoint(x: 0, y: 0), CGPoint(x: frame.width, y: 0), CGPoint(x: 0, y: frame.height), CGPoint(x: frame.width, y: frame.height)]
      .map { hypot($0.x - c.x, $0.y - c.y) }.max() ?? 0
    let r: CGFloat, soft: CGFloat
    switch IntroNameMask.at(isComplete: reveal.isComplete, nameByRing: IntroTiming.current.nameByRing,
                            rippleTime: reveal.frame.rippleTime, ring: model?.ring, scale: Double(scale),
                            reach: frame.width > 0 ? Double(far + room) : nil) {
    case .open:
      layer.mask = nil
      return
    case .hidden:
      (r, soft) = (0, 0)
    case let .ring(radius, edge):
      (r, soft) = (CGFloat(radius), CGFloat(edge))
    }
    let mask = (layer.mask as? CAGradientLayer) ?? {
      let gradient = StillGradientLayer()
      gradient.type = .radial
      gradient.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
      layer.mask = gradient
      return gradient
    }()
    let size = CGSize(width: frame.width + 2 * room, height: frame.height + 2 * room)
    mask.frame = CGRect(x: -room, y: -room, width: size.width, height: size.height)
    guard r > 0 else {
      // Not reached yet: nothing shows.
      mask.locations = [0, 0, 0]
      mask.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor]
      return
    }
    mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    mask.locations = [0, NSNumber(value: Double(max(0, (r - soft) / r))), 1]
    let start = CGPoint(x: (c.x + room) / size.width, y: (c.y + room) / size.height)
    mask.startPoint = start
    mask.endPoint = CGPoint(x: start.x + r / size.width, y: start.y + r / size.height)
  }

  /// `view`'s place in the card, unmoved by the glide (frames, not the layers' transforms).
  static func frameInCard(_ view: NSView, card: NSView) -> CGRect {
    card.convert(view.bounds, from: view)
  }

  // MARK: The name's and the line's own intro

  /// How much wider the line is on one row than on two: a space and "home" (SignInCard.swift's
  /// `SignInWelcomeTitle.oneRowExtra`).
  static func oneRowExtra(_ size: CGFloat = 50) -> CGFloat {
    // text-size: intro
    let font = DewFont.display(size, weight: .bold)
    return (" " as NSString).size(withAttributes: [.font: font]).width + ("home" as NSString).size(withAttributes: [.font: font]).width
  }

  /// How far "home" still has to go at `row` (1 on one row, 0 in place), down and across (each 1 → 0): one arc, falling
  /// away from "welcome" first and swinging under it as it lands (`SignInWelcomeTitle.homeSlide`).
  static func homeSlide(_ row: Double) -> (down: Double, across: Double) {
    let p = IntroEase.clamp01(1 - row)
    return (pow(1 - p, 3), 1 - p * p)
  }

  /// Glyph `i`'s ink at `frame` (SignInCard.swift's `SignInIntroInk.glyph`: 0 the mark, 1–7 "Dew", 8–18 "welcome home"):
  /// white on the ripple's glass, turning to the card's text color as its glass comes in (light: white → black at the
  /// label's 85 %, glyph by glyph); dark keeps it white. Nil at rest: the text color.
  static func ink(glyph i: Int, frame: IntroFrame, dark: Bool) -> NSColor? {
    guard frame.ink != nil else { return nil }
    let k = dark ? 0 : IntroTiming.current.inkGlyph(i, at: frame.rippleTime)
    return dark ? NSColor.white.withAlphaComponent(0.92) : NSColor(srgbRed: 1 - k, green: 1 - k, blue: 1 - k, alpha: 1 - 0.15 * k)
  }
}

// MARK: - The card's parts in the intro

/// The card at rest (the intro over, or none), for E2E (SignInIntro.swift's `SignInWelcomeReady`): `signin.welcomeReady`
/// over the card once its reveal is complete. Lay it over the card (its frame the card's bounds).
@MainActor
final class SignInWelcomeReady: NSView {
  private let app: AppState
  private let mark = PreviewFlipped()
  private var scope: SignInIntroScope?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    ViewAnchors.tag(mark, "signin.welcomeReady")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    scope?.cancel()
    scope = nil
    guard window != nil else { return }
    scope = SignInIntroScope(app: app) { [weak self] reveal, _ in self?.show(reveal.isComplete) }
  }

  private func show(_ ready: Bool) {
    if ready, mark.superview == nil {
      mark.frame = bounds
      addSubview(mark)
    } else if !ready, mark.superview != nil {
      mark.removeFromSuperview()
    }
  }

  override func layout() {
    super.layout()
    mark.frame = bounds
  }
}

/// The welcome's Get started (SignInCard.swift's `SignInWelcomeButton`): under "welcome home" on the
/// intro's glass, while the light waits on the wall; pressed (or Return), the intro plays on to the sign-in
/// (`resume`). Paper on the gold glass: 200 × 40, r9, white at 90 % (100 % under the pointer) with a warm shadow (brown at
/// 25 %, r10, 4 down), "Get started" (14 pt semibold, dark brown) and its arrow (12 pt semibold, leaning 2 pt on under the
/// pointer), 7 pt apart; pressed 85 % and 98.5 %. It rises 8 pt and fades in with the welcome, sharpening from a 3 pt blur
/// while it waits; it takes a click only then. Place it at `frame(in:)`.
@MainActor
final class SignInWelcomeButton: NSView {
  /// Its middle, in card points: under the line on the glass.
  static let centerY: CGFloat = 378
  static let size = CGSize(width: 200, height: 40)

  /// Its frame in the card (centered across the card's 940 pt).
  static func frame(in card: CGRect) -> CGRect {
    CGRect(x: Metrics.signInWindowSize.width / 2 - size.width / 2, y: centerY - size.height / 2, width: size.width, height: size.height)
  }

  private static let ink = NSColor(srgbRed: 0.24, green: 0.15, blue: 0.08, alpha: 1)
  private let app: AppState
  private let face = PreviewFlipped()
  private let fill = StillShapeLayer()
  private let label = StillLayer()
  private let arrow = StillLayer()
  private let probe = PreviewFlipped()
  private var scope: SignInIntroScope?
  private var reveal = SignInCardReveal.shown
  private weak var model: SignInIntroModel?
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(app: AppState) {
    self.app = app
    super.init(frame: CGRect(origin: .zero, size: Self.size))
    wantsLayer = true
    face.wantsLayer = true
    addSubview(face)
    fill.shadowColor = NSColor(srgbRed: 0.3, green: 0.15, blue: 0.02, alpha: 1).cgColor
    fill.shadowOpacity = 0.25
    fill.shadowRadius = 10
    fill.shadowOffset = CGSize(width: 0, height: 4 * PreviewShadow.down)
    face.layer?.addSublayer(fill)
    for layer in [label, arrow] {
      layer.contentsGravity = .center
      face.layer?.addSublayer(layer)
    }
    ViewAnchors.tag(probe, "signin.getStarted")
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Get started")
    isHidden = true
    Pointer.button(self) { [weak self] in self?.takesClicks ?? false }
  }

  /// It takes clicks (as `hitTest`): the pointing hand then.
  private var takesClicks: Bool { !isHidden && !reveal.isComplete && reveal.frame.holding }

  /// The first click presses it while it takes clicks, though the intro's key panel has the keys (the intro E2E's
  /// Keychain clicks need it).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { takesClicks }

  /// VoiceOver's press is Get started's click, while it takes one.
  override func accessibilityPerformPress() -> Bool {
    guard takesClicks else { return false }
    model?.resume?()
    return true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    scope?.cancel()
    scope = nil
    guard window != nil else { return }
    scope = SignInIntroScope(app: app) { [weak self] reveal, model in
      self?.model = model
      self?.update(reveal)
    }
  }

  /// The welcome's moment: in or out of sight, and how far in.
  private func update(_ reveal: SignInCardReveal) {
    let took = takesClicks
    self.reveal = reveal
    let shown = reveal.isComplete ? 0 : reveal.frame.welcome
    let visible = shown > 0.001
    if visible != !isHidden {
      isHidden = !visible
      if visible { probe.frame = bounds; addSubview(probe) } else { probe.removeFromSuperview() }
    }
    if takesClicks != took { Pointer.refresh(self) }
    guard visible, let layer else { return }
    alphaValue = CGFloat(shown)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = CATransform3DMakeTranslation(0, Pixel.round(CGFloat(8 * (1 - shown)), scale: window?.backingScaleFactor ?? 2), 0)
    CATransaction.commit()
    let blur = reveal.frame.holding ? 3 * (1 - shown) : 0
    if blur > 0.01 {
      if !layerUsesCoreImageFilters { layerUsesCoreImageFilters = true }
      contentFilters = PreviewInk.blur(CGFloat(blur)).map { [$0] } ?? []
    } else if !contentFilters.isEmpty {
      contentFilters = []
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    face.frame = bounds
    probe.frame = bounds
    let shape = Shapes.continuous(bounds, radius: 9)
    fill.frame = bounds
    fill.path = shape
    fill.shadowPath = shape
    fill.fillColor = NSColor.white.withAlphaComponent(hovering ? 1 : 0.9).cgColor
    // text-size: intro
    let text = PreviewInk.text("Get started", font: .systemFont(ofSize: 14, weight: .semibold), color: Self.ink, appearance: appearance, scale: scale)
    let glyph = PreviewInk.symbol("arrow.right", pointSize: 12, weight: .semibold, color: Self.ink, appearance: appearance, scale: scale)
    let total = (text?.size.width ?? 0) + 7 + (glyph?.size.width ?? 0)
    // On whole pixels: the row's origin rounded, a half going right and down, then each piece's (the title's width
    // already a whole point, the arrow's not).
    var x = Pixel.round((bounds.width - total) / 2, scale: scale)
    if let text {
      label.contents = text.image
      label.contentsScale = text.scale
      label.frame = Pixel.origin(CGRect(x: x, y: (bounds.height - text.size.height) / 2, width: text.size.width, height: text.size.height),
                                     scale: scale)
      x += text.size.width + 7
    }
    if let glyph {
      arrow.contents = glyph.image
      arrow.contentsScale = glyph.scale
      arrow.frame = Pixel.origin(CGRect(x: x + (hovering ? 2 : 0), y: (bounds.height - glyph.size.height) / 2,
                                            width: glyph.size.width, height: glyph.size.height), scale: scale)
    }
    CATransaction.commit()
  }

  // MARK: The pointer

  /// Only while the welcome waits.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, !reveal.isComplete, reveal.frame.holding, frame.contains(point) else { return nil }
    return self
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hover(true) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hover(false) }

  /// On a 0.15 s ease-out (`.animation(.easeOut(duration: 0.15), value: hovering)`): the paper whitens, the arrow leans
  /// on. Enable animations doesn't gate it (`gated: false`).
  private func hover(_ on: Bool) {
    guard on != hovering else { return }
    hovering = on
    let motion: Animation = .easeOut(duration: 0.15)
    LayerMotion.replace(fill, "fillColor", to: NSColor.white.withAlphaComponent(on ? 1 : 0.9).cgColor, animation: motion, gated: false)
    LayerMotion.set(arrow, "position.x", to: arrow.position.x + (on ? 2 : -2), animation: motion, gated: false)
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    pressed = true
    press()
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return }
    pressed = false
    press()
    if bounds.contains(convert(event.locationInWindow, from: nil)) { model?.resume?() }
  }

  /// Pressed: 85 % and 98.5 %, at once (the button style's).
  private func press() {
    face.alphaValue = pressed ? 0.85 : 1
    guard let layer = face.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = SignInReveal.transform(scale: pressed ? 0.985 : 1, dx: 0, dy: 0, of: layer)
    CATransaction.commit()
  }
}

/// The card's glass in the intro (SignInCard.swift's `SignInIntroGlass`; at rest `SignInGlass`, the panel glass filled with
/// the static background): it comes in over the ripple's sheet (dark: its frost ahead of its tint, the tint passing
/// through a smoky violet to the ink, so the desktop is frosted out before it darkens; or, with `glassRadial`, condensing
/// from the words outward in a soft-edged disc), a band of light crosses it (20°, added), and the sunrise's glow lingers
/// low in it as the sheet leaves; all under the type. Use it as the card's glass (`cornerRadius` the window's); each
/// frame sets only opacities, gradients and a mask. At rest the setup card's neutral frost lies over it
/// (`SetupNeutralFrost`): the intro is left as it
/// is, and after it the frost fades in (ease-in-out 0.6 s, a raw `withAnimation`, so not gated) rather than switching
/// under the intro's last frame; a card that never played the intro has it at once.
///
/// Not built yet: the radial condensing (`glassRadial`, off in the chosen timing) masks the glass view with a gradient,
/// which Apple's glass may not honor (`Stub` when it's used).
@MainActor
final class SignInIntroGlass: NSView {
  /// Zero's dark value, which the dark tint ends on, read once.
  private static let darkInk = BrandColor.zero.rgba(dark: true)
  private let app: AppState
  /// The neutral frost over the glass at rest, and whether the intro played in this card (the frost then fades in once).
  private let neutral = SetupNeutralFrost()
  private var introPlayed = false
  private var frostIn = false
  /// `SignInGlass`: the glass at rest, and in the intro's plain fade.
  private let rest: PanelGlass
  /// Dark's frost (`shape.fill(.clear).liquidGlass(in: shape)`), from macOS 26.
  private var frost: NSView?
  private let over = PreviewFlipped()
  private let tint = StillShapeLayer()
  private let darkRim = StillShapeLayer()
  private let lightRim = StillGradientLayer()
  private let lightRimMask = StillShapeLayer()
  private let clip = StillLayer()
  private let clipMask = StillShapeLayer()
  private let band = StillGradientLayer()
  private let glow = StillGradientLayer()
  private let radialMask = StillGradientLayer()
  private var scope: SignInIntroScope?
  private var reveal = SignInCardReveal.shown

  var cornerRadius: CGFloat = 16 { didSet { needsLayout = true } }

  init(app: AppState) {
    self.app = app
    rest = PanelGlass(app: app)
    super.init(frame: .zero)
    rest.maxGlassOverDesktop = true   // the card is the window, right on the desktop (SignInCard)
    wantsLayer = true
    rest.fillColor = .staticBackground
    addSubview(rest)
    neutral.isHidden = true
    addSubview(neutral)
    let glass = GlassView()
    glass.overDesktop = true   // the card is the window, right on the desktop (SignInCard)
    let content = GlassFillView()
    content.wantsLayer = true
    glass.contentView = content
    glass.isHidden = true
    addSubview(glass)
    frost = glass
    over.wantsLayer = true
    over.layerUsesCoreImageFilters = true
    addSubview(over)
    guard let root = over.layer else { return }
    darkRim.fillColor = nil
    darkRim.lineWidth = 0.75
    darkRim.strokeColor = NSColor.black.withAlphaComponent(0.3).cgColor
    lightRimMask.fillColor = nil
    lightRimMask.lineWidth = 1
    lightRimMask.strokeColor = NSColor.black.cgColor
    lightRim.mask = lightRimMask
    lightRim.startPoint = CGPoint(x: 0.5, y: 0)
    lightRim.endPoint = CGPoint(x: 0.5, y: 1)
    lightRim.locations = [0, 0.25, 0.7, 1]
    // `GlassRim` in dark (the only appearance the frost's path runs in).
    lightRim.colors = [0.32, 0.32 * 0.45, 0.32 * 0.2, 0.32 * 0.35].map { NSColor.white.withAlphaComponent($0).cgColor }
    clipMask.fillColor = NSColor.black.cgColor
    clip.mask = clipMask
    band.startPoint = CGPoint(x: 0, y: 0.5)
    band.endPoint = CGPoint(x: 1, y: 0.5)
    band.locations = [0, 0.5, 1]
    band.compositingFilter = CIFilter(name: "CIAdditionCompositing")
    glow.type = .radial
    glow.locations = [0, 0.5, 1]
    clip.addSublayer(band)
    clip.addSublayer(glow)
    radialMask.type = .radial
    for layer in [tint, darkRim, lightRim, clip] as [CALayer] { root.addSublayer(layer) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    scope?.cancel()
    scope = nil
    guard window != nil else { return }
    scope = SignInIntroScope(app: app) { [weak self] reveal, _ in
      self?.reveal = reveal
      self?.update()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    update()
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    rest.frame = bounds
    rest.cornerRadius = cornerRadius
    neutral.frame = bounds
    neutral.cornerRadius = cornerRadius
    if let glass = frost as? GlassView {
      glass.frame = bounds
      glass.cornerRadius = cornerRadius
      glass.contentView?.frame = glass.bounds
    }
    over.frame = bounds
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let shape = Shapes.continuous(bounds, radius: cornerRadius)
    for layer in [tint, darkRim, lightRim, lightRimMask, clip, clipMask] as [CALayer] { layer.frame = bounds }
    tint.path = shape
    clipMask.path = shape
    darkRim.path = Shapes.continuous(bounds.insetBy(dx: 0.375, dy: 0.375), radius: max(0, cornerRadius - 0.375))
    lightRimMask.path = Shapes.continuous(bounds.insetBy(dx: 1.25, dy: 1.25), radius: max(0, cornerRadius - 1.25))
    glow.frame = bounds
    radialMask.frame = bounds
    CATransaction.commit()
    update()
  }

  /// At rest: the neutral frost over the glass, fading in once after the intro played here (`.opacity(introPlayed &&
  /// !frostIn ? 0 : 1)` with its `onAppear` `withAnimation(.easeInOut(duration: 0.6))`), else at once.
  private func showNeutralFrost() {
    guard SetupGlassLook.neutral, let layer = neutral.layer else { return }
    neutral.isHidden = false
    if introPlayed, !frostIn {
      frostIn = true
      layer.opacity = 0
      LayerMotion.set(layer, "opacity", to: 1, animation: .easeInOut(duration: 0.6), gated: false)
    } else if !introPlayed {
      layer.opacity = 1   // after the fade the model is already 1, and its motion runs on
    }
  }

  /// The glass at this moment of the intro (every frame: opacities, gradients, a mask; no layout).
  private func update() {
    let dark = ColorMath.isDark(effectiveAppearance)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard !reveal.isComplete else {
      rest.alphaValue = 1
      if rest.layer?.mask != nil { rest.layer?.mask = nil }
      frost?.isHidden = true
      for layer in [tint, darkRim, lightRim, clip] as [CALayer] { layer.isHidden = true }
      showNeutralFrost()
      return
    }
    introPlayed = true
    neutral.isHidden = true
    neutral.layer?.opacity = 0
    let timing = IntroTiming.current
    let frame = reveal.frame
    let size = bounds.size
    tint.isHidden = true
    darkRim.isHidden = true
    lightRim.isHidden = true
    frost?.isHidden = true
    if timing.glassRadial > 0, frame.glass < 1 {
      // Condensing from the words outward: a soft-edged disc that grows past the card's corners.
      Stub.notBuilt("sign-in intro's radial glass on Apple's glass")
      rest.alphaValue = CGFloat(min(1, frame.glass * 2.5))
      disc(diameter: 40 + 2600 * CGFloat(frame.glass), blur: 70, center: CGPoint(x: Metrics.signInWindowSize.width / 2, y: 250), in: size)
      if rest.layer?.mask !== radialMask { rest.layer?.mask = radialMask }
    } else if dark, timing.glassBlurLeadDark > 0, frame.glass < 1 {
      // Both fading in together left the desktop showing through a gray card. The tint on its own ramp, passing through a
      // smoky violet (a neutral gray at half strength went olive over a violet desktop) to the ink.
      if rest.layer?.mask != nil { rest.layer?.mask = nil }
      rest.alphaValue = 0
      frost?.isHidden = false
      frost?.alphaValue = CGFloat(frame.frost)
      let amount = timing.darkTint(at: frame.rippleTime, glass: frame.glass), w = amount * amount
      let violet = (r: 0.26, g: 0.2, b: 0.45), ink = Self.darkInk
      tint.isHidden = false
      tint.fillColor = NSColor(srgbRed: CGFloat(violet.r + (ink.r - violet.r) * w), green: CGFloat(violet.g + (ink.g - violet.g) * w),
                               blue: CGFloat(violet.b + (ink.b - violet.b) * w), alpha: CGFloat(Palette.glassFillOpacity(dark: true))).cgColor
      tint.opacity = Float(amount)
      darkRim.isHidden = false
      lightRim.isHidden = false
      darkRim.opacity = Float(frame.glass)
      lightRim.opacity = Float(frame.glass)
    } else {
      if rest.layer?.mask != nil { rest.layer?.mask = nil }
      rest.alphaValue = CGFloat(frame.glass)
    }
    // The band of light crossing it: a 20° stripe, added to what's under it.
    if let crossing = timing.band(at: frame.rippleTime, dark: dark), size.width > 0 {
      clip.isHidden = false
      band.isHidden = false
      band.colors = [NSColor.clear.cgColor, NSColor.white.withAlphaComponent(CGFloat(crossing.strength)).cgColor, NSColor.clear.cgColor]
      let width = CGFloat(crossing.width)
      band.bounds = CGRect(x: 0, y: 0, width: width, height: size.height * 2)
      band.position = CGPoint(x: width / 2 - 300 + (size.width + 600) * CGFloat(crossing.position), y: size.height / 2)
      band.transform = CATransform3DMakeRotation(20 * .pi / 180, 0, 0, 1)
    } else {
      band.isHidden = true
    }
    // The sunrise's glow low in it (dark's added).
    let sun = timing.sunGlow(at: frame.rippleTime, dark: dark, glass: frame.glass)
    if sun.strength > 0.001, size.width > 0 {
      clip.isHidden = false
      glow.isHidden = false
      let colors: [NSColor] = sun.dark
        ? [NSColor(srgbRed: 1, green: 0.56, blue: 0.37, alpha: 1), NSColor(srgbRed: 1, green: 0.56, blue: 0.37, alpha: 0.3), .clear]
        : [NSColor(srgbRed: 1, green: 0.62, blue: 0.3, alpha: 1), NSColor(srgbRed: 1, green: 0.45, blue: 0.4, alpha: 0.5), .clear]
      glow.colors = colors.map(\.cgColor)
      let start = CGPoint(x: CGFloat(timing.sunGlowX), y: CGFloat(timing.sunGlowY))
      glow.startPoint = start
      glow.endPoint = CGPoint(x: start.x + 520 / size.width, y: start.y + 520 / size.height)
      glow.opacity = Float(sun.strength)
      glow.compositingFilter = sun.dark ? CIFilter(name: "CIAdditionCompositing") : nil
    } else {
      glow.isHidden = true
    }
    if band.isHidden, glow.isHidden { clip.isHidden = true }
  }

  /// A disc `diameter` wide blurred by `blur` (SwiftUI's `.blur(radius:)`, a Gaussian of that deviation) at `center`, as a
  /// radial gradient: the blurred edge's profile, sampled.
  private func disc(diameter: CGFloat, blur: CGFloat, center: CGPoint, in size: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    let radius = diameter / 2
    let end = radius + 3 * blur
    let count = 12
    var colors: [CGColor] = []
    var locations: [NSNumber] = []
    for i in 0...count {
      let r = end * CGFloat(i) / CGFloat(count)
      let alpha = 0.5 * (1 + erf(Double((radius - r) / blur) / 2.0.squareRoot()))
      colors.append(NSColor.black.withAlphaComponent(alpha).cgColor)
      locations.append(NSNumber(value: Double(r / end)))
    }
    radialMask.colors = colors
    radialMask.locations = locations
    let start = CGPoint(x: center.x / size.width, y: center.y / size.height)
    radialMask.startPoint = start
    radialMask.endPoint = CGPoint(x: start.x + end / size.width, y: start.y + end / size.height)
  }
}

/// The card's shadow in the intro (SignInIntro.swift's `SignInIntroShadow`: `GlassPanelShadow`, as the mock's
/// `GlassShadow`), coming in with its glass (`reveal.frame.glass`), in a window just under the card with room around it.
@MainActor
final class SignInIntroShadow: NSView {
  private let model: SignInIntroModel
  private let cardShadow = CardShadow(style: .glassPanelIntro)
  private let size: CGSize
  private let cornerRadius: CGFloat
  private var observation: StateObservation?

  init(model: SignInIntroModel, size: CGSize, cornerRadius: CGFloat) {
    self.model = model
    self.size = size
    self.cornerRadius = cornerRadius
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(cardShadow)
    observation = StateObservation(read: { [weak self] in _ = self?.model.reveal }, changed: { [weak self] _ in self?.update() })
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }

  private func update() {
    cardShadow.alphaValue = CGFloat(model.reveal.frame.glass)
  }

  override func layout() {
    super.layout()
    cardShadow.frame = bounds
    let card = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    cardShadow.show([CardShadow.Card(rect: card, cornerRadius: cornerRadius, coverRadius: cornerRadius)], animation: nil)
  }
}

// MARK: - The intro

/// The first-launch intro on the main window's sign-in card (Onboarding/Intro/SignInIntro.swift's `SignInIntro`,
/// `FirstLaunchIntro`, `IntroTiming`), the same controller: the glass intro (`GlassIntro`, the sign-in
/// look `SignInIntroShader`) plays over the desktop just under the card, at 6 s the name and "welcome home" write
/// themselves on its sheet, the card's glass takes over as they glide into place (the sheet at 1 − the card's glass), then
/// the sign-in builds. One clock: the glass's frames drive the card (`app.signInIntro`'s reveal, which the card's views
/// follow through `SignInIntroScope`), and once the glass is gone the card's display link runs on from the same start.
///
/// Once per profile, signed out, never under automation, in a dev copy or in a background launch
/// (`FirstLaunchIntro.isHeldBack`, `--intro` to play it there); not with the app's animations off; Reduce Motion fades
/// the card in instead (`--intro-reduce-motion` forces that, to check it). It counts as played only once it has played to
/// the end and the sign-in card is at rest: quit before then, it plays again at the next launch. Clicks and keys go
/// nowhere while it plays, and it stays above everything: another app's pop-up (a macOS permission ask, say) waits under
/// it while Dew keeps the focus, then comes in front of the card with the focus once it's done. Only pop-ups move: with
/// none, Dew stays in front. Leaving the Space ends it (not counted as played). The card takes clicks and keys again once
/// it's at rest.
///
/// A macOS prompt already up when it starts (a password ask, a permission ask) doesn't hold it back (waiting for its
/// answer would keep the card out of sight, up to 30 s): it's held as one that comes while it plays, under the intro
/// with the focus Dew's, then in front of the card. As the
/// screen starts to darken the other windows slide aside, so the light comes back on an empty desktop, and once the card
/// is at rest they slide back (`IntroStage`).
@MainActor
final class SignInIntro: NSObject {
  static let log = Logger(subsystem: "com.dewbrowser.macos", category: "intro")
  /// The card over its shadow over the glass, for the intro only. The glass is a level above `.screenSaver`: macOS's
  /// password prompts (SecurityAgent's) are at `.screenSaver` itself (seen on macOS 27, 2026-11-25), so at that level one
  /// that came while it played landed over the glass; its alerts and dialogs are far below (level 8).
  private static let glassLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
  private static let shadowLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
  private static let cardLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
  /// The room around the card for its shadow.
  private static let shadowRoom: CGFloat = 48

  private let app: AppState
  private let window: NSWindow
  /// Where a first launch's intro is counted as played; nil for developer mode's replay, which never is.
  private let store: FirstLaunchIntroStore?
  /// Developer mode's Replay intro (`replay(app:window:rate:layerStretch:atRest:)`): played again over a card window of
  /// its own, on a clock at `rate`. A first launch's is never a replay, at rate 1.
  // Design exception P4: the replay's own path beside the first launch's, which it leaves as it is.
  private let isReplay: Bool
  private let rate: Double
  /// The replay is asked to end while it plays (⌘W or ⌘.): its owner ends it (`IntroReplay`).
  var onReplayEnd: () -> Void = {}
  private let model = SignInIntroModel()
  private var clock = FirstLaunchIntroClock()
  /// Held until it's gone (its fade can outlast the card's intro).
  private var glass: GlassIntro?
  /// The card's shadow while it plays (`SignInIntroShadow`).
  private var shadow: NSWindow?
  /// Host time of the glass's first frame on screen: the card's clock once the glass is gone runs on from it.
  private var origin: CFTimeInterval?
  /// The story's time at the last frame (`IntroFrame.rippleTime`: held while the welcome waits).
  private var lastRippleTime = -Double.infinity
  /// The glass's clock at the last frame (seconds since its first frame on screen, on through the wait).
  private var lastClock = -Double.infinity
  private var link: CADisplayLink?
  private var observers: [NSObjectProtocol] = []
  /// Other apps' windows on screen when it began: one there at the end that isn't among them is a pop-up that came while
  /// it played.
  private var windowsAtStart: Set<Int> = []
  private var focusTakeBacks = 0
  /// The keyboard under a password box (`takeKeys`, `keepKeys`): the panel that has the keys, how many went up, and how
  /// often one was made the key window again, with the last time.
  private var keyPanel: IntroKeyPanel?
  /// Something made the window opaque while the intro played (said once).
  private var madeOpaque = false
  /// The welcome is waiting and a screen reader has been told (`tellWelcome`).
  private var welcomeTold = false
  /// The card is at rest at its usual level, the prompts in sight over it: nothing takes keys for the intro any more.
  private var keyboardReleased = false
  /// When the card went back to its usual level (the other windows are back).
  private var cardLoweredAt: CFTimeInterval?
  private var panelsUp = 0
  /// When the box was last seen up, and last looked for.
  private var boxSeenAt: CFTimeInterval = 0
  private var lastBoxLook: CFTimeInterval = 0
  private var rekeys = 0
  private var lastRekey: CFTimeInterval = 0
  /// `--intro-keyboard=panel`: Dew never asks to be the active app while the intro plays, so under a box the keys come by
  /// the key panel alone (a developer switch: macOS refuses the asks only now and then, E2E `intro`).
  private static let panelOnly = ProcessInfo.processInfo.arguments.contains("--intro-keyboard=panel")
  /// While the focus goes to a pop-up's app at the end: that app's activation can bring its other windows over the card.
  private var popupActivationObserver: NSObjectProtocol?
  private var frames = 0
  private var intervals: [Double] = []
  private var longestFrame: (seconds: Double, clock: Double) = (0, 0)
  private var lastFrameAt: CFTimeInterval = 0
  /// Frame-stepped stills or a frame sequence (`--intro-frames=<dir>`), instead of playing in real time. Only in a build
  /// with the test harness (`DEW_E2E`: Debug, ReleaseE2E), as the watch below.
  private let capture: SignInIntroCapture?
  private var captureStarted = false
  /// A live run watched from outside (`--intro-watch=<dir>`, a test switch: `SignInIntroWatch`). Never in a shipped
  /// Release build: it would take screen pictures with Dew's Screen Recording permission, or ask for a Keychain item
  /// in Dew's name, for whoever launched it.
  private let watch: SignInIntroWatch?
  private(set) var isFinished = false
  private var desktopReturned = false
  /// Called once the card is at rest and the glass gone.
  var onFinished: () -> Void = {}

  /// Plays the intro if this launch is one for it, before the window first shows: the glass with the card building on
  /// it (returned, to keep while it plays), Reduce Motion's fade, or nothing.
  static func start(app: AppState, window: NSWindow?, userDataDirectory: URL, heldBack: Bool,
                    arguments: [String] = ProcessInfo.processInfo.arguments) -> SignInIntro? {
    guard let window else { return nil }
    let store = FirstLaunchIntroStore(defaults: app.machineDefaults)
    let capture = SignInIntroCapture(arguments: arguments)
    let setupCompleted = OnboardingStateStore(userDataDirectory: userDataDirectory).load().completed
    let mode = FirstLaunchIntro.mode(
      signedOut: app.requiresSignIn,
      firstLaunch: capture != nil || store.isFirstLaunch(setupCompleted: setupCompleted),
      automated: heldBack || FirstLaunchIntro.isAutomated(arguments: arguments) || AppDelegate.isAutomatedRun
        || AppUpdater.runsTestSuite(arguments: arguments),
      animationsAllowed: AnimationPolicy.app.enabled,
      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || arguments.contains("--intro-reduce-motion"),
      canDrawRipple: MetalDevice.preferred != nil)
    log.notice("first-launch intro: \(String(describing: mode), privacy: .public)")
    switch mode {
    case .none:
      return nil
    case .fade:
      fadeIn(window) { store.markPlayed() }
      return nil
    case .ripple:
      let intro = SignInIntro(app: app, window: window, store: store, capture: capture,
                                  watch: capture == nil ? SignInIntroWatch(arguments: arguments) : nil)
      guard intro.begin() else {
        fadeIn(window) { store.markPlayed() }
        return nil
      }
      return intro
    }
  }

  /// Developer mode's Replay intro (`IntroReplay`): the intro a first launch would play now, over `window`, a card of its
  /// own already sized and placed, before it shows: the glass with the card building on it (returned, to keep while it
  /// plays), Reduce Motion's fade, or the card as it is. Its clock runs at `rate`; Core Animation's moves of it are
  /// `layerStretch` times longer. Nothing is counted as played. `atRest` runs once the card is at rest and the other
  /// windows are back (more than once, it may be: the caller takes the first).
  static func replay(app: AppState, window: NSWindow, rate: Double, layerStretch: Double,
                     atRest: @escaping @MainActor () -> Void) -> SignInIntro? {
    let mode = IntroReplay.mode(animationsAllowed: AnimationPolicy.app.enabled,
                                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                                canDrawRipple: MetalDevice.preferred != nil)
    log.notice("intro replay: \(String(describing: mode), privacy: .public) at \(rate, privacy: .public)")
    switch mode {
    case .none:
      DispatchQueue.main.async { atRest() }
      return nil
    case .fade:
      fadeIn(window, duration: FirstLaunchIntro.fadeDuration * layerStretch, done: atRest)
      return nil
    case .ripple:
      IntroStage.clearAgainForReplay()
      let intro = SignInIntro(app: app, window: window, store: nil, capture: nil, watch: nil, replayRate: rate)
      guard intro.begin() else {
        fadeIn(window, duration: FirstLaunchIntro.fadeDuration * layerStretch, done: atRest)
        return nil
      }
      intro.onFinished = atRest
      return intro
    }
  }

  /// Reduce Motion: the card fades in once shown; `done` once it's in.
  ///
  /// In Core Animation (the app has no `.animator()`): the window goes to full alpha at once and everything it draws,
  /// its frame view (the traffic lights too) and so the content, fades in on that view's layer. WindowServer draws the
  /// shadow from the window, not the layer, so it's off while the card fades and comes back once it's in (it would
  /// otherwise sit round a card still clear).
  private static func fadeIn(_ window: NSWindow, duration: CFTimeInterval = FirstLaunchIntro.fadeDuration,
                             done: @escaping @MainActor () -> Void) {
    guard let view = window.contentView?.superview ?? window.contentView else {
      window.alphaValue = 1
      DispatchQueue.main.async { done() }
      return
    }
    if view.layer == nil { view.wantsLayer = true }
    let shadow = window.hasShadow
    window.hasShadow = false
    view.alphaValue = 0
    window.alphaValue = 1
    DispatchQueue.main.async {
      guard let layer = view.layer else {
        view.alphaValue = 1
        window.hasShadow = shadow
        done()
        return
      }
      CATransaction.begin()
      CATransaction.setCompletionBlock {
        MainActor.assumeIsolated {
          window.hasShadow = shadow
          window.invalidateShadow()
          done()
        }
      }
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 0
      fade.toValue = 1
      fade.duration = duration  // motion: as designed — the first-launch intro (a replay's stretched by Speed)
      // `NSAnimationContext`'s default timing.
      fade.timingFunction = CAMediaTimingFunction(name: .default)
      layer.add(fade, forKey: "dew.signInIntro.fadeIn")
      view.alphaValue = 1
      CATransaction.commit()
    }
  }

  private init(app: AppState, window: NSWindow, store: FirstLaunchIntroStore?, capture: SignInIntroCapture?,
               watch: SignInIntroWatch?, replayRate: Double? = nil) {
    self.app = app
    self.window = window
    self.store = store
    isReplay = replayRate != nil
    rate = replayRate ?? 1
    self.capture = capture
    self.watch = watch
    super.init()
  }

  /// The window see-through while the intro plays, as `MainWindowController` makes it: the desktop picture under the
  /// frame (`RootView`) is left out until the intro ends, but if it was laid before the intro began it made the window
  /// opaque, which would hide the glass's light behind the card. At the end the picture comes back and makes it opaque.
  private func seeThrough() {
    window.isOpaque = false
    window.backgroundColor = .clear
  }

  /// The ring wiping the glass's dew, in the card's points (its speed and edge are in screen heights), for the name's mask
  /// (`IntroNameMask`): set before the card first lays out under the intro. A look without a ring (a shader exported
  /// with no wipe) gets one that has passed everything from the glass's first frame, so the name isn't left hidden.
  private func setRing() {
    guard let ring = GlassIntro.Look.signIn.ring else {
      model.ring = (0, .infinity, 0)
      return
    }
    guard let height = (window.screen ?? NSScreen.main)?.frame.height else { return }
    model.ring = (ring.start, ring.speed * height, ring.soft * height)
  }

  /// The card hidden from its first frame and raised over the glass, which lines up with it (the window is the card by
  /// now: `MainWindowController` sized and placed it) and plays. False without the glass (no Metal).
  private func begin() -> Bool {
    guard let glass = GlassIntro(over: window, look: .signIn, level: Self.glassLevel,
                                 done: { [weak self] in self?.glassDone() }) else { return false }
    glass.rate = rate
    self.glass = glass
    if capture == nil {
      glass.onAside = { [weak self] in
        guard let self, !isFinished else { return }
        IntroStage.slideAside(keeping: [window] + (shadow.map { [$0] } ?? []))
      }
    }
    model.reveal = SignInCardReveal(frame: .hidden)
    model.resume = { [weak self] in self?.resume() }
    setRing()
    app.signInIntroModel = model
    // The card takes the hidden reveal now, before the window first shows: its scope hears of the intro through an
    // observation, run on the run loop's next flush, and a window shown first drew the finished card for a frame
    // (E2E intro/*: 13 of 51 launches, white share 0.93 at 0 s).
    UpdateCycle.shared.flush()
    seeThrough()
    setStoplights(0)
    // The window's own shadow follows its pixels (on while the type is alone on the glass, it traced faint rings around
    // the letters) and switching it on made the card's edge tick: its shadow comes in with its glass, drawn in a window
    // with room around it.
    window.hasShadow = false
    shadow = makeShadowWindow()
    window.level = Self.cardLevel
    // A prompt up already isn't among them: it's a pop-up at the end, as one that comes while it plays.
    windowsAtStart = FirstLaunchIntro.windowsAtStart(Self.otherAppsWindows().map { ($0.number, $0.owner) },
                                                     promptOwners: IntroStage.heldOwners)
    if capture == nil, IntroStage.promptShowing(owners: IntroStage.heldOwners) { holdPromptAtStart() }
    (NSApp as? DewApplication)?.interceptsEvent = { [weak self] event in self?.intercept(event) ?? false }
    observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                       object: nil, queue: .main) { [weak self] note in
      let other = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated { self?.keepFocus(from: other) }
    })
    observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                                                       queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        IntroStage.spaceChanged()
        self?.skip()
      }
    })
    glass.play(limit: IntroTiming.current.rippleEnd + 4) { [weak self] t in
      self?.glassFrame(t) ?? GlassIntro.Follow(sheet: 0, storyTime: t)
    }
    return true
  }

  /// A frame of the glass at `t` (its clock): the card at the same moment; gives the glass's opacity and the story's time.
  private func glassFrame(_ t: CFTimeInterval) -> GlassIntro.Follow {
    if let capture, !captureStarted {
      captureStarted = true
      capture.run(self)
    }
    if capture == nil {
      let now = CACurrentMediaTime()
      if origin == nil { origin = now - t / rate }
      noteFrame(at: now)
    }
    lastClock = t
    watch?.frame(self, clock: t)
    let frame = clock.frame(rippleTime: t)
    if !frame.isFinished { lastRippleTime = frame.rippleTime }
    show(frame)
    return GlassIntro.Follow(sheet: isFinished ? 0 : frame.sheet, storyTime: clock.storyTime(t), holding: frame.holding)
  }

  /// Get started (its button, or Return): the welcome plays on to the sign-in, from now on the glass's clock.
  func resume(at time: CFTimeInterval? = nil) {
    guard !isFinished, clock.resume(at: time ?? lastClock) else { return }
    watch?.resumed(clock: lastClock)
    Self.log.notice("get started at \(String(format: "%.2f", self.lastClock), privacy: .public) s")
  }

  /// The glass is gone: at its end, the card's clock runs on to its rest; before it (no frames came, or a click on it),
  /// straight to the end.
  private func glassDone() {
    glass = nil
    guard !isFinished else { return finished() }
    guard capture == nil else { return }
    guard lastRippleTime >= IntroTiming.current.rippleEnd - 0.1, origin != nil, let view = window.contentView else { return skip() }
    let link = view.displayLink(target: self, selector: #selector(tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick(_ link: CADisplayLink) {
    guard let origin else { return }
    let now = CACurrentMediaTime()
    noteFrame(at: now)
    watch?.frame(self, clock: (now - origin) * rate)
    show(clock.frame(rippleTime: (now - origin) * rate))
  }

  private func noteFrame(at now: CFTimeInterval) {
    if lastFrameAt > 0 {
      intervals.append(now - lastFrameAt)
      if now - lastFrameAt > longestFrame.seconds { longestFrame = (now - lastFrameAt, now - (origin ?? now)) }
    }
    lastFrameAt = now
  }

  /// The frames' pace, for the watch: the longest wait for a frame and the clock's second it ended at, and how many came
  /// late (over a frame and a half at 60 a second).
  fileprivate var framePace: [String: Any] {
    ["longestFrame": longestFrame.seconds, "longestFrameAt": longestFrame.clock, "lateFrames": intervals.filter { $0 > 1.5 / 60 }.count]
  }

  /// `frame` on the card.
  fileprivate func show(_ frame: IntroFrame) {
    guard !frame.isFinished else { return finish(playedThrough: true) }
    // A replay plays over its own card, whoever is signed in.
    guard isReplay || app.requiresSignIn else { return finish() }
    // Until the name starts and the glass comes, nothing on the card changes: no updates (each one redraws it).
    let ringNamesIt = IntroTiming.current.nameByRing > 0 && frame.rippleTime >= (model.ring?.start ?? .infinity)
    if frame.signTime >= 0 || frame.glass > 0 || ringNamesIt || capture != nil {
      model.reveal = SignInCardReveal(frame: frame)
      setStoplights(IntroTiming.current.stoplights(at: frame.signTime))
    }
    frames += 1
    // The window stays see-through for as long as the intro plays, whatever lays itself under the frame meanwhile:
    // looked at on each frame (a flag's read). The desktop picture's view can put the window's solid color back after
    // `seeThrough`, which would leave the card a white box through the whole intro.
    if window.isOpaque {
      if !madeOpaque {
        madeOpaque = true
        Self.log.error("the intro's window was made opaque while it plays: see-through again")
        watch?.event("the window was made opaque: see-through again")
      }
      seeThrough()
    }
    // Told once Get started takes a press (the button over half in, `FirstLaunchIntroClock.resume`), not as the
    // waiting begins: a Return a second early does nothing.
    tellWelcome(frame.holding && frame.welcome > 0.5)
    keepKeys(holding: frame.holding)
  }

  /// What a screen reader is told while the welcome waits: on the card's window, and on the key panel under a password
  /// box (`IntroKeyPanel`).
  fileprivate static let welcomeSays = "Welcome to Dew. Press Return to get started."

  /// The welcome waits for a press, or no longer does: a screen reader is told once as it begins to, and the card's
  /// window (and the key panel, `keepKeys`) says so for as long as it waits. The sign-in's fields, still out of sight
  /// under the intro, say nothing meanwhile (`SignInCard.accessibilityChildren`). Not in a capture.
  private func tellWelcome(_ waits: Bool) {
    guard capture == nil, waits != welcomeTold else { return }
    welcomeTold = waits
    window.setAccessibilityLabel(waits ? Self.welcomeSays : nil)
    guard waits else { return }
    // From the window that has the keys: the key panel's under a password box.
    NSAccessibility.post(element: keyPanel ?? window, notification: .announcementRequested,
                         userInfo: [.announcement: Self.welcomeSays, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  // MARK: The keyboard under a password box

  /// A password or Keychain box (SecurityAgent) under the intro has the keyboard: it takes it as it comes, and kept it
  /// from Dew's asks to be the active app in about one launch in five (the active app's to give since macOS 14; E2E
  /// `intro`, 2026-11-25). Its keys would go to a box nobody sees, so a panel takes them at once, without Dew being
  /// the active app (`IntroKeyPanel`), and they go where the intro's own go: nowhere, but for Get started's, so Return
  /// still continues. Only from a password box: a permission alert gives the focus back when Dew asks
  /// (`keepFocus`), and an app the person went to keeps its keys.
  ///
  /// The panel then keeps the keys for as long as the box is up, till the card is at rest with the box in sight over
  /// it (`releaseIfReady`), Dew in front or not. It is never handed to the card under a box: a panel that goes gives
  /// the keys back to whoever it took them from, so the card read as Dew's key window, Dew the active app, while the
  /// prompt under the intro had the keys again and a Space on Get started was lost (with the panel also taking an
  /// alert's keys: 4 of 53 launches with an alert at 1 s). At rest that giving back is what's wanted: the box has the
  /// keyboard.
  private func takeKeys(from app: NSRunningApplication?) {
    // Till the card is at rest, not only till the intro's last frame: the card stays over a box while the other
    // windows slide back. Not more than ten panels a launch, so nothing is fought over.
    guard let app, !keyboardReleased, capture == nil, keyPanel == nil, panelsUp < 10, !AppActivation.suppressedAtLaunch,
          IntroStage.mayActivate, window.isOnActiveSpace, !NSApp.isHidden, !Self.inFront, Self.isPasswordBox(app) else { return }
    panelsUp += 1
    rekeys = 0
    boxSeenAt = CACurrentMediaTime()
    Self.log.notice("a password box under the intro has the keyboard: a key panel takes the keys")
    watch?.event("key panel up; in front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
    keyPanel = makeKeyPanel()
  }

  /// `app` is macOS's that shows password and Keychain boxes, by its name (it is in front before its window shows:
  /// going by the window left the keys with it, E2E `intro`, 2026-11-25).
  private static func isPasswordBox(_ app: NSRunningApplication) -> Bool {
    guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
    if let name = app.localizedName, IntroStage.passwordOwners.contains(name) { return true }
    if let name = app.executableURL?.lastPathComponent, IntroStage.passwordOwners.contains(name) { return true }
    return false
  }

  /// Each frame (a timer once the frames have ended, till the card is at rest). A box's app in front without the
  /// panel yet (no word of its coming, or one up from the start) gets it here. The panel keeps the keys while the box
  /// is up (made the key window again if it lost that: not more than ten times, 0.3 s apart, so nothing is fought
  /// over), and goes when the box has (answered, or taken away), or when Dew may take nothing more (quitting, hidden,
  /// another Space).
  private func keepKeys(holding: Bool) {
    guard capture == nil else { return }
    guard !AppActivation.suppressedAtLaunch, IntroStage.mayActivate, window.isOnActiveSpace, !NSApp.isHidden else { return dropKeyPanel() }
    guard let keyPanel else {
      if !Self.inFront { takeKeys(from: NSWorkspace.shared.frontmostApplication) }
      return
    }
    let now = CACurrentMediaTime()
    // Is the box still up? A look at the windows three times a second (its app in front counts too: it comes before its window).
    if now - lastBoxLook >= 0.3 {
      lastBoxLook = now
      if NSWorkspace.shared.frontmostApplication.map(Self.isPasswordBox) == true
          || IntroStage.promptShowing(owners: IntroStage.passwordOwners) { boxSeenAt = now }
    }
    if now - boxSeenAt > 0.7 {
      // The box is gone: nothing is left to give the keys back to, and with Dew in front they are the card's.
      watch?.event("the password box is gone")
      // Key: the card, Dew's regular window, with Dew the app in front, taking over from the intro's key panel.
      if Self.inFront, !window.isKeyWindow { window.makeKey() }
      // Dew behind with the welcome waiting: macOS picks who comes forward now, and Return is for Get started.
      if !Self.inFront, holding, !Self.panelOnly { AppActivation.activate(ignoringOtherApps: true) }
      return dropKeyPanel()
    }
    keyPanel.saysGetStarted = welcomeTold
    // Key: the intro's own key panel, up only while a password box under the intro is (`takeKeys`).
    if !keyPanel.isKeyWindow, mayRekey() { keyPanel.makeKey() }
  }

  private func mayRekey() -> Bool {
    let now = CACurrentMediaTime()
    guard now - lastRekey >= 0.3 else { return false }
    guard rekeys < 10 else {
      if rekeys == 10 {
        rekeys += 1
        Self.log.notice("the intro's key window was taken ten times: left as it is")
        watch?.event("re-key cap reached; " + keyWindowNote)
      }
      return false
    }
    rekeys += 1
    lastRekey = now
    return true
  }

  /// Dew is the app in front, by LaunchServices (`PanelKeyboard.systemFront`'s measure): false while the key panel has
  /// the keys under another app, where `NSApp.isActive` reads true, and true as soon as Dew comes forward, where
  /// `NSWorkspace.frontmostApplication` is about 30 ms late.
  private static var inFront: Bool { NSRunningApplication.current.isActive }

  /// Takes the keys while another app is the active one: a non-activating panel may be the key window then. A point of
  /// nothing over the card; its keys reach `intercept` as the card's do.
  private func makeKeyPanel() -> IntroKeyPanel {
    let panel = IntroKeyPanel(contentRect: NSRect(x: window.frame.midX, y: window.frame.midY, width: 1, height: 1),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = false
    panel.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]
    // The card's level (raised while the intro plays).
    panel.level = window.level
    panel.saysGetStarted = welcomeTold
    panel.orderFrontRegardless()
    // Key: the intro's own key panel (`takeKeys`): the keys of a macOS prompt nobody sees, not a popover's.
    panel.makeKey()
    return panel
  }

  private func dropKeyPanel() {
    guard let keyPanel else { return }
    watch?.event("key panel down")
    keyPanel.orderOut(nil)
    self.keyPanel = nil
  }

  /// Which of Dew's windows is the key one, and whether the card may be, for the watch.
  fileprivate var keyWindowNote: String {
    let key = NSApp.keyWindow.map { "\(type(of: $0)) level \($0.level.rawValue)" } ?? "none"
    return "key window: \(key); the card: can be key \(window.canBecomeKey), visible \(window.isVisible), main \(window.isMainWindow), "
      + "sheet \(window.attachedSheet != nil), modal \(NSApp.modalWindow != nil), Dew active \(NSApp.isActive)/\(Self.inFront)"
  }

  /// Who has the keyboard, for the watch: Dew in front with the card the key window, or the key panel the key window.
  fileprivate var keyboardState: [String: Any] {
    ["active": Self.inFront, "cardKey": window.isKeyWindow, "panelKey": keyPanel?.isKeyWindow ?? false,
     "panelUp": keyPanel != nil, "holding": model.reveal.frame.holding]
  }

  fileprivate var clockForCapture: FirstLaunchIntroClock { clock }
  fileprivate var cardWindow: NSWindow { window }
  fileprivate var glassForCapture: GlassIntro? { glass }

  /// Click or Escape advances to Welcome. The press must not also activate Get started.
  private func intercept(_ event: NSEvent) -> Bool {
    guard !isFinished, capture == nil, FirstLaunchIntro.isPress(event.type) else { return false }
    // A replay: ⌘W or ⌘. ends it, ⌘Q quits as ever, and Dew's other shortcuts wait (they'd act on a window under it).
    if isReplay, event.type == .keyDown, event.modifierFlags.contains(.command) {
      let key = event.charactersIgnoringModifiers?.lowercased()
      if key == "q" { return false }
      if key == "w" || key == "." { onReplayEnd() }
      return true
    }
    if event.type == .keyDown, event.modifierFlags.contains(.command) { return false }
    if event.type == .keyDown { watch?.key() }
    let click = event.type == .leftMouseDown
    let escape = event.type == .keyDown && event.keyCode == 53
    if (click || escape), model.reveal.frame.welcome <= 0.5, clock.jumpToWelcome(at: max(0, lastClock)) {
      return true
    }
    // Waiting at the welcome: Get started takes its click (nothing else on the card takes one yet: not its hidden
    // stoplights, nor a drag of its title bar off the glass), and Return, Enter or Space press it.
    if model.reveal.frame.holding {
      if event.type == .leftMouseDown, event.window === window, onGetStarted(event.locationInWindow) { return false }
      if event.type == .keyDown, [36, 76, 49].contains(event.keyCode), !event.isARepeat { resume() }
    }
    return true
  }

  /// `point` (in the window) is on Get started.
  private func onGetStarted(_ point: NSPoint) -> Bool {
    guard let view = window.contentView else { return false }
    let local = view.convert(point, from: nil)
    let fromTop = view.isFlipped ? local.y : view.bounds.height - local.y
    let size = SignInWelcomeButton.size
    return abs(local.x - view.bounds.midX) <= size.width / 2 && abs(fromTop - SignInWelcomeButton.centerY) <= size.height / 2
  }

  func skip() {
    guard !isFinished, capture == nil else { return }
    Self.log.notice("skipped at frame \(self.frames)")
    clock.skip()
    finish()
  }

  /// At rest: the card as it is, at its usual level, taking clicks and keys; the glass, if still there, fades off.
  /// `playedThrough`: the intro reached its end (not skipped, not cut short by a sign-in).
  fileprivate func finish(playedThrough: Bool = false) {
    guard !isFinished else { return }
    isFinished = true
    tellWelcome(false)
    link?.invalidate()
    link = nil
    app.signInIntroModel = nil
    setStoplights(1)
    window.hasShadow = true
    shadow?.orderOut(nil)
    shadow = nil
    (NSApp as? DewApplication)?.interceptsEvent = nil
    // Played to the end, the sign-in card now at rest: only then is it the profile's one intro.
    if playedThrough { store?.markPlayed() }
    // Ordering a normal-level card while Show Desktop is still on can itself exit Show Desktop, racing its flip
    // back. Its exit also restores the previous app's focus/order. Lower and focus the card only after the return.
    IntroStage.slideBack { [self] in
      window.level = .normal
      cardLoweredAt = CACurrentMediaTime()
      releaseIfReady()
    }
    // No frame comes from here on, and the card stays over a prompt while the other windows slide back: till it's at
    // rest the keys are looked after on a timer (a prompt that comes then, or takes the key window back from the panel).
    Task { @MainActor [self] in
      // Longer than the windows can take to come back (a flip not answered for 15 s, 2 s for the desktop, the settle).
      let until = CACurrentMediaTime() + 25
      while !desktopReturned, CACurrentMediaTime() < until {
        try? await Task.sleep(for: .milliseconds(50))
        guard !desktopReturned else { return }
        keepKeys(holding: false)
        releaseIfReady()
      }
      // The windows never came back (a quit drops the wait for them): the panel and the watch for prompts go all the
      // same. Should they come back after all, the focus is still settled then (`releaseIfReady`).
      if !desktopReturned { letGoOfKeys() }
    }
    DispatchQueue.main.async { [window] in window.invalidateShadow() }
    logFrameTimes()
    watch?.finished(self, playedThrough: playedThrough, frames: frames)
    glass?.skip()
    finished()
  }

  /// The card is at rest at its usual level, and nothing of the intro covers a prompt any more (a glass still fading
  /// over the screen, when the intro was cut short, does: a second at most): the prompts are in sight over the card,
  /// the intro lets go of the keys, and the focus is settled, once.
  private func releaseIfReady() {
    guard let cardLoweredAt, !desktopReturned else { return }
    guard glass == nil || CACurrentMediaTime() - cardLoweredAt >= 1 else { return }
    watch?.atRest(keyboardState)
    // Dew in front with the panel the key window (a box is up): the card takes over, so Dew keeps the keyboard should
    // the hand-over to the box not take.
    // Key: the card, Dew's regular window, with Dew the app in front, taking over from the intro's key panel.
    if Self.inFront, keyPanel?.isKeyWindow == true { window.makeKey() }
    letGoOfKeys()
    // Not from a password box that's up: it has the keyboard from here (`followHeldPrompt`).
    let passwordBox = IntroStage.frontPrompt(owners: IntroStage.passwordOwners) != nil
    let takesFocus = window.isVisible && window.isOnActiveSpace && !AppActivation.suppressed && IntroStage.mayActivate && !passwordBox
    if takesFocus {
      AppActivation.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
    }
    // One app gets the focus: the password box's, else the front pop-up's, else Dew.
    let popups = bringPopupsForward(activating: !passwordBox)
    Self.followHeldPrompt(window, overTheWindows: !popups, watch: watch)
    desktopReturned = true
    Self.log.notice("intro handoff: desktop=\(IntroStage.showDesktopOn) key=\(self.window.isKeyWindow) active=\(NSApp.isActive)")
    finished()
  }

  /// The intro takes no more keys: its panel goes, and it no longer hears of other apps coming forward.
  private func letGoOfKeys() {
    keyboardReleased = true
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observers = []
    dropKeyPanel()
  }

  /// A macOS prompt is up as it begins: it stays under the intro. A password box that has the keyboard gets the key
  /// panel (`takeKeys`), and Dew asks to be the active app, once its window is shown (a turn later), as with a prompt
  /// that comes while it plays (`keepFocus`): Return on Get started mustn't answer a prompt nobody sees.
  private func holdPromptAtStart() {
    Self.log.notice("a macOS prompt is up: held under the intro")
    guard !AppActivation.suppressedAtLaunch else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, !isFinished, window.isOnActiveSpace, IntroStage.mayActivate, !Self.inFront else { return }
      takeKeys(from: NSWorkspace.shared.frontmostApplication)
      if !Self.panelOnly { AppActivation.activate(ignoringOtherApps: true) }
    }
  }

  /// Another app took the focus while it plays (a pop-up, such as a macOS permission ask, now under the intro): its keys
  /// would answer the pop-up unseen. A password box's go to the key panel at once (`takeKeys`), since it may not give
  /// the focus back. And Dew asks for the focus back (keys go nowhere again) until the intro is done: a turn later,
  /// only if that app is still the one in front, and only on the card's Space, so a Space change that came with it
  /// ends the intro instead of being pulled back; not more than a few times, so an app that grabs it back each time
  /// doesn't fight it.
  private func keepFocus(from other: NSRunningApplication?) {
    guard !keyboardReleased, capture == nil, !AppActivation.suppressedAtLaunch, let other,
          other.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
    let pid = other.processIdentifier
    // An app the person went to keeps its keys; an alert coming over a box that's up doesn't end the panel's work.
    if Self.isPasswordBox(other) { takeKeys(from: other) } else if other.activationPolicy == .regular { dropKeyPanel() }
    // Once the intro has finished (the windows sliding back), not from a regular app: the other windows' return brings
    // the app that was in front before forward, and the focus is settled at the card's rest. A pop-up that comes then
    // (an alert under the card, still raised) is asked as before.
    guard !Self.panelOnly, !isFinished || other.activationPolicy != .regular else { return }
    let name = other.bundleIdentifier ?? "another app"
    DispatchQueue.main.async { [weak self] in
      guard let self, !keyboardReleased, window.isOnActiveSpace, IntroStage.mayActivate, !NSApp.isHidden, focusTakeBacks < 3,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
      focusTakeBacks += 1
      Self.log.notice("\(name, privacy: .public) took the focus during the intro: taking it back")
      watch?.event("\(name) took the focus: taking it back (\(focusTakeBacks))")
      AppActivation.activate(ignoringOtherApps: true)
    }
  }

  /// A macOS prompt is still up at the end: the card comes in front of the other apps' windows all the same, the prompt
  /// over it (`overTheWindows`: unless pop-ups came, which the card is under already), and a password box has the
  /// keyboard. It is typed into, so Dew, if it is the app in front (it had the keyboard for the
  /// welcome), hands it over. A prompt with only buttons (Gatekeeper's check, a permission alert) gets nothing it didn't
  /// have: a Return meant for Dew mustn't answer it. If the hand-over doesn't take, Dew keeps the keyboard and the box,
  /// in sight, takes a click. The card takes the focus once the prompts are answered, if a prompt's app had the keyboard
  /// till then (within 2 minutes; not from an app the person went to meanwhile, nor if they are in Dew already, or the
  /// card left the Space). Seen on macOS 27 (E2E `intro`, 2026-11-25): the card ended behind another app's window, with no focus after
  /// the answer.
  private static func followHeldPrompt(_ window: NSWindow, overTheWindows: Bool, watch: SignInIntroWatch?) {
    guard !AppActivation.suppressedAtLaunch, IntroStage.mayActivate, window.isVisible, window.isOnActiveSpace,
          let prompt = IntroStage.frontPrompt(owners: IntroStage.heldOwners) else { return }
    if overTheWindows { window.orderFrontRegardless() }
    var handingTo: NSRunningApplication?
    if inFront {
      guard let box = IntroStage.frontPrompt(owners: IntroStage.passwordOwners),
            let owner = NSRunningApplication(processIdentifier: box.pid), !owner.isTerminated,
            owner.activationPolicy != .prohibited else { return }
      log.notice("the intro is done: the keyboard goes to the password box (\(box.owner, privacy: .public))")
      NSApp.yieldActivation(to: owner)
      if owner.activate(from: .current, options: []) {
        watch?.event("end: the keyboard goes to \(box.owner)")
        handingTo = owner
      } else {
        watch?.event("end: the hand-over to \(box.owner) was refused")
      }
    } else {
      log.notice("a macOS prompt is up at the intro's end with Dew behind: the card takes the focus once it's answered")
      watch?.event("end: Dew is behind, \(prompt.owner) up")
    }
    let handed = handingTo
    // A prompt's app has the keyboard (or is being handed it): only then is the focus the card's to take when the
    // prompts go. With the person in Dew or in another app it isn't; a click on the prompt later makes it so again.
    let hadKeyboard = handed != nil || promptHasKeyboard(IntroStage.prompts(owners: IntroStage.heldOwners))
    Task { @MainActor in
      var promptHadKeyboard = hadKeyboard
      if let handed {
        // The hand-over takes a moment; if macOS doesn't make it, Dew keeps the keyboard and the box takes a click.
        let until = CACurrentMediaTime() + 1.5
        while !handed.isActive, CACurrentMediaTime() < until { try? await Task.sleep(for: .milliseconds(50)) }
        if !handed.isActive {
          watch?.event("end: the hand-over didn't take")
          promptHadKeyboard = Self.promptHasKeyboard(IntroStage.prompts(owners: IntroStage.heldOwners))
        }
      }
      let until = CACurrentMediaTime() + 120
      while CACurrentMediaTime() < until {
        try? await Task.sleep(for: .milliseconds(100))
        guard IntroStage.mayActivate, window.isVisible, window.isOnActiveSpace else { return }
        let prompts = IntroStage.prompts(owners: IntroStage.heldOwners)
        if prompts.isEmpty {
          guard promptHadKeyboard, !Self.inFront else { return }
          AppActivation.activate(ignoringOtherApps: true)
          window.makeKeyAndOrderFront(nil)
          log.notice("the macOS prompt is answered: the card has the focus")
          return
        }
        promptHadKeyboard = Self.promptHasKeyboard(prompts)
      }
    }
  }

  /// The app in front is one of `prompts`' (and so not Dew).
  private static func promptHasKeyboard(_ prompts: [(pid: pid_t, owner: String)]) -> Bool {
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    return !inFront && prompts.contains { $0.pid == front }
  }

  /// Done: pop-ups other apps put up while it played (a macOS permission ask, say), under the card till now, come in front
  /// of it, and the front one's app gets the focus. Only they move: with no pop-up the card stays in front of every
  /// window, and an app that merely had the focus for a moment doesn't come over it with its windows. `activating`: the
  /// front one's app gets the focus (not when a password box does). Whether any came.
  private func bringPopupsForward(activating: Bool) -> Bool {
    guard window.isOnActiveSpace, !NSApp.isHidden, IntroStage.mayActivate else { return false }
    // Prompts only (`FirstLaunchIntro.isPopup`): an ordinary app's window that came meanwhile doesn't take the focus.
    let popups = Self.otherAppsWindows().filter { window in
      guard !windowsAtStart.contains(window.number) else { return false }
      let regular = NSRunningApplication(processIdentifier: window.pid)?.activationPolicy == .regular
      return FirstLaunchIntro.isPopup(ownerIsRegularApp: regular, ownerName: window.owner, promptOwners: IntroStage.promptOwners)
    }
    guard let front = popups.first, let lowest = popups.last else {
      // Back at its usual level, the card lands under windows it was over while it played (the app that was in front when
      // Dew opened, say): it stays in front of them.
      if !AppActivation.suppressedAtLaunch { window.orderFront(nil) }
      return false
    }
    Self.log.notice("\(popups.count) pop-up(s) came during the intro (\(Set(popups.compactMap(\.owner)).sorted().joined(separator: ", "), privacy: .public)): in front of the card")
    window.order(.below, relativeTo: lowest.number)
    guard activating, !AppActivation.suppressedAtLaunch, let owner = NSRunningApplication(processIdentifier: front.pid),
          !owner.isTerminated, owner.activationPolicy != .prohibited else { return true }
    // Its activation brings its main window forward too, over the card: the card goes back under the pop-ups once it's in.
    // These hold the intro (its owner lets go of it once it's done) till the observer goes, 2 s at most.
    popupActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
      let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
      MainActor.assumeIsolated {
        guard activated == front.pid else { return }
        self.endPopupActivation()
        self.window.order(.below, relativeTo: lowest.number)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.window.order(.below, relativeTo: lowest.number) }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.endPopupActivation() }
    NSApp.yieldActivation(to: owner)
    owner.activate(from: .current, options: [])
    return true
  }

  private func endPopupActivation() {
    guard let popupActivationObserver else { return }
    NSWorkspace.shared.notificationCenter.removeObserver(popupActivationObserver)
    self.popupActivationObserver = nil
  }

  /// Other apps' windows on screen at the card's usual level (the windows a pop-up can be), front to back.
  private static func otherAppsWindows() -> [(number: Int, pid: pid_t, owner: String?)] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    return list.compactMap { info in
      guard let number = info[kCGWindowNumber as String] as? Int, let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != me,
            info[kCGWindowLayer as String] as? Int == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.width > 10, bounds.height > 10 else { return nil }
      return (number, pid, info[kCGWindowOwnerName as String] as? String)
    }
  }

  /// Once the card is at rest and the glass gone.
  private func finished() {
    guard isFinished, desktopReturned, glass == nil else { return }
    onFinished()
  }

  /// The card's shadow in a window just under it, with room around it, in the card's appearance (`RootView`'s for the
  /// sign-in card: the theme's when Light or Dark, else the Mac's).
  private func makeShadowWindow() -> NSWindow {
    let room = Self.shadowRoom
    let shadow = NSWindow(contentRect: window.frame.insetBy(dx: -room, dy: -room), styleMask: .borderless, backing: .buffered,
                          defer: false)
    shadow.isOpaque = false
    shadow.backgroundColor = .clear
    shadow.hasShadow = false
    shadow.ignoresMouseEvents = true
    shadow.isReleasedWhenClosed = false
    shadow.animationBehavior = .none
    shadow.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]
    let palette = app.palette
    let dark = palette.setting == .dark || (palette.setting != .light && palette.systemIsDark)
    shadow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let view = SignInIntroShadow(model: model, size: window.frame.size, cornerRadius: app.layout.windowCornerRadius)
    view.frame = NSRect(origin: .zero, size: shadow.frame.size)
    view.autoresizingMask = [.width, .height]
    shadow.contentView = view
    shadow.level = Self.shadowLevel
    shadow.orderFrontRegardless()
    return shadow
  }

  /// The window's three buttons, as far in as the card's reveal has them. While they don't show they aren't a screen
  /// reader's either: its press isn't a click, and would close or shrink the card under the intro. On the button's
  /// cell, which is what Accessibility reads. The title bar's own zoom button throughout.
  private func setStoplights(_ alpha: Double) {
    for button in [window.standardWindowButton(.closeButton), window.standardWindowButton(.miniaturizeButton), window.titleBarZoomButton] {
      button?.alphaValue = alpha
      button?.cell?.setAccessibilityElement(alpha > 0)
    }
  }

  private func logFrameTimes() {
    guard !intervals.isEmpty else { return }
    func ms(_ q: Double) -> Double { intervals.sorted()[Int(Double(intervals.count - 1) * q)] * 1000 }
    let fps = Double(intervals.count) / max(intervals.reduce(0, +), 1e-6)
    let late = intervals.filter { $0 > 1.5 / 60 }.count
    let summary = String(format: "%d frames, %.1f fps, frame p50 %.1f / p95 %.1f ms, %d late", frames, fps, ms(0.5), ms(0.95), late)
    Self.log.notice("played \(summary, privacy: .public)")
  }
}

#if DEW_E2E
/// Frame-stepped captures of the intro for checking it against the mock's renders (`--intro-frames=<dir>`, a developer
/// switch; never with automation's switches, which turn the intro off): the clock set to each time of
/// `--intro-frame-times` (ripple seconds, a list "6.5,8.3" for PNG stills, or "from:to:fps" for a JPEG sequence), the
/// card and what's under it captured as the mock did (the app's own windows: no screen recording), then
/// `--intro-frames-quit` quits. `--intro-frames-desktop=<image>`: a picture in a window under the ripple standing in for
/// the desktop, which the capture can't see (as the mock's backdrop). `--intro-resume-at=<t>`: Get started pressed at
/// ripple second `t` (else the welcome waits through every later frame).
@MainActor
final class SignInIntroCapture {
  let directory: URL
  let times: [Double]
  let sequence: Bool
  let quits: Bool
  let desktop: NSImage?
  let resumeAt: Double?

  /// The launch asks for captures (`main.swift` then shows no early window).
  nonisolated static func isRequested(in arguments: [String]) -> Bool {
    arguments.contains { $0.hasPrefix("--intro-frames=") }
  }

  init?(arguments: [String]) {
    func value(_ name: String) -> String? {
      arguments.first { $0.hasPrefix("--\(name)=") }.map { String($0.dropFirst(name.count + 3)) }
    }
    guard let dir = value("intro-frames"), !dir.isEmpty else { return nil }
    directory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    let spec = value("intro-frame-times") ?? "6.5,8.3,8.6,9.0,9.6,10.2"
    let range = spec.split(separator: ":").compactMap { Double($0) }
    if range.count == 3, range[2] > 0 {
      sequence = true
      times = stride(from: range[0], to: range[1], by: 1 / range[2]).map { $0 }
    } else {
      sequence = false
      times = spec.split(separator: ",").compactMap { Double($0) }
    }
    quits = arguments.contains("--intro-frames-quit")
    desktop = value("intro-frames-desktop").flatMap { NSImage(contentsOfFile: ($0 as NSString).expandingTildeInPath) }
    resumeAt = value("intro-resume-at").flatMap(Double.init)
  }

  func run(_ intro: SignInIntro) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let standIn = desktop.flatMap { image in intro.cardWindow.screen.map { standInDesktop(image, on: $0) } }
    Task { @MainActor in
      // Laid out once with everything in place (the glide reads the words' places), then the frames.
      try? await Task.sleep(for: .seconds(2))
      if let resumeAt { intro.resume(at: resumeAt) }
      for (n, time) in times.enumerated() {
        intro.glassForCapture?.step(to: time)
        intro.show(intro.clockForCapture.frame(rippleTime: time))
        try? await Task.sleep(for: .milliseconds(sequence ? 60 : 250))
        let name = sequence ? String(format: "f%04d.jpg", n) : String(format: "t%05.2f.png", time)
        save(intro.cardWindow, to: directory.appendingPathComponent(name))
      }
      SignInIntro.log.notice("captured \(self.times.count) frames into \(self.directory.path, privacy: .public)")
      standIn?.close()
      intro.finish()
      if quits { NSApp.terminate(nil) }
    }
  }

  /// `image` filling the screen, under the ripple's overlay.
  private func standInDesktop(_ image: NSImage, on screen: NSScreen) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: screen.frame.size), styleMask: .borderless, backing: .buffered,
                          defer: false, screen: screen)
    window.isReleasedWhenClosed = false
    window.hasShadow = false
    let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    view.wantsLayer = true
    view.layer?.contents = image
    view.layer?.contentsGravity = .resizeAspectFill
    window.contentView = view
    window.setFrame(screen.frame, display: true)
    window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    window.orderFrontRegardless()
    return window
  }

  private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
  /// `CGWindowListCreateImage` (unavailable in the SDK since macOS 15, still there): this app's own windows need no
  /// screen recording.
  private static let createImage: CreateImage? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
    return unsafeBitCast(symbol, to: CreateImage.self)
  }()

  /// `window` and Dew's windows under it (the ripple's), `margin` points around it: no other app's (no screen recording).
  static func image(around window: NSWindow, margin: CGFloat = 90) -> CGImage? {
    guard let create = createImage, let primary = NSScreen.screens.first else { return nil }
    let frame = window.frame.insetBy(dx: -margin, dy: -margin)
    let rect = CGRect(x: frame.minX, y: primary.frame.height - frame.maxY, width: frame.width, height: frame.height)
    let belowAndIncluding: UInt32 = (1 << 2) | (1 << 3), bestResolution: UInt32 = 1 << 3
    return create(rect, belowAndIncluding, UInt32(window.windowNumber), bestResolution)?.takeRetainedValue()
  }

  /// The 120-point square at the middle of `window`, the window alone with nothing under it: where the intro's mark
  /// first shows.
  static func middleImage(of window: NSWindow) -> CGImage? {
    guard let create = createImage, let primary = NSScreen.screens.first else { return nil }
    let frame = window.frame
    let rect = CGRect(x: frame.midX - 60, y: primary.frame.height - frame.midY - 60, width: 120, height: 120)
    let includingWindow: UInt32 = 1 << 3, bestResolution: UInt32 = 1 << 3
    return create(rect, includingWindow, UInt32(window.windowNumber), bestResolution)?.takeRetainedValue()
  }

  /// The whole of `window`'s screen as it shows, at one pixel a point: every window on it where macOS lets this app see
  /// them (Screen Recording), else Dew's own over the desktop picture.
  static func screenImage(of window: NSWindow) -> CGImage? {
    guard let create = createImage, let primary = NSScreen.screens.first, let frame = (window.screen ?? NSScreen.main)?.frame
    else { return nil }
    let rect = CGRect(x: frame.minX, y: primary.frame.height - frame.maxY, width: frame.width, height: frame.height)
    let onScreenOnly: UInt32 = 1 << 0, nominalResolution: UInt32 = 1 << 4
    return create(rect, onScreenOnly, 0, nominalResolution)?.takeRetainedValue()
  }

  /// The card and the windows under it (the ripple's), 90 points around it.
  private func save(_ window: NSWindow, to url: URL) {
    guard let image = Self.image(around: window),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, (sequence ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, sequence ? [kCGImageDestinationLossyCompressionQuality: 0.94] as CFDictionary : nil)
    CGImageDestinationFinalize(destination)
  }
}
#else
/// A build without the test harness (shipped Release): no frame captures, and their switches aren't read.
@MainActor
final class SignInIntroCapture {
  init?(arguments: [String]) { nil }
  nonisolated static func isRequested(in arguments: [String]) -> Bool { false }
  func run(_ intro: SignInIntro) {}
}
#endif

/// The intro's keys while a macOS prompt's app is the active one (`SignInIntro.takeKeys`): a non-activating panel may be
/// the key window under another app. It isn't one of Dew's keyboard-taking panels (`PanelKeyboard`: popovers, Quick
/// Search, the folder peek, which take the keyboard as the person opens them): nothing shows, and it's up only while a
/// prompt nobody sees would get the keys.
private final class IntroKeyPanel: NSPanel {
  /// The welcome waits: VoiceOver, which follows the key window, has Get started to say here.
  var saysGetStarted = false {
    didSet {
      guard saysGetStarted != oldValue || accessibilityLabel() == nil else { return }
      setAccessibilityLabel(saysGetStarted ? SignInIntro.welcomeSays : "Dew")
    }
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  // Its keys reach the intro before any window (`DewApplication.interceptsEvent`); once the intro has finished, till
  // the card is at rest, they go nowhere, without a beep.
  override func keyDown(with event: NSEvent) {}
  override func keyUp(with event: NSEvent) {}
}

#if DEW_E2E
/// A live run of the intro watched from outside, for the E2E suite `intro` (`--intro-watch=<dir>`, a developer switch,
/// with `--intro` on a dev copy): the intro plays in real time as at any first launch, and the folder gets
/// - `started.json` at the glass's first frame (this process's id, its windows' numbers),
/// - at each quarter second of the intro's clock (NNNN: hundredths of a second), `m<NNNN>.png`: the middle of the card,
///   the card alone (where the mark first shows), and `s<NNNN>.jpg`: the whole screen as it shows, at a pixel a point
///   (other apps' windows only where macOS lets this app see them),
/// - `done.json` when it ends (played to the end or cut short, its frames), and `srest.jpg` 3 s later, the card at rest.
/// `--intro-watch-press=<t>`: Get started pressed at second `t` of the clock (else the welcome waits for a real press).
/// `--intro-watch-quit`: Dew quits 4 s after the end.
/// `--intro-watch-keychain=<service>@<t>`: at second `t` of the clock this app reads that service's generic-password
/// item from a background thread, as the engine reads its "Safe Storage" key: when the item is another app's, macOS
/// asks for the Keychain password on Dew's behalf (the suite's keychain launches). `keychain.json` once it answers.
/// `resumed.json` when Get started takes (its press, a key, or the switch above); `keyboard.json` each quarter second:
/// who has the keyboard (Dew in front, the card or the key panel the key window, the welcome waiting), the keys the
/// intro took, and the longest stretch from the welcome on with the keys nobody's of Dew's; `events.txt`: what the
/// intro did about the focus, a line each.
@MainActor
final class SignInIntroWatch {
  let directory: URL
  let pressAt: Double?
  let quits: Bool
  /// `--intro-watch-no-pictures`: no pictures (a copy under a new bundle id has no Screen Recording grant, and taking
  /// the screen's picture would make macOS ask for one).
  let pictures: Bool
  let keychainAsk: (service: String, at: Double)?
  private var keychainAsked = false
  private var clock = 0.0
  /// When the clock was at 0, by the wall's.
  private var clockStart: Double?
  private var events: [String] = []
  private var keys = 0
  private var welcomeCame = false
  private var keysWith = ""
  private var gapStart: Double?
  private var maxGap = 0.0
  private var restKeyboard: [String: Any]?
  private var lastQuarter = -1
  private var done = false

  init?(arguments: [String]) {
    func value(_ name: String) -> String? {
      arguments.first { $0.hasPrefix("--\(name)=") }.map { String($0.dropFirst(name.count + 3)) }
    }
    guard let dir = value("intro-watch"), !dir.isEmpty else { return nil }
    directory = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    pressAt = value("intro-watch-press").flatMap(Double.init)
    quits = arguments.contains("--intro-watch-quit")
    pictures = !arguments.contains("--intro-watch-no-pictures")
    keychainAsk = value("intro-watch-keychain").flatMap { ask -> (service: String, at: Double)? in
      guard let mark = ask.lastIndex(of: "@"), mark > ask.startIndex, let time = Double(ask[ask.index(after: mark)...]) else { return nil }
      return (service: String(ask[..<mark]), at: time)
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  /// A frame at `clock`: the first one is the start; each quarter second, the picture once this frame is on screen.
  func frame(_ intro: SignInIntro, clock: Double) {
    guard !done, clock >= 0 else { return }
    if lastQuarter < 0 {
      let frame = intro.cardWindow.frame
      write("started.json", ["pid": Int(ProcessInfo.processInfo.processIdentifier), "card": intro.cardWindow.windowNumber,
                             "at": Date().timeIntervalSince1970, "width": Double(frame.width), "height": Double(frame.height)])
    }
    self.clock = clock
    clockStart = Date().timeIntervalSince1970 - clock
    noteKeyboard(intro.keyboardState, clock: clock)
    // Pressed again each frame for a while: it takes only once the button is in (`FirstLaunchIntroClock.resume`).
    if let pressAt, clock >= pressAt, clock < pressAt + 3 { intro.resume() }
    if let keychainAsk, !keychainAsked, clock >= keychainAsk.at {
      keychainAsked = true
      Self.readKeychain(service: keychainAsk.service, into: directory)
    }
    let quarter = Int(clock / 0.25)
    guard quarter > lastQuarter else { return }
    lastQuarter = quarter
    var keyboard = intro.keyboardState
    keyboard["clock"] = clock
    keyboard["keys"] = keys
    keyboard["maxGap"] = maxGap
    write("keyboard.json", keyboard)
    let name = String(format: "%04d.jpg", quarter * 25)
    guard pictures else { return }
    DispatchQueue.main.async { [self] in
      save(SignInIntroCapture.middleImage(of: intro.cardWindow), "m" + name.replacingOccurrences(of: ".jpg", with: ".png"))
      save(SignInIntroCapture.screenImage(of: intro.cardWindow), "s" + name)
    }
  }

  /// Get started took, at `clock`.
  func resumed(clock: Double) {
    write("resumed.json", ["clock": clock, "at": Date().timeIntervalSince1970])
    event("Get started took")
  }

  /// A key the intro took (not a ⌘ shortcut).
  func key() { keys += 1 }

  /// Each frame from the welcome's wait on: who has the keys (a line in `events.txt` when that changes), and the longest
  /// stretch with neither the card (Dew in front) nor the key panel the key window.
  private func noteKeyboard(_ state: [String: Any], clock: Double) {
    if state["holding"] as? Bool == true { welcomeCame = true }
    guard welcomeCame else { return }
    let card = state["active"] as? Bool == true && state["cardKey"] as? Bool == true
    let who = card ? "the card" : state["panelKey"] as? Bool == true ? "the key panel" : "nobody of Dew's"
    if who != keysWith {
      keysWith = who
      event("keys: \(who)")
    }
    if who == "nobody of Dew's" {
      gapStart = gapStart ?? clock
      maxGap = max(maxGap, clock - (gapStart ?? clock))
    } else {
      // A wait for a frame between the loss and this one counts too.
      if let gapStart { maxGap = max(maxGap, clock - gapStart) }
      gapStart = nil
    }
  }

  /// The card is at rest (the other windows are back): who had the keys just before the intro let go of them.
  func atRest(_ state: [String: Any]) {
    restKeyboard = state
    event("at rest; keys till now: \(keysWith.isEmpty ? "the card" : keysWith)")
  }

  /// A line in `events.txt`, at the clock's last frame.
  func event(_ text: String) {
    // The clock's second now (a frame's stamp would hide a wait for one).
    events.append(String(format: "%.2f ", clockStart.map { Date().timeIntervalSince1970 - $0 } ?? clock) + text)
    try? Data(events.joined(separator: "\n").utf8).write(to: directory.appendingPathComponent("events.txt"), options: .atomic)
  }

  func finished(_ intro: SignInIntro, playedThrough: Bool, frames: Int) {
    guard !done else { return }
    done = true
    var report: [String: Any] = ["playedThrough": playedThrough, "frames": frames, "lastQuarter": lastQuarter,
                                 "at": Date().timeIntervalSince1970, "keys": keys, "maxKeyboardGap": maxGap]
    report.merge(intro.framePace) { old, _ in old }
    write("done.json", report)
    Task { @MainActor [self] in
      // From the card's rest (the other windows back, a few seconds on a slow day), not from the last frame.
      let until = Date().addingTimeInterval(10)
      while restKeyboard == nil, Date() < until { try? await Task.sleep(for: .milliseconds(100)) }
      try? await Task.sleep(for: .seconds(restKeyboard == nil ? 0 : 3))
      if pictures { save(SignInIntroCapture.screenImage(of: intro.cardWindow), "srest.jpg") }
      var rest: [String: Any] = ["level": intro.cardWindow.level.rawValue, "visible": intro.cardWindow.isVisible,
                                 "frame": NSStringFromRect(intro.cardWindow.frame),
                                 "key": intro.cardWindow.isKeyWindow, "active": NSApp.isActive, "at": Date().timeIntervalSince1970,
                                 "panelUp": intro.keyboardState["panelUp"] as? Bool ?? false, "atRestSeen": restKeyboard != nil]
      // Just before the intro let go of the keys (nil: the card wasn't at rest yet).
      if let restKeyboard {
        rest["panelKeyAtRest"] = restKeyboard["panelKey"]
        rest["cardKeyAtRest"] = restKeyboard["cardKey"]
        rest["inFrontAtRest"] = restKeyboard["active"]
      }
      write("rest.json", rest)
      event("3 s after the card's rest; " + intro.keyWindowNote)
      try? await Task.sleep(for: .seconds(1))
      if quits { NSApp.terminate(nil) }
    }
  }

  private func write(_ name: String, _ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
    try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
  }

  /// Off the main thread: the read waits for the person's answer (or for this app's end).
  nonisolated private static func readKeychain(service: String, into directory: URL) {
    DispatchQueue.global(qos: .userInitiated).async {
      let asked = Date().timeIntervalSince1970
      let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      let answer: [String: Any] = ["status": Int(status), "asked": asked, "answered": Date().timeIntervalSince1970]
      guard let data = try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys]) else { return }
      try? data.write(to: directory.appendingPathComponent("keychain.json"), options: .atomic)
    }
  }

  private func save(_ image: CGImage?, _ name: String) {
    let url = directory.appendingPathComponent(name)
    let type = name.hasSuffix(".png") ? UTType.png : UTType.jpeg
    guard let image, let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    CGImageDestinationFinalize(destination)
  }
}
#else
/// A build without the test harness (shipped Release): no watched runs (no pictures, files or Keychain reads), and
/// their switches aren't read.
@MainActor
final class SignInIntroWatch {
  init?(arguments: [String]) { nil }
  func frame(_ intro: SignInIntro, clock: Double) {}
  func resumed(clock: Double) {}
  func key() {}
  func atRest(_ state: [String: Any]) {}
  func event(_ text: String) {}
  func finished(_ intro: SignInIntro, playedThrough: Bool, frames: Int) {}
}
#endif
