import AppKit
import DewCore

/// A notch hanging from the window's top edge, like a MacBook's, made of the window frame itself: the frame's desktop
/// picture (`MaxGlassFrameUnderlay`) under the theme's frame fill at the frame's glass opacity, or that fill solid when
/// the frame is solid or its picture can't show. It fills the window's top-left corner, curves into the top edge on its
/// right and into the page's left edge below, and its bottom-right corner is continuous. The bar stays laid out even when its segments are hidden, so
/// revealing it never changes the page's frame.
@MainActor
final class StoplightIsland: NSView {
  private let app: AppState
  private let lights: TrafficLights
  private let openFrame: CGRect
  /// The notch's shape: everything in it is cut to the notch path.
  /// Flipped, as the notch path is: top-down.
  private let body = FlippedView()
  private let cut = StillShapeLayer()
  /// The frame's fill, as big as the window and placed where the window's is, so a gradient lines up with the frame's.
  private let fill = GlassFillView()
  /// The frame's desktop picture under the fill, for a glass frame.
  private let underlay = MaxGlassFrameUnderlay()
  private var look = FrameBackground.Look()
  private var lookObservation: StateObservation?
  private static let shadowBlur: CGFloat = 8
  private static let shadowDrop: CGFloat = 6
  private static let shadowReach = shadowDrop + 3 * shadowBlur
  private let shadowHost = StillLayer()
  private let shadowFade = StillGradientLayer()
  private let dropShadow = StillLayer()
  private let shadowCut = StillShapeLayer()
  private let fade = OpacityTransition()
  private var pending: Task<Void, Never>?
  private var observation: StateObservation?

