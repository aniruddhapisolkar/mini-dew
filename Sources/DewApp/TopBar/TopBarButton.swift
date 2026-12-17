import AppKit
import DewCore

/// A top bar button: an SF Symbol at 16 pt in the band's icon ink (secondary, or primary on a band the secondary ink
/// doesn't read on: `ToolbarInk.strong`), 28 pt tall, at most 35 pt wide (its glyph plus 5 pt each side), clipped to a
/// 5 pt corner. Hovered, the glyph grows to 1.2× on `interactiveSpring()`; disabled, it's at half opacity.
@MainActor
final class TopBarButton: NSView {
  /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed), dimmed only while it is.
  override func isAccessibilityEnabled() -> Bool { isEnabled }
  var action: (() -> Void)?
  var isEnabled = true {
    didSet {
      guard isEnabled != oldValue else { return }
      if !isEnabled { setHovering(false) }
      updateLook(animated: false)
      Pointer.refresh(self)
    }
  }

  /// Out of the accessibility tree while it isn't drawn (at opacity 0 or hidden).
  override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) }
  /// Off-toolbar callers (`FindBar`, `PopupActionBar`) keep the legacy 35 pt / 1.2× hover look; main toolbar and
  /// floating sidebar header opt into the unified 28×28 r6 Settings-style plate (`usesPlateStyle = true`).
  static let legacyMaxWidth: CGFloat = 35
  static let legacyCornerRadius: CGFloat = 5
  var usesPlateStyle = false {
    didSet {
      guard usesPlateStyle != oldValue else { return }
      layer?.cornerRadius = usesPlateStyle ? Metrics.topBarButtonCornerRadius : Self.legacyCornerRadius
      plate.isHidden = !usesPlateStyle || keyTitle != nil
      invalidateIntrinsicContentSize()
      updatePlate(animated: false)
      needsLayout = true
    }
  }
  /// Popover open state on a plate-styled button (`primary 10%` open chip).
  var isOpen = false {
    didSet {
      guard isOpen != oldValue else { return }
      updatePlate(animated: true)
    }
  }
  /// Full Keyboard Access stop (e.g. the extensions puzzle button).
  var keyboardFocusable = false
  override var acceptsFirstResponder: Bool { keyboardFocusable && isEnabled && NSApp.isFullKeyboardAccessEnabled }
  override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() {
    let r = usesPlateStyle ? Metrics.topBarButtonCornerRadius : Self.legacyCornerRadius
    NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
  }
  override func keyDown(with event: NSEvent) {
    guard keyboardFocusable, isEnabled, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
          event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 else {
      super.keyDown(with: event)
      return
    }
    action?()
  }

  /// The band's ink (nil: off the band, the secondary ink).
  var ink: ToolbarInk? { didSet { if ink != oldValue { updateLook(animated: true); updatePlate(animated: false) } } }
  var symbol: String { didSet { if symbol != oldValue { updateImage(animated: true) } } }
  /// `pulsing(_, intensity: .strong)` (Dew Agent while a page is reworded): an undamped spring (response 1 s, damping 0)
  /// toward 1.1× and −4°, so the glyph swings between 1 and 1.2× and 0 and −8° once a second, for as long as it's on.
  var pulsing = false { didSet { if pulsing != oldValue { updatePulse() } } }

  private func updatePulse() {
    // On its key: the words pulse softly (`.pulsing(rewording, intensity: .soft)`), the glyph as it does elsewhere.
    if let keyLabel, !keyCompact {
      Pulse.set(false, on: glyph)
      keyLabel.wantsLayer = true
      if let layer = keyLabel.layer { Pulse.set(pulsing, on: layer, intensity: .soft) }
    } else {
      if let layer = keyLabel?.layer { Pulse.set(false, on: layer) }
      Pulse.set(pulsing, on: glyph, intensity: .strong)
    }
  }

  // MARK: Ask Dew's raised key (TopBarView.swift's `DewAgentKeyStyle`)

  /// The words it says on a raised glass key (Ask Dew in the sidebar's row); nil: a glyph
  /// as the top bar's others. Set once, by `makeKey`.
  private(set) var keyTitle: String?
  /// The key shows its glyph, not its words (`ButtonFold.compactDewAgent`: the row too narrow for them).
  var keyCompact = false {
    didSet {
      guard keyCompact != oldValue, keyTitle != nil else { return }
      keyLabel?.isHidden = keyCompact
      content.isHidden = !keyCompact
      updatePulse()
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
  }
  /// The key's glass (`EmbossedCardBackground(stepsUp: false, raisedKey: true)`): what Tips ring.
  private var keyFace: EmbossedCard?
  private var keyLabel: KeyLabel?
  private var keyTitles = (primary: "", alternate: "")
  /// Pressed on its key: flat (`!pressed`) until the release.
  private var keyPressed = false { didSet { if keyPressed != oldValue { updateKeyFace() } } }
  /// What Tips point at: the key, or the button.
  var hintTarget: NSView { keyFace ?? self }
  /// How far the key's face sits below the button's middle: half its foot, so the lit part is centered.
  static let keyFaceDrop = KeyEdge.footHeight / 2

  /// Makes it `title` on a raised key (`DewAgentKeyStyle`): the glass under the words, 24 pt tall in its 28, radius 8, the
  /// key's foot and the page rows' light (no side, no shadow: design rule X13), the face half the foot lower so its lit
  /// part sits on the row's middle; no 1.2× hover (a light wash instead); pressed, flat.
  // A raised key on a button (design rule G14), for Ask Dew.
  func makeKey(title: String, alternate: String, app: AppState) {
    guard keyTitle == nil else { return }
    keyTitle = title
    keyTitles = (title, alternate)
    layer?.masksToBounds = false
    let face = EmbossedCard(app: app)
    face.cornerRadius = Metrics.dewAgentKeyCornerRadius
    face.stepsUp = false
    face.raisedKey = true
    addSubview(face)
    keyFace = face
    let label = KeyLabel(labelWithString: title)
    DewType.track(label, 13, weight: .medium)
    label.setAccessibilityElement(false)
    addSubview(label)
    keyLabel = label
    // The glyph (shown compact) over the glass: a layer of this view's own sits under its subviews' otherwise.
    content.zPosition = 3
    content.isHidden = !keyCompact
    label.isHidden = keyCompact
    updateLook(animated: false)
    invalidateIntrinsicContentSize()
    needsLayout = true
  }

  func updateKeyTitle(_ title: String) {
    guard let keyLabel, keyTitle != title else { return }
    keyTitle = title
    keyLabel.stringValue = title
    needsLayout = true
  }

  // The onboarding window uses the same arrows and Side Page glyphs as the live controls.
  static let panelSize = CGSize(width: 20, height: 16)
  static func panelImage(_ drawnSymbol: String, ink: NSColor, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
    let open = drawnSymbol.hasSuffix(".open")
    let arrows = !drawnSymbol.contains(".side.")
    let size = panelSize
    if let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
      context.scaleBy(x: scale, y: scale)
      if drawnSymbol.contains(".left.") {
        context.translateBy(x: size.width, y: 0)
        context.scaleBy(x: -1, y: 1)
      }
      appearance.performAsCurrentDrawingAppearance {
        context.setStrokeColor(ink.cgColor)
        context.setFillColor(ink.cgColor)
      }
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.setLineWidth(1.5)
      func line(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) {
        context.move(to: CGPoint(x: a, y: b))
        context.addLine(to: CGPoint(x: c, y: d))
        context.strokePath()
      }
      context.addPath(CGPath(roundedRect: CGRect(x: 0.75, y: 0.75, width: 18.5, height: 14.5),
                             cornerWidth: 3, cornerHeight: 3, transform: nil))
      context.strokePath()
      let divider: CGFloat = arrows ? 12.75 : 9.75
      line(divider, 1, divider, 15)
      if open {
        context.saveGState()
        context.setAlpha(0.22)
        context.fill(CGRect(x: divider, y: 1, width: 18.75 - divider, height: 14))
        context.restoreGState()
      }
      if arrows {
        let tip: CGFloat = open ? 9 : 5
        let tail: CGFloat = open ? 5.75 : 8.25
        line(tail, 4.75, tip, 8)
        line(tip, 8, tail, 11.25)
      } else {
        line(12.25, 8, 16.75, 8)
        if !open { line(14.5, 5.75, 14.5, 10.25) }
      }
      return context.makeImage()
    }
    return nil
  }

  /// Its width on its key showing its glyph (`compact`) or its words, whichever it shows now (what the row fits from).
  func keyWidth(compact: Bool) -> CGFloat {
    // Fit both actions before the first click. Changing the title or symbol must never change the fold.
    if compact { return Metrics.topBarButtonMaxWidth + Metrics.topBarPlateGap }
    return Self.keyWidth(keyTitles, font: keyLabel?.font ?? DewType.font(13, weight: .medium))
  }

  static func keyWidth(_ keyTitles: (primary: String, alternate: String), font: NSFont) -> CGFloat {
    func measured(_ title: String, inset: CGFloat) -> CGFloat {
      (title as NSString).size(withAttributes: [.font: font]).width + 2 * inset
    }
    return ceil(max(measured(keyTitles.primary, inset: Metrics.dewAgentKeyWordsInset),
                    measured(keyTitles.alternate, inset: Metrics.dewAgentKeyGlyphInset)))
  }

  private func updateKeyFace() {
    guard let keyFace else { return }
    keyFace.embossed = !keyPressed
    keyFace.washColor = hovering && !keyPressed ? NSColor(name: nil) { ColorMath.isDark($0) ? .white.withAlphaComponent(0.08) : .black.withAlphaComponent(0.05) } : nil
  }

  /// The words' own label: draws them, takes no clicks (the button does).
  private final class KeyLabel: Label {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// A button, not the title bar under it (`TopBarChromeNSView` doesn't move the window either). Two quick presses are
  /// the button's too (`TitlebarClickClaim`), not the title bar's double-click, which zoomed the window, so the second
  /// press's release fell outside the moved button.
  override var mouseDownCanMoveWindow: Bool { false }
  /// The first click into a window that isn't key presses it (back and forward don't: `TopBarHistoryButtonNSView`).
  /// Without it AppKit kept the click to bring the window forward: the tour's Lazy Search step, clicked with Dew
  /// behind, never opened Lazy Search.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// A color of its own instead of the band's ink (Dew Agent's while the chat shows); nil: the ink.
  var tint: NSColor? { didSet { if tint != oldValue { updateLook(animated: true) } } }
  /// The curve a new symbol or ink moves on (the change's own animation); nil: at once.
  var changeMotion: Animation?
  /// Any icon instead of `symbol` ("Your buttons": one of the person's own commands, an emoji among them, or a built-in
  /// moved here): `IconGlyph(icon:font: .system(size: 16), size: icon.isIconLike ? nil : 16, imageCornerRadius: 3)`.
  var icon: IconSpec? { didSet { if icon != oldValue { updateImage(animated: true) } } }
  /// A built-in's own button: the person's icon for its command (`BarButtons.chosen`), drawn at rest instead of
  /// `symbol`: a symbol as its own (the band's ink, its tint), an emoji as `icon` is.
  var chosen = ChosenGlyph() { didSet { if chosen != oldValue { updateImage(animated: true) } } }
  /// Draws its icon again (`CommandIcons.changed`: what a chosen icon draws can change with it the same).
  func redrawIcon() { updateImage() }
  /// The symbol drawn: the chosen one at rest, else `symbol`.
  private var drawnSymbol: String { chosen.symbolName(for: symbol) ?? symbol }
  /// The icon drawn instead of a symbol: `icon`, else a chosen icon that isn't an SF Symbol, at rest.
  private var drawnIcon: IconSpec? {
    if let icon { return icon }
    if case .symbol? = chosen.icon { return nil }
    return chosen.spec(for: symbol)
  }
  /// "Your buttons" while customizing: the glyph a little smaller (`ButtonEditing.glyphScale`), so its − and the glyph
  /// share the button's width. Composed with the hover's scale (on the content), set on the glyph.
  private(set) var editScale: CGFloat = 1
  /// The right-click menu ("Your buttons": Remove Button, Customize Buttons); nil: none.
  var contextMenu: (() -> NSMenu?)?

  func setEditScale(_ scale: CGFloat, animation: Animation?) {
    guard scale != editScale else { return }
    editScale = scale
    // A key shrinks whole, its glass with its words or glyph (SwiftUI's `.scaleEffect` on the item), about its middle.
    if keyTitle != nil { scaleKey(animation: animation); return }
    LayerMotion.set(glyph, "transform.scale", to: scale, animation: animation)
  }

  /// The key at `editScale` about its middle (the layer's anchor is its corner, as `LocalProjects`' press).
  private func scaleKey(animation: Animation?) {
    guard let layer else { return }
    let c = CGPoint(x: bounds.midX, y: bounds.midY)
    let t = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-c.x, -c.y, 0), CATransform3DMakeScale(editScale, editScale, 1)),
                                CATransform3DMakeTranslation(c.x, c.y, 0))
    LayerMotion.replace(layer, "sublayerTransform", to: NSValue(caTransform3D: t), animation: animation)
  }

  // Pointer action: button-right-click
  override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() ?? super.menu(for: event) }
  /// The same menu to an assistive app (Show Menu); only with one.
  override func accessibilityPerformShowMenu() -> Bool { AccessibilityFixes.showContextMenu(of: self) }
  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    selector == #selector(accessibilityPerformShowMenu) ? contextMenu != nil : super.isAccessibilitySelectorAllowed(selector)
  }

  private let plate = StillLayer()
  private let glyph = StillLayer()
  /// The glyph and, under it, a progress bar (`DownloadsGlyph`): scaled together on hover.
  private let content = StillLayer()
  private let track = StillLayer()
  private let bar = StillLayer()
  private var platePressed = false { didSet { if platePressed != oldValue { updatePlate(animated: true) } } }
  private let pressBounce = PressBounce(scale: 0.97)
  /// A 25 × 2 pt capsule 2 pt under the glyph, gray at 40 %, filled to `progress` in `progressTint`; nil: none.
  var progress: Double? { didSet { if progress != oldValue { needsLayout = true } } }
  var progressTint: NSColor = .controlAccentColor { didSet { if progressTint != oldValue { needsLayout = true } } }
  /// The fill's E2E id (`DownloadsGlyph`'s `.e2eFrame("topbar.downloads.progress")` on the fill capsule): a view over the
  /// fill carries it while the bar shows, made under E2E only (`UIAnchors.underE2E`); nil: none.
  var progressFrameID: String?
  private var progressProbe: NSView?
  private var glyphSize = CGSize(width: 16, height: 16)
  /// Whether its glyph shows a symbol's picture (a drawn icon once its outline is made, not the held slot's empty
  /// one): E2E.
  private(set) var showsDrawnSymbol = false
  private var hovering = false
  /// Short hover-intent wait before scaling icon buttons on quick passes across the top bar.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var tracking: NSTrackingArea?
  /// The asset name `updateImage` gave as the name (a caller's own name stays).
  private var assetLabel: String?

  init(symbol: String, identifier: String, action: (() -> Void)? = nil) {
    self.symbol = symbol
    self.action = action
    super.init(frame: NSRect(x: 0, y: 0, width: Self.legacyMaxWidth, height: Metrics.topBarButtonHeight))
    wantsLayer = true
    hoverIntent.onChange = { [weak self] _ in self?.updateHoverScale() }
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    layer?.cornerRadius = Self.legacyCornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    plate.cornerRadius = Metrics.topBarButtonCornerRadius
    plate.cornerCurve = .continuous
    plate.isHidden = true
    for l in [plate, glyph, content, track, bar] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull(), "frame": NSNull()]
    }
    layer?.addSublayer(plate)
    layer?.addSublayer(content)
    content.addSublayer(glyph)
    // Capsules: Core Animation's continuous corner at half the height (Shapes.fill).
    for l in [track, bar] { content.addSublayer(l) }
    setAccessibilityIdentifier(identifier)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    updateImage()
    ViewAnchors.tag(self, identifier)
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Moved without a new size, its glyph snaps to the pixels again (`PixelSnap` depends on where it is).
  override func setFrameOrigin(_ newOrigin: NSPoint) {
    let moved = newOrigin != frame.origin
    super.setFrameOrigin(newOrigin)
    if moved { needsLayout = true }
  }

  /// Its width: 28 pt when plate-styled; legacy callers keep glyph + 5 pt each side up to 35 pt; on its key, the
  /// words' (or the glyph's) and the key's inset each side.
  override var intrinsicContentSize: NSSize {
    if keyTitle != nil { return NSSize(width: keyWidth(compact: keyCompact), height: Metrics.topBarButtonHeight) }
    if usesPlateStyle { return NSSize(width: Metrics.topBarButtonMaxWidth, height: Metrics.topBarButtonHeight) }
    let width = min(Self.legacyMaxWidth, glyphSize.width + 10)
    return NSSize(width: width, height: Metrics.topBarButtonHeight)
  }

  private func updateImage(animated: Bool = false) {
    // A symbol's button reads as the symbol's own name ("Split View Horizontally Left"); one of Dew's own symbols
    // (the Dew mark, `DewMark.symbol`) as its raw value (it had none in the axdump suite), unless its caller named it.
    let spoken = SymbolImages.spokenName(symbol)
    if let name = spoken.name {
      setAccessibilityLabel(name)
      assetLabel = nil
    } else if !spoken.isSymbol, (accessibilityLabel() ?? "").isEmpty || accessibilityLabel() == assetLabel {
      setAccessibilityLabel(symbol)
      assetLabel = symbol
    }
    updateLook(animated: animated)
    invalidateIntrinsicContentSize()
    needsLayout = true
  }

  /// The glyph, drawn in the ink resolved in this view's appearance (a layer's contents don't follow it by themselves).
  private func updateLook(animated: Bool) {
    let ink: NSColor = tint ?? (self.ink?.strong == true ? .labelColor : .secondaryLabelColor)
    keyLabel?.textColor = ink
    // A glyph (a symbol, an emoji) at its own size, in no box; an image in a 16 pt one. Its width is the button's ideal
    // width, which decides what folds into the "…" (a 20 pt box made each of the person's own commands 30 pt or more,
    // not the 23 or so of its own size: at 760 pt one more of them folded).
    let drawnIcon = drawnIcon
    let box: CGFloat = drawnIcon?.isIconLike == true ? 0 : 16
    // In the band's ink or its tint, as a built-in's symbol below: the person's own buttons look like Dew's beside them
    // (since 2026-12-01; in the primary from 2026-11-19 they read darker and heavier).
    // Design exception I1: the person's own icon, an emoji among them: theirs, as a workspace's icon is.
    if let icon = drawnIcon, let drawn = IconGlyph.draw(icon, .init(color: ink, fontSize: Metrics.topBarSymbolSize, size: box, height: box,
                                                           imageCornerRadius: 3),
                                                cache: nil, offline: true, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
      glyph.removeAnimation(forKey: "dew.contents")
      drawn.apply(to: glyph)
      glyph.contentsScale = window?.backingScaleFactor ?? 2
      glyphSize = drawn.frame.size
      showsDrawnSymbol = drawn.symbol != nil
      alphaValue = isEnabled ? 1 : StandardButtonMetrics.disabledOpacity
      return
    }
    showsDrawnSymbol = false
    if drawnSymbol.hasPrefix("panel.") {
      let scale = window?.backingScaleFactor ?? 2
      glyph.contents = Self.panelImage(drawnSymbol, ink: ink, appearance: effectiveAppearance, scale: scale)
      glyph.contentsScale = scale
      glyphSize = Self.panelSize
    } else if let image = SymbolImages.image(drawnSymbol, pointSize: keyTitle != nil ? Metrics.dewAgentKeyGlyphSize : Metrics.topBarSymbolSize, color: ink, appearance: effectiveAppearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      // A new symbol or ink fades over on the change's curve, in the render server (the bitmap fades); else at once.
      if animated, let motion = changeMotion, glyph.contents != nil {
        LayerMotion.replace(glyph, "contents", to: image.image, animation: motion)
        glyph.contentsScale = image.scale
      } else {
        glyph.removeAnimation(forKey: "dew.contents")
        image.apply(to: glyph)
      }
      glyphSize = image.size
    }
    alphaValue = isEnabled ? 1 : StandardButtonMetrics.disabledOpacity
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // A move to a band of the other scheme under a shell change fades on its curve, as its ink would.
    updateLook(animated: changeMotion != nil)
    updatePlate(animated: false)
    // The progress bar's tint resolves again in the new appearance (`progressTint` compares first).
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateLook(animated: false)
  }

  override func layout() {
    super.layout()
    if usesPlateStyle, keyTitle == nil {
      plate.isHidden = false
      plate.frame = bounds
      plate.cornerRadius = Metrics.topBarButtonCornerRadius
      updatePlate(animated: false)
    } else {
      plate.isHidden = true
    }
    if let keyFace {
      // Half the foot lower (flipped): the lit part above the foot on the row's middle, with the traffic lights, the
      // sidebar toggle and Lazy Search; the words (and the glyph) stay on the row's middle.
      let drop = Self.keyFaceDrop
      let face = CGRect(x: 0, y: (bounds.height - Metrics.dewAgentKeyHeight) / 2 + drop, width: bounds.width, height: Metrics.dewAgentKeyHeight)
      keyFace.frame = face
      if let keyLabel {
        let size = keyLabel.intrinsicContentSize
        keyLabel.frame = CGRect(x: face.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
      }
      if editScale != 1 { scaleKey(animation: nil) }   // its middle moves when its width does (words, glyph)
    }
    // Centered; it scales about its center.
    let showsBar = progress != nil
    let size = CGSize(width: showsBar ? max(glyphSize.width, 25) : glyphSize.width, height: glyphSize.height + (showsBar ? 4 : 0))
    content.bounds = CGRect(origin: .zero, size: size)
    content.position = CGPoint(x: bounds.midX, y: bounds.midY)
    // The glyph's bitmap 1:1 on whole pixels (`PixelSnap`), not resampled half a pixel over.
    let contentOrigin = CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
    PixelSnap.place(glyph, CGRect(x: contentOrigin.x + (size.width - glyphSize.width) / 2, y: contentOrigin.y,
                                      width: glyphSize.width, height: glyphSize.height), in: self, offset: contentOrigin)
    track.isHidden = !showsBar
    bar.isHidden = !showsBar
    if let progress {
      let x = (size.width - 25) / 2
      Shapes.fill(track, CGRect(x: x, y: glyphSize.height + 2, width: 25, height: 2), radius: 1)
      // `Color.gray.opacity(0.4)`: the system gray at 40 %, resolved in this view's appearance.
      track.backgroundColor = NSColor.systemGray.opacity(0.4).cgColor(in: effectiveAppearance)
      Shapes.fill(bar, CGRect(x: x, y: glyphSize.height + 2, width: 25 * max(0, min(1, progress)), height: 2), radius: 1)
      bar.backgroundColor = progressTint.cgColor(in: effectiveAppearance)
    }
    placeProgressProbe(showsBar: showsBar, contentSize: size)
  }

  /// The fill's frame in this view, for its E2E id (`progressFrameID`): gone with the bar.
  private func placeProgressProbe(showsBar: Bool, contentSize size: CGSize) {
    guard let id = progressFrameID, showsBar, UIAnchors.underE2E else {
      progressProbe?.removeFromSuperview()
      progressProbe = nil
      return
    }
    let probe: NSView
    if let progressProbe {
      probe = progressProbe
    } else {
      probe = ProbeHost()
      addSubview(probe)
      progressProbe = probe
      ViewAnchors.tag(probe, id)
    }
    let origin = CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
    probe.frame = bar.frame.offsetBy(dx: origin.x, dy: origin.y)
  }

  /// Holds the fill's E2E probe: draws nothing, takes no clicks.
  private final class ProbeHost: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  // MARK: Hover and click

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
    HoverMoves.install()
  }

  // Pointer action: none — the hover look
  // Not where the app's last move says the pointer is elsewhere (`HoverMoves.lastMoveIsOn`): AppKit's enter from the
  // hardware pointer, which a posted move left on the button.
  override func mouseEntered(with event: NSEvent) { if HoverMoves.lastMoveIsOn(self) { setHovering(true) } }
  // Pointer action: none — the hover look (a move on it: an enter held back above takes now)
  // Not under a modal (`ModalHoverGate`): the gate takes the hover off on a move, and this move must not give it back.
  override func mouseMoved(with event: NSEvent) {
    guard !hovering, visibleRect.contains(convert(event.locationInWindow, from: nil)),
          !ModalHoverGate.covers(self, at: event.locationInWindow) else { return }
    setHovering(true)
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { setHovering(false) }
  override func viewDidHide() {
    super.viewDidHide()
    setHovering(false)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { setHovering(false) }
  }

  private func updatePlate(animated: Bool) {
    guard usesPlateStyle, keyTitle == nil else { return }
    let opacity: Double
    if !isEnabled {
      opacity = 0
    } else if platePressed {
      opacity = ink?.pressPlateOpacity ?? 0.14
    } else if isOpen {
      opacity = ink?.openPlateOpacity ?? 0.10
    } else if hovering {
      opacity = ink?.hoverPlateOpacity ?? 0.08
    } else {
      opacity = 0
    }
    let color = NSColor.labelColor.opacity(opacity).cgColor(in: effectiveAppearance)
    LayerMotion.replace(plate, "backgroundColor", to: color,
                        animation: animated ? AnimationPolicy.app(.easeOut(duration: 0.1)) : nil)
  }

  private func setHovering(_ on: Bool) {
    let grown = on && isEnabled
    guard grown != hovering else { return }
    hovering = grown
    HoverMoves.watch(self, hovered: grown) { [weak self] in self?.setHovering(false) }
    // On its key: the wash, at once (no growing: a word grows past its key).
    if keyTitle != nil {
      hoverIntent.reset()
      updateKeyFace()
      return
    }
    if usesPlateStyle {
      hoverIntent.reset()
      updatePlate(animated: true)
      return
    }
    hoverIntent.setHovering(grown)
  }

  private func updateHoverScale() {
    guard keyTitle == nil, !usesPlateStyle else { return }
    if hoverIntent.isActive && hovering {
      guard let window, !isHiddenOrHasHiddenAncestor, isEnabled,
            !ModalHoverGate.covers(self, at: AgentHoverPointer.pointer(in: window)) else {
        setHovering(false)
        return
      }
    }
    let scale: CGFloat = hoverIntent.isActive && hovering ? 1.2 : 1
    LayerMotion.set(content, "transform.scale", to: scale, animation: AnimationPolicy.app(.interactiveSpring()))
  }

  // Pointer action: none — a button (its key goes flat while held)
  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    if keyTitle != nil {
      keyPressed = true
    } else if usesPlateStyle {
      platePressed = true
      pressBounce.down(self)
    }
  }

  // Pointer action: none — a button (its key goes flat while held, as `.buttonStyle`'s `isPressed`)
  override func mouseDragged(with event: NSEvent) {
    guard isEnabled else { return }
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    if keyTitle != nil {
      keyPressed = inside
    } else if usesPlateStyle {
      platePressed = inside
      pressBounce.dragged(event, in: self)
    }
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    keyPressed = false
    if usesPlateStyle, keyTitle == nil {
      platePressed = false
      pressBounce.up(self)
    }
    guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }

  override func accessibilityPerformPress() -> Bool {
    guard isEnabled else { return false }
    action?()
    return true
  }
}

