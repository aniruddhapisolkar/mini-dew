import AppKit
import DewCore

extension NSView {
  /// This view is the fig light's system zoom button or inside it: a title-bar strip that holds its window unmovable
  /// (`TopBar`, the mini-window's header) lets it go here, or macOS's window menu shows only Full Screen.
  var isInNativeZoomButton: Bool { sequence(first: self, next: \.superview).contains { $0 is NativeZoomButtonNSView } }
}

/// The window's stoplights (TrafficLightsView.swift, in Core Animation): raspberry close, mandarin minimize, fig full
/// screen, sized and spaced as macOS draws its own (`Metrics.stoplightSize`, `stoplightSpacing`). Each light: its color
/// as glass, as macOS 27 draws its own (`StoplightGlass`; colorless glass in a window that isn't key), and its glyph (SF Rounded, heavy) in dark ink (`StoplightGlyph.ink`), all three shown
/// while the pointer is on any light or the gaps between them (0.1 s ease in out), as macOS's own stoplights. The fig light is the system's own zoom button under a veil (`NativeZoomButtonNSView`), so its
/// hover menu (tiling, full screen) is macOS's.
@MainActor
final class TrafficLights: NSView {
  private let app: AppState
  private var lights: [Light] = []
  private var observation: StateObservation?
  /// The lights under the pointer (the fig light's from its system zoom button, which its own tracking reports).
  private var hoveredLights = Set<ObjectIdentifier>()
  /// The pointer over the group's shape, the gaps included (its own tracking area).
  private var groupHovered = false
  private var groupTracking: NSTrackingArea?

  /// Colorless glass while this is false (the window isn't key); the main window's by default.
  private let isKey: () -> Bool
  /// The main window's lights go colorless and back on RootView's `animationWrapper(.easeInOut(duration: 0.2), value:
  /// isKeyWindow)`; a mini-window's change at once (`MiniWindowTrafficLights` has no animation).
  private var animatesKey = false

  /// The main window's lights.
  convenience init(app: AppState) {
    self.init(app: app, prefix: "topbar", isKey: { [weak app] in app?.isKeyWindow ?? true }, close: { [weak app] in
      guard let app else { return }
      app.services.windows.close(app)
    }, minimize: { [weak app] in (app?.window ?? NSApp.keyWindow)?.miniaturize(nil) })
    animatesKey = true
    // A modal's backdrop and onboarding cover the whole window, stoplights included (a mini-window's modal covers only
    // its page). Under onboarding the fig light stops being macOS's zoom button (`.nativeZoomButtonActive(app.onboarding
    // == nil)`: taken away); behind a modal the button stays, hidden and disabled (`.nativeZoomButtonShown(
    // !app.isAnyModalShowing)`): modals come and go all the time (⌘T, ⌘K, Esc).
    let covered: @MainActor () -> Cover = { [weak app] in
      guard let app else { return Cover() }
      return Cover(modal: app.isAnyModalShowing, onboarding: app.onboarding != nil)
    }
    cover = covered()
    coverObservation = StateObservation(value: covered, changed: { [weak self] _ in
      guard let self else { return }
      self.cover = covered()
      self.updateZoom()
    })
    updateZoom()
  }

  /// The fig light is macOS's zoom button while its host has it live (`nativeZoomButtonActive`: the top bar's left segment
  /// shown and not under the floating panel, the panel's header not leaving) and nothing covers the window.
  var zoomActive = true { didSet { if zoomActive != oldValue { updateZoom() } } }
  private struct Cover: Equatable { var modal = false, onboarding = false }
  private var cover = Cover()
  private var coverObservation: StateObservation?

  private func updateZoom() {
    let active = zoomActive && !cover.onboarding && !isHidden
    for light in lights { light.setZoom(active: active, shown: !cover.modal) }
  }

