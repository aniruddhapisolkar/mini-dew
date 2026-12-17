import AppKit
import DewCore

/// The tip strip at the sidebar's foot and in a mini-window (Hints/HintSidebarCard.swift's `SidebarTipCardView`, in
/// AppKit): the strip (`HintStripView`) 11 pt in at the sides and 9 above and below, on the sidebar cards' look
/// (`EmbossedCardBackground`, `EmbossedCard`), as wide as its place. It never times out; its ✓ is "Got it", and
/// `turnOffTips` gives it the right-click and VoiceOver's "Turn off tips". "Tip: <title>" to VoiceOver
/// (`sidebar.tipCard`).
@MainActor
final class SidebarTipCard: NSView {
  let model: HintCardModel
  private let background: EmbossedCard
  private let strip: HintStripView
  private var styleWatch: StateObservation?
  private struct Style: Equatable {
    var background: NSColor
    var accent: NSColor
    var contrast: Bool
  }

  override var isFlipped: Bool { true }

  init(app: AppState, model: HintCardModel, gotIt: @escaping () -> Void, turnOffTips: (() -> Void)? = nil) {
    self.model = model
    background = EmbossedCard(app: app)
    strip = HintStripView(model: model, palette: app.palette, mastered: model.mastered, gotIt: gotIt, turnOffTips: turnOffTips)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(background)
    addSubview(strip)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Tip: \(model.title)")
    setAccessibilityIdentifier("sidebar.tipCard")
    setAccessibilityCustomActions(strip.accessibilityTurnOff)
    ViewAnchors.tag(self, "sidebar.tipCard")
    // Its words' ink (the marked ones in the accent where it reads) follows Magic's colors and Increase contrast: the
    // strip restyles when the palette or the contrast setting changes.
    let palette = app.palette, flags = MaxGlassDisplay.shared
    styleWatch = StateObservation(value: { Style(background: palette.background, accent: palette.accent, contrast: flags.increaseContrast) },
                                 changed: { [weak self] _ in self?.strip.restyle() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Its height at `width`: the strip's at the width inside, and its 9 pt above and below.
  static func height(_ model: HintCardModel, width: CGFloat) -> CGFloat {
    HintStripView.height(model, width: max(0, width - 22)) + 18
  }

  /// The tip was just learned while up: the ✓'s circle fills (`mastered: model.mastered`).
  func setMastered(_ mastered: Bool) {
    strip.check.setMastered(mastered, animated: true)
  }

  override func layout() {
    super.layout()
    background.frame = bounds
    strip.frame = bounds.insetBy(dx: 11, dy: 9)
  }

  // Pointer action: tip-menu
  override func menu(for event: NSEvent) -> NSMenu? { strip.turnOffMenu() }

  // Pointer action: none — a Control-click on the tip opens its menu, as a right-click; other presses go on
  override func mouseDown(with event: NSEvent) {
    if strip.popUpTurnOffMenu(event, in: self) { return }
    super.mouseDown(with: event)
  }
}

/// The card beside a Lazy Search row (Hints/HintSidebarCard.swift's `LazySearchSideTipCard`, in AppKit): Site Search's
/// tip beside the row it's about, Ask Hindsight's beside Hindsight's first row, its tip on its leading edge `tipY` down
/// (the row's middle); or over the bar with no tip (`side` nil) where the window has no room on the right. The strip
/// 244 pt wide, 11 pt in at the sides and 9 above and below, the tip outside that, on the hint card's surface
/// (`HintCardSurface`), its shadow black 18 % r14 6 down. "Tip: <title>" to VoiceOver (`lazySearch.sideTip`); its tip's
/// point is a 2 pt spot for the E2E suites (`lazySearch.sideTipBeak`).
@MainActor
final class LazySearchSideTip: NSView {
  let model: HintCardModel
  private(set) var side: HintCardSide?
  private(set) var tipY: CGFloat
  private let palette: Palette
  private let shadowView = HintLayerView()
  private let shadowLayer = StillLayer()
  private let glassClip = HintLayerView()
  private let glassMask = CAShapeLayer()
  private let glass = MaxGlassView()
  private let veilView = HintLayerView()
  private let veil = CAShapeLayer()
  private let surfaceView = HintLayerView()
  private let surface = StillLayer()
  private let edgeView = HintLayerView()
  private let edge = CAShapeLayer()
  private let edgeClip = CAShapeLayer()
  private let strip: HintStripView
  private let beak = NSView()
  private var increaseContrast = false
  private var reduceTransparency = false
  private var displayFlags: StateObservation?
  /// It has been in a window before.
  private var wasShown = false
  private var paletteWatch: StateObservation?

  private struct PaletteInputs: Equatable {
    var background: NSColor
    var accent: NSColor
    var glassFrame: Bool
    var incognito: Bool
  }

  static let stripWidth: CGFloat = 244
  /// 244 inside, 22 of padding, the tip's 7.
  static let sideWidth: CGFloat = stripWidth + 22 + HintCardMetrics.tipLength

  override var isFlipped: Bool { true }

  private var usesGlass: Bool {
    palette.glassFrame && !reduceTransparency && !MaxGlass.drawsFlat
  }

  init(app: AppState, model: HintCardModel, side: HintCardSide?, tipY: CGFloat, gotIt: @escaping () -> Void,
       turnOffTips: (() -> Void)? = nil) {
    self.model = model
    self.side = side
    self.tipY = tipY
    palette = app.palette
    strip = HintStripView(model: model, palette: app.palette, gotIt: gotIt, turnOffTips: turnOffTips)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    let still: [String: CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
                                     "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    for shapeLayer in [glassMask, veil, edge, edgeClip] { shapeLayer.actions = still }
    shadowView.layer?.addSublayer(shadowLayer)
    glass.outline = .rect(radius: 0, continuous: false)
    glassClip.layer?.mask = glassMask
    glassClip.addSubview(glass)
    veil.fillColor = nil
    veilView.layer?.addSublayer(veil)
    surfaceView.layer?.addSublayer(surface)
    edge.fillColor = nil
    edge.mask = edgeClip
    edgeView.layer?.addSublayer(edge)
    for view in [shadowView, glassClip, veilView, surfaceView, edgeView, strip, beak] as [NSView] { addSubview(view) }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Tip: \(model.title)")
    setAccessibilityIdentifier("lazySearch.sideTip")
    setAccessibilityCustomActions(strip.accessibilityTurnOff)
    ViewAnchors.tag(self, "lazySearch.sideTip")
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Follows Increase contrast, Reduce transparency and the palette, restyling for them, only while in a window: a card
  /// out of one (made and not yet shown, or set aside for its tip coming back by `LazySearchSideTips`) is drawn as it
  /// goes in. Only the strip's Text size observer stays (`DewType.observe`, a Settings change).
  private func watch() {
    let flags = MaxGlassDisplay.shared
    increaseContrast = flags.increaseContrast
    reduceTransparency = flags.reduceTransparency
    displayFlags = StateObservation(value: { [flags.increaseContrast, flags.reduceTransparency] }, changed: { [weak self] _ in
      guard let self else { return }
      self.increaseContrast = flags.increaseContrast
      self.reduceTransparency = flags.reduceTransparency
      self.restyle()
    })
    let observedPalette = palette
    paletteWatch = StateObservation(value: {
      PaletteInputs(background: observedPalette.background, accent: observedPalette.accent,
                    glassFrame: observedPalette.glassFrame, incognito: observedPalette.incognito)
    }, changed: { [weak self] _ in
      guard let self else { return }
      self.restyle()
      self.strip.restyle()
    })
  }

  /// Its size beside a row (`side`) or over the bar, for `model`.
  static func size(_ model: HintCardModel, side: HintCardSide?) -> CGSize {
    CGSize(width: stripWidth + 22 + (side == nil ? 0 : HintCardMetrics.tipLength),
           height: HintStripView.height(model, width: stripWidth) + 18)
  }

  /// Its size: the strip's height, 9 pt above and below; the tip's length beside it.
  var size: CGSize { Self.size(model, side: side) }

  /// Beside the row (`side`, its tip `tipY` down) or over the bar.
  func set(side: HintCardSide?, tipY: CGFloat) {
    guard side != self.side || tipY != self.tipY else { return }
    self.side = side
    self.tipY = tipY
    sync()
  }

  private func sync() {
    if side == .leading {
      ViewAnchors.tag(beak, "lazySearch.sideTipBeak")
    } else {
      ViewAnchors.untag(beak)
    }
    beak.isHidden = side != .leading
    restyle()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    restyle()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else {
      displayFlags = nil
      paletteWatch = nil
      return
    }
    if paletteWatch == nil {
      // Back from being set aside: the palette may have changed meanwhile (a new card's strip is drawn as it's made).
      if wasShown { strip.restyle() }
      wasShown = true
      watch()
    }
    restyle()
  }

  /// In a window only, at its scale and in its look: out of one (made, its place changed while set aside) it waits
  /// for `viewDidMoveToWindow`, so a card is drawn once as it goes in.
  private func restyle() {
    guard window != nil else { return }
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let size = self.size
    let cardRect = CGRect(origin: .zero, size: size)
    let shape = HintCardShape(side: side, tip: side == nil ? nil : .centered(tipY))
    let outlinePath = shape.path(in: cardRect)
    let liveGlass = usesGlass
    let alpha: Double = liveGlass
      ? (palette.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark))
      : 1.0
    let fill = palette.background.opacity(alpha).cgColor(in: appearance)
    let lightHairline: CGColor? = (!liveGlass && !dark) ? NSColor.labelColor.opacity(0.3).cgColor(in: appearance) : nil
    let contrastLook = liveGlass && MaxGlassRimView.drawsNow
      ? MaxGlassContrastLook.make(increase: increaseContrast, dark: dark, reduceTransparency: reduceTransparency)
      : nil
    let shadowReach = HintCardShadowMetrics.reach
    let shadowCanvas = CGSize(width: size.width + 2 * shadowReach, height: size.height + 2 * shadowReach)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shadowView.frame = cardRect
    if let shadowImage = HintArt.sideTipShadow(size: size, shape: shape, scale: scale) {
      shadowLayer.contents = shadowImage
      shadowLayer.contentsScale = scale
    }
    shadowLayer.frame = CGRect(x: -shadowReach, y: -shadowReach, width: shadowCanvas.width, height: shadowCanvas.height)
    glassClip.isHidden = !liveGlass
    if liveGlass {
      glassClip.frame = cardRect
      glassMask.frame = cardRect
      glassMask.path = outlinePath
      glass.frame = cardRect
      glass.dark = dark
    }
    veilView.frame = cardRect
    veil.frame = cardRect
    veil.path = outlinePath
    veil.fillColor = contrastLook?.veil
    veil.isHidden = contrastLook?.veil == nil
    surfaceView.frame = cardRect
    if let image = HintArt.surface(size: size, shape: shape, fill: fill, dark: dark, scale: scale, lightHairline: lightHairline) {
      surface.contents = image
      surface.contentsScale = scale
    }
    let reach = HintArt.surfaceReach
    surface.frame = CGRect(x: -reach, y: -reach, width: size.width + 2 * reach, height: size.height + 2 * reach)
    edgeView.frame = cardRect
    edge.frame = cardRect
    edgeClip.frame = cardRect
    edge.path = outlinePath
    edgeClip.path = outlinePath
    edge.isHidden = contrastLook == nil
    if let contrastLook {
      edge.strokeColor = contrastLook.edge
      edge.lineWidth = contrastLook.edgeWidth * 2
    }
    CATransaction.commit()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let lead = side == .leading ? HintCardMetrics.tipLength : 0
    strip.frame = CGRect(x: lead + 11, y: 9, width: Self.stripWidth, height: max(0, bounds.height - 18))
    beak.frame = CGRect(x: 0, y: max(0, tipY - 1), width: 2, height: 2)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local) else { return nil }
    return super.hitTest(point) ?? self
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: tip-menu
  override func menu(for event: NSEvent) -> NSMenu? { strip.turnOffMenu() }

  // Pointer action: none — a Control-click on the tip opens its menu, as a right-click; other presses go on
  override func mouseDown(with event: NSEvent) {
    if strip.popUpTurnOffMenu(event, in: self) { return }
    super.mouseDown(with: event)
  }
}