  init(app: AppState, lights: TrafficLights) {
    self.app = app
    self.lights = lights
    let size = lights.intrinsicContentSize
    let padding = Metrics.appMargin
    let center = (Metrics.topBarHeight + Metrics.appMargin) / 2 - Metrics.topBarRowLift
    // A little above the row's center, so the notch stays short.
    let lightsTop = center - size.height / 2 - Self.lift
    // From the window's left edge, so the page's corner never peeks out beside it, to a flare past the lights; and from
    // the top edge down to the lights' padding below them, plus the curve into the page's left edge.
    let flare = Self.flare
    openFrame = CGRect(x: 0, y: 0, width: TopBar.stoplightsInset + size.width + padding + flare,
                       height: lightsTop + size.height + padding + flare)
    super.init(frame: openFrame)
    wantsLayer = true
    isHidden = true
    // Design exception C4, G13, G2: a notch in the window frame's own fill, attached to the edge as part of the frame, so
    // no glass levels of its own, no rim light and only a drop shadow under it (2026-12-14).
    clipsToBounds = false
    dropShadow.shadowColor = NSColor.black.cgColor
    dropShadow.shadowRadius = Self.shadowBlur
    dropShadow.shadowOffset = .zero
    shadowCut.fillRule = .evenOdd
    dropShadow.mask = shadowCut
    shadowHost.addSublayer(dropShadow)
    // Fade the shadow alone. The glass and the frame fill keep their own colors right to the edge.
    shadowFade.startPoint = CGPoint(x: 0.5, y: 0)
    shadowFade.endPoint = CGPoint(x: 0.5, y: 1)
    let alphas: [CGFloat] = [0, 1, 1, 0.85, 0]
    shadowFade.colors = alphas.map { NSColor.black.withAlphaComponent($0).cgColor }
    shadowHost.mask = shadowFade
    layer?.addSublayer(shadowHost)
    body.wantsLayer = true
    body.layer?.mask = cut
    fill.wantsLayer = true
    underlay.onShowingChange = { [weak self] _ in self?.needsLayout = true }
    body.addSubview(underlay)
    body.addSubview(fill)
    addSubview(body)
    lights.zoomActive = false
    lights.isHidden = false
    lights.frame = CGRect(origin: CGPoint(x: TopBar.stoplightsInset, y: lightsTop), size: size)
    addSubview(lights)
    look = FrameBackground.Look(app.palette)
    arrange()
    lookObservation = StateObservation(value: { [weak self] in self.map { FrameBackground.Look($0.app.palette) } ?? .init() },
                                       onChange: { [weak self] next, _ in
      guard let self else { return }
      self.look = next
      self.arrange()
      self.needsLayout = true
    })
    observation = StateObservation(value: { [weak self] in self?.canReveal == true }, onChange: { [weak self] allowed, _ in
      if !allowed { self?.dismiss() }
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var isOpen: Bool { fade.isShown(self) }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func layout() {
    super.layout()
    let path = Self.notch(in: bounds)
    body.frame = bounds
    cut.frame = body.bounds
    cut.path = path
    layOutFill()
    layOutShadow(outside: path)
  }

  private func layOutShadow(outside path: CGPath) {
    // Pad the mask on every side so its rectangle is past the visible blur.
    let canvas = bounds.insetBy(dx: -Self.shadowReach, dy: -Self.shadowReach)
    shadowHost.frame = canvas
    dropShadow.frame = shadowHost.bounds
    let outside = CGMutablePath()
    outside.addRect(shadowHost.bounds)
    outside.addPath(path, transform: CGAffineTransform(translationX: -canvas.minX, y: -canvas.minY))
    shadowCut.frame = dropShadow.bounds
    shadowCut.path = outside

    // Just the foot casts the shadow. Its ends stop one blur radius short of the notch's sides.
    // The left end starts past the curve into the page's edge, so no shadow falls on the frame's margin.
    let depth: CGFloat = 12
    let bottom = bounds.maxY - Self.flare - canvas.minY
    let left = bounds.minX - canvas.minX + 2 * Self.flare + Self.shadowBlur
    let right = bounds.maxX - canvas.minX - Self.flare - Self.shadowBlur
    let foot = CGRect(x: left, y: bottom - depth, width: right - left, height: depth + Self.shadowDrop)
    dropShadow.shadowPath = Shapes.continuous(foot, radius: Metrics.tabRowCornerRadius - Self.shadowBlur)
    dropShadow.shadowOpacity = ColorMath.isDark(effectiveAppearance) ? 0.6 : 0.5

    // Full strength from the bottom edge down, clear at both ends of the mask.
    let height = depth + Self.shadowReach
    shadowFade.frame = CGRect(x: 0, y: foot.minY, width: shadowHost.bounds.width, height: height)
    let stops: [CGFloat] = [0, depth, depth + 2, depth + Self.shadowDrop, height]
    shadowFade.locations = stops.map { NSNumber(value: Double($0 / height)) }
  }

  /// The frame's picture under the fill when the frame is glass, and the theme's gradient and grain on the fill: on a
  /// change of the palette or the appearance, as the frame does.
  private func arrange() {
    underlay.active = look.glassFrame
    ThemeFrameFill.apply(app.palette, to: fill.layer, appearance: effectiveAppearance)
  }

  /// The fill at the window's size, its top-left corner on the window's (so a gradient and grain line up with the
  /// frame's), one cut with the picture under it.
  private func layOutFill() {
    let size = window?.contentView?.bounds.size ?? bounds.size
    let appearance = effectiveAppearance
    underlay.frame = body.bounds
    underlay.setShape(CGPath(rect: underlay.bounds, transform: nil))
    let overPicture = look.glassFrame && underlay.isShowing && MaxGlassFrameUnderlay.canShow(in: window)
    fill.frame = CGRect(origin: CGPoint(x: -openFrame.minX, y: -openFrame.minY), size: size)
    fill.alphaValue = overPicture ? (ColorMath.isDark(appearance) ? look.darkFill : look.lightFill) : 1
    fill.layer?.backgroundColor = look.background.cgColor(in: appearance)
    if let layer = fill.layer { ThemeFrameFill.fit(layer) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { arrange(); needsLayout = true }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    arrange()
    needsLayout = true
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard isOpen else { return nil }
    return Self.notch(in: bounds).contains(convert(point, from: superview)) ? super.hitTest(point) : nil
  }

  /// How far above the top bar row's center the lights sit, which shortens the notch by as much.
  static let lift = Metrics.appMargin * 3 / 4

  /// How far each side curves out into the top edge.
  static let flare = Metrics.appMargin

  /// The notch in `rect` (flipped, y down), a corner piece of the frame: its left side is the frame's left margin, its
  /// body stops `flare` short of the right side and of the bottom with a continuous corner at the small card radius,
  /// and concave quarter curves join it to the top edge on the right and to the page's left edge at the bottom.
  static func notch(in rect: CGRect) -> CGPath {
    let radius = Metrics.tabRowCornerRadius
    let bottom = rect.maxY - flare
    let body = Shapes.continuous(CGRect(x: rect.minX + flare, y: rect.minY - radius,
                                        width: rect.width - 2 * flare, height: bottom - rect.minY + radius), radius: radius)
      .intersection(CGPath(rect: rect, transform: nil))
      .union(CGPath(rect: CGRect(x: rect.minX, y: rect.minY, width: flare + radius, height: bottom - rect.minY),
                    transform: nil))
    let top = CGPath(rect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: flare), transform: nil)
      .subtracting(CGPath(ellipseIn: CGRect(x: rect.maxX - flare, y: rect.minY, width: 2 * flare, height: 2 * flare),
                          transform: nil))
    let foot = CGPath(rect: CGRect(x: rect.minX, y: bottom, width: 2 * flare, height: flare), transform: nil)
      .subtracting(CGPath(ellipseIn: CGRect(x: rect.minX + flare, y: bottom, width: 2 * flare, height: 2 * flare),
                          transform: nil))
    return body.union(top).union(foot)
  }

  override func accessibilityChildren() -> [Any]? { isOpen ? super.accessibilityChildren() : [] }

  private var canReveal: Bool {
    app.isKeyWindow && !app.isAnyModalShowing && app.onboarding == nil && app.signInIntro == nil
      && (app.backend == nil || !app.requiresSignIn) && !app.sidebar.isDragging && !app.layout.isDraggingSidebarItem
      && app.stoplightPlacement == .island
  }

  /// Window coordinates from the top left. Either edge near the rounded corner opens it.
  /// Once open the entire trip from the corner to any of the three buttons keeps it open.
  func track(_ point: CGPoint, canOpen: Bool) {
    let shown = isOpen
    let inside = point.x >= 0 && point.y >= 0
    let corner = max(point.x, point.y) <= 32 && min(point.x, point.y) <= Metrics.appMargin
    let over = point.x <= openFrame.maxX && point.y <= openFrame.maxY
    let wantsOpen = inside && (shown ? over : corner)
    guard wantsOpen != shown else {
      pending?.cancel()
      pending = nil
      return
    }
    guard pending == nil, shown || (canOpen && canReveal) else { return }
    pending = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(shown ? 100 : 50)) } catch { return }
      // Into the fig light's window menu: macOS draws it in a window of its own over ours, so the pointer left the
      // window. Kept open while that menu is up (or it would go with its button); where the pointer is decides after.
      while shown, Self.windowMenuShown() {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
      guard let self, !Task.isCancelled else { return }
      self.pending = nil
      self.show(wantsOpen && self.canReveal && self.window?.isKeyWindow == true)
    }
  }

  /// macOS's window menu from the fig light: a window of ThemeWidgetControlViewService's at the pop-up menus' level.
  private static func windowMenuShown() -> Bool {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).contains {
      ($0[kCGWindowOwnerName as String] as? String) == "ThemeWidgetControlViewService"
        && ($0[kCGWindowLayer as String] as? Int ?? 0) >= NSWindow.Level.popUpMenu.rawValue
    }
  }

  func dismiss() {
    pending?.cancel()
    pending = nil
    guard isOpen else { return }
    lights.zoomActive = false
    fade.show(self, false, animation: nil)
    app.updateMouseShield()
  }

  private func show(_ on: Bool) {
    guard on != isOpen else { return }
    let motion = AnimationPolicy.app(Motion.reduceMotion ? .easeInOut(duration: 0.15) : .fastSnap)
    // Up behind the top edge, shadow and all.
    let closed = openFrame.offsetBy(dx: 0, dy: -openFrame.maxY - Self.shadowReach)
    if isHidden { LayerMotion.set(self, frame: Motion.reduceMotion ? openFrame : closed, animation: nil) }
    if on { layOutFill() }
    lights.zoomActive = on
    fade.show(self, on, animation: motion)
    LayerMotion.set(self, frame: on || Motion.reduceMotion ? openFrame : closed, animation: motion)
    app.updateMouseShield()
  }
}