  /// Hidden by its host in full screen (the title bar's own stoplights show there): the top bar, the panel's header and
  /// a mini-window's header hide the stoplights, the fig light's system button going with them, and a new one comes
  /// back out of full screen. A system zoom button kept hidden through full screen and shown again opened no window
  /// menu on hover (ui/window full screen, the fig light's hover, after a full-screen round).
  /// Hidden, the group and its lights get no exit: their hover ends here, so the glyphs don't come back lit out of full
  /// screen. Shown again under a still pointer, the lights report it (deferred, after the layout that places them).
  override var isHidden: Bool {
    didSet {
      guard isHidden != oldValue else { return }
      if isHidden {
        groupHovered = false
        hoveredLights.removeAll()
        for light in lights { light.endHover() }
        updateGlyphs()
      } else {
        for light in lights { light.reportHoverUnderPointer() }
      }
      updateZoom()
    }
  }

  /// Lights acting on another window (a mini-window's: `MiniWindowTrafficLights`).
  init(app: AppState, prefix: String, isKey: @escaping () -> Bool, close: @escaping () -> Void, minimize: @escaping () -> Void) {
    self.app = app
    self.isKey = isKey
    super.init(frame: .zero)
    wantsLayer = true
    lights = [
      Light(color: .accentComplement, symbol: "multiply", label: "Close", identifier: "\(prefix).trafficLights.close", action: close),
      Light(color: Swatch.mandarin, symbol: "minus", label: "Minimize", identifier: "\(prefix).trafficLights.minimize", action: minimize),
      Light(color: .accentSide, symbol: "arrow.up.backward.and.arrow.down.forward", label: nil,
            identifier: "\(prefix).trafficLights.fullScreen", action: nil),
    ]
    for light in lights {
      addSubview(light)
      light.onHover = { [weak self, weak light] inside in
        guard let self, let light else { return }
        if inside { self.hoveredLights.insert(ObjectIdentifier(light)) } else { self.hoveredLights.remove(ObjectIdentifier(light)) }
        self.updateGlyphs()
      }
    }
    // Value-compared: a write that leaves the window's key state as it was doesn't restyle the lights.
    observation = StateObservation(value: { [weak self] in self?.isKey() ?? true }, changed: { [weak self] _ in
      self?.updateKey()
    })
    updateKey()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func updateGlyphs() {
    let shown = (groupHovered || !hoveredLights.isEmpty) && !app.sidebar.isDragging
    for light in lights { light.setHovered(shown) }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let groupTracking { removeTrackingArea(groupTracking) }
    // Pointer action: none — the lights' glyphs
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    groupTracking = area
  }

  // Pointer action: none — the lights' glyphs
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    groupHovered = true
    updateGlyphs()
  }