/// A top-bar button's hover goes by where the app's mouse events say the pointer is, not by the hardware pointer an
/// AppKit tracking area also follows. A move posted elsewhere with the hardware pointer left on the button (a test's,
/// or an inactive app's) gave an exit at the posted place and then an enter again at the hardware pointer's, so the
/// button stayed lit where it should have been at rest. In a sweep, focus mode's ◎ stayed in its hovered look from
/// the tooltips test on, through "Your buttons"' own-new-page and editor captures (237 / 241 px), parks on the page and
/// all; `pixel-topbar-hover` checks it. So: a hovered button lets go on the first move in its window that isn't on it,
/// and an enter counts only where the last move in its window was on it (or none was seen there); a move on it then
/// hovers it (its area asks for moves). One monitor for the app.
@MainActor
enum HoverMoves {
  private final class Entry {
    weak var view: NSView?
    let off: () -> Void
    init(_ view: NSView, _ off: @escaping () -> Void) {
      self.view = view
      self.off = off
    }
  }

  private static var entries: [ObjectIdentifier: Entry] = [:]
  private static var monitor: Any?
  /// The last move the app was given: its window's number and its place there.
  private static var last: (window: Int, point: NSPoint)?

  /// Once, with the first button's tracking area.
  static func install() {
    guard monitor == nil else { return }
    // Pointer action: none — the hover look (where the pointer is, by the app's own moves)
    monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated { moved(e) }
      return event
    }
  }

  /// `view` hovered (until `off`) or not any more.
  static func watch(_ view: NSView, hovered: Bool, off: @escaping () -> Void) {
    entries[ObjectIdentifier(view)] = hovered ? Entry(view, off) : nil
  }

  /// Whether an enter on `view` stands: the last move in its window was on it, or the app has seen none there.
  static func lastMoveIsOn(_ view: NSView) -> Bool {
    guard let window = view.window, let last, last.window == window.windowNumber else { return true }
    return view.visibleRect.contains(view.convert(last.point, from: nil))
  }

  private static func moved(_ event: NSEvent) {
    guard let window = event.window else { return }
    last = (window.windowNumber, event.locationInWindow)
    for (key, entry) in entries {
      guard let view = entry.view else {
        entries[key] = nil
        continue
      }
      guard view.window === window, !view.visibleRect.contains(view.convert(event.locationInWindow, from: nil)) else { continue }
      entry.off()
    }
  }
}

/// A disabled button's opacity.
enum StandardButtonMetrics {
  static let disabledOpacity: CGFloat = 0.5
}

/// A press on a top-bar button is the button's, as on an NSButton: the title bar's own double-click recognizer
/// (`NSTitledFrame`'s, which zooms the window on two quick presses anywhere in the title-bar strip, whatever view takes
/// them) waits for this one to fail, which it doesn't. It takes no events from the view.
@MainActor
final class TitlebarClickClaim: NSClickGestureRecognizer {
  override init(target: Any?, action: Selector?) {
    super.init(target: target, action: action)
    delaysPrimaryMouseButtonEvents = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func shouldBeRequiredToFail(by other: NSGestureRecognizer) -> Bool {
    guard let mine = view, let theirs = other.view else { return false }
    return !theirs.isDescendant(of: mine)
  }
}