  // Pointer action: none — the lights' glyphs
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    groupHovered = false
    updateGlyphs()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // Gone or moved: no exit comes.
    if groupHovered {
      groupHovered = false
      updateGlyphs()
    }
  }

  // `.contentShape(RoundedRectangle(cornerRadius: (stoplightSize + 10) / 2))`: the gaps between the lights are theirs, so
  // a click or double-click there neither drags nor zooms the window; outside that rounded shape the pointer passes on.
  override var mouseDownCanMoveWindow: Bool { false }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point) else { return nil }
    guard hit === self else { return hit }
    let local = convert(point, from: superview)
    // The corners clamped to half the shorter side, as a rounded rectangle's are (a capsule here).
    let radius = min((Metrics.stoplightSize + 10) / 2, min(bounds.width, bounds.height) / 2)
    return CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil).contains(local) ? self : nil
  }

  // Pointer action: none — the lights take their clicks
  override func mouseDown(with event: NSEvent) {}

  override var intrinsicContentSize: NSSize {
    let size = Metrics.stoplightSize
    return NSSize(width: 3 * size + 2 * Metrics.stoplightSpacing, height: size)
  }

  override func layout() {
    super.layout()
    let size = Metrics.stoplightSize
    for (i, light) in lights.enumerated() {
      light.frame = CGRect(x: CGFloat(i) * (size + Metrics.stoplightSpacing), y: (bounds.height - size) / 2, width: size, height: size)
    }
  }

  private func updateKey() {
    let motion = animatesKey ? AnimationPolicy.app(.easeInOut(duration: 0.2)) : nil
    for light in lights where light.isKey != isKey() {
      light.keyMotion = motion
      light.isKey = isKey()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    for light in lights { light.needsLayout = true }
  }

  /// One light: its two glass pictures, its glyph; a button, or the veiled system zoom button.
  final class Light: TopBarTrackingNSView {
    /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
    override func isAccessibilityEnabled() -> Bool { true }
    private let color: NSColor
    private let symbol: String
    private let action: (() -> Void)?
    /// The light's glass pictures (`StoplightGlass`), with room round them for the shadow: in its color, and colorless
    /// under it for a window that isn't key.
    private let face = StillLayer()
    private let faceAway = StillLayer()
    private let glyph = StillLayer()
    /// The system zoom button while it's in the light (the fig light only); made again each time it comes back.
    private var zoom: NativeZoomButtonNSView?
    /// This light is the fig light: it carries the system zoom button while it may act as one.
    private let isZoom: Bool
    var isKey = true { didSet { if isKey != oldValue { needsLayout = true } } }
    /// The curve the next layout's colors run on (the window becoming key or not), nil otherwise.
    var keyMotion: Animation?
    private var shown = false

    init(color: NSColor, symbol: String, label: String?, identifier: String, action: (() -> Void)?) {
      self.color = color
      self.symbol = symbol
      self.action = action
      isZoom = action == nil
      zoom = action == nil ? NativeZoomButtonNSView() : nil
      super.init(frame: .zero)
      wantsLayer = true
      for sublayer in [faceAway, face, glyph] {
        sublayer.actions = ["contents": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(),
                            "backgroundColor": NSNull(), "borderColor": NSNull(), "cornerRadius": NSNull(),
                            "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(sublayer)
      }
      glyph.opacity = 0
      // Key, as `isKey` starts: a key change before the first layout then has nothing to fade.
      faceAway.opacity = 0
      if let zoom {
        zoom.onHover = { [weak self] inside in self?.zoomHovered(inside) }
        addSubview(zoom)
        setAccessibilityElement(false)
      } else {
        // A plain view isn't in the accessibility tree until it says it's an element: VoiceOver finds and presses it.
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label ?? "")
        // Close and minimize are Dew's own buttons: the pointing hand (zoom is the native one).
        Pointer.button(self)
      }
      setAccessibilityIdentifier(identifier)
      ViewAnchors.tag(self, identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Out of the tree while it isn't drawn (hidden or faded out).
    override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) }

    override func layout() {
      super.layout()
      let size = bounds.size
      let appearance = effectiveAppearance
      let motion = keyMotion
      keyMotion = nil
      let scale = window?.backingScaleFactor ?? 2
      // Both glass pictures, the light in its color over the colorless one; the window's key change fades one into the
      // other by their opacities, so a change back halfway turns round from what shows (a picture can't be blended
      // halfway: swapped, the fade restarted from one whole picture).
      let dark = ColorMath.isDark(appearance)
      for (layer, tint) in [(face, color.cgColor(in: appearance) as CGColor?), (faceAway, nil)] {
        layer.frame = bounds.insetBy(dx: -StoplightGlass.margin, dy: -StoplightGlass.margin)
        layer.contentsScale = scale
        layer.contents = size.width > 0 ? StoplightGlass.image(color: tint, diameter: size.width, dark: dark, scale: scale) : nil
      }
      LayerMotion.set(face, "opacity", to: isKey ? 1 : 0, animation: motion)
      LayerMotion.set(faceAway, "opacity", to: isKey ? 0 : 1, animation: motion)
      // The glyph's ink fits a box half the light (the minus √2 times that, as wide as the others' diagonal), centered on
      // it: the symbol drawn at the size that fits, at its own pixels (a 12 pt bitmap shrunk into the box came out soft,
      // and fitting the image rather than its ink drew the × small inside its margins).
      let box = symbol == "minus" ? (size.width / 2) * 2.squareRoot() : size.width / 2
      let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .heavy, scale: .medium)
      if let reference = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config),
         let ink = IconGlyph.inkBounds(reference, key: "stoplight|\(symbol)", appearance: appearance), ink.width > 0, ink.height > 0 {
        let pointSize = 12 * min(box / ink.width, box / ink.height)
        // The ink's middle in the bitmap actually drawn, in its own pixels: AppKit doesn't scale a symbol's margins with
        // its size, so the 12 pt image's middle, scaled, put the − a pixel high at 2x (macOS 27.2.1), and an ink box
        // measured on a finer render of the image still put the × and arrows a pixel off at 2x.
        if let image = SymbolImages.image(symbol, pointSize: pointSize, weight: .heavy, color: StoplightGlyph.ink, appearance: appearance,
                                          scale: scale),
           let drawnInk = IconGlyph.inkPixels(image.image) {
          image.apply(to: glyph)
          // The bitmap at its own pixels, so it isn't stretched by a fraction of one; the ink's middle (y down in the
          // image) on the light's.
          let pixels = CGSize(width: CGFloat(image.image.width) / scale, height: CGFloat(image.image.height) / scale)
          let inkMid = CGPoint(x: drawnInk.midX / scale, y: drawnInk.midY / scale)
          glyph.frame = Pixel.origin(CGRect(origin: CGPoint(x: size.width / 2 - inkMid.x, y: size.height / 2 - inkMid.y), size: pixels), scale: scale)
        }
      }
      zoom?.frame = bounds
    }

    /// The system zoom button: taken away while not `active` (its host's switch, onboarding, the lights hidden in full
    /// screen), and a new one when it may act again; hidden and disabled while not `shown` (behind a modal:
    /// `NativeZoomButtonNSView.setShown`), so it opens no window menu and is out of VoiceOver, and kept (the same one
    /// shows again). Taken away or hidden under the pointer, its hover ends; back under a still pointer, it's reported
    /// (`TopBarTrackingNSView`).
    func setZoom(active: Bool, shown: Bool) {
      guard isZoom else { return }
      if !active {
        zoom?.removeFromSuperview()
        zoom = nil
        return
      }
      let button: NativeZoomButtonNSView
      if let zoom {
        button = zoom
      } else {
        button = NativeZoomButtonNSView()
        button.onHover = { [weak self] inside in self?.zoomHovered(inside) }
        zoom = button
      }
      if button.superview == nil {
        addSubview(button)
        button.frame = bounds
        needsLayout = true
      }
      button.setShown(shown)
    }

    /// The system zoom button's hover, which opens macOS's window menu: the window is movable then, or the menu leaves out
    /// Move & Resize and Fill & Arrange. The bar's strip holds it unmovable under the pointer and lets go over this button
    /// on the pointer's next move; a button shown again under a still pointer (a modal's close, full screen's end) reports
    /// its hover here first.
    private func zoomHovered(_ inside: Bool) {
      if inside, let window, !window.isMovable { window.isMovable = true }
      onHover?(inside)
    }

    func setHovered(_ on: Bool) {
      guard on != shown else { return }
      shown = on
      LayerMotion.set(glyph, "opacity", to: on ? 1 : 0, animation: AnimationPolicy.app(.easeInOut(duration: 0.1)))
    }

    /// The first click in a window that isn't key presses the light: a mini-window's close light closes it with the
    /// main window key (ui/mini-window: the close light leaves its page's pop-up with the page), rather than only
    /// making it key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {
      if action == nil { super.mouseDown(with: event) }
    }

    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard let action, contains(event) else { return }
      action()
    }

    override func accessibilityPerformPress() -> Bool {
      guard let action else { return false }
      action()
      return true
    }
  }
}
