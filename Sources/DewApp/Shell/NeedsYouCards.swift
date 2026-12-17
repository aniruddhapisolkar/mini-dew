import AppKit
import DewCore

// The cards at a window's top right (Content/Feedback/NeedsYouCornerLayer.swift's `NeedsYouCard` and `CornerPageCard`,
// in AppKit; one look for both): the floating tip card at the toast's
// width, reused (design rule K1). `HintA2StripBody` on the tip's own surface (`HintCardShape(side: nil, tip: nil)`,
// radius 14: live glass over the page with the rows' emboss, design rule G7's outline), 11 x 9 in: the 12 pt icon (the
// accent ✋ for an agent's ask, the site's favicon or the Dew mark for a page's), the title in display 13.5 bold, the
// toast's ✕ (design rule X10), the 12 pt body (up to 3 lines on a needs-you card); then the card's answers. No shadow
// but the emboss's, no backdrop (design rules G17, G18). Every control is the person's alone.

/// The card's surface: Dew's Liquid Glass cut to the card's shape, tinted with the theme's background at the app's glass
/// fill, as the tips' (`Palette.glassFillOpacity`, light, dark and Magic alike; Ink glass in incognito), the rows' emboss on
/// its outline, design rule G7's outline (1 pt primary 5 %) in light and as dark's hairline. In full screen, with
/// Reduce Transparency, or where our glass can't draw: the theme's solid background with the tips' hairline (light 0.5
/// pt at 30 %).
@MainActor
final class CornerSurface: NSView {
  private let app: AppState
  let shape = HintCardShape(side: nil, tip: nil)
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
  private var colors: PaletteColors
  private var increaseContrast = false
  private var reduceTransparency = false
  private var observations: [StateObservation] = []
  private var styledFor: String?

  init(app: AppState) {
    self.app = app
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    let still: [String: CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
                                     "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    for shapeLayer in [glassMask, veil, edge, edgeClip] { shapeLayer.actions = still }
    glass.outline = .rect(radius: 0, continuous: false)
    glassClip.layer?.mask = glassMask
    glassClip.addSubview(glass)
    veil.fillColor = nil
    veilView.layer?.addSublayer(veil)
    surfaceView.layer?.addSublayer(surface)
    edge.fillColor = nil
    edge.mask = edgeClip
    edgeView.layer?.addSublayer(edge)
    for view in [glassClip, veilView, surfaceView, edgeView] as [NSView] { addSubview(view) }
    let flags = MaxGlassDisplay.shared
    increaseContrast = flags.increaseContrast
    reduceTransparency = flags.reduceTransparency
    observations.append(StateObservation(value: { [flags.increaseContrast, flags.reduceTransparency] }, changed: { [weak self] _ in
      guard let self else { return }
      self.increaseContrast = flags.increaseContrast
      self.reduceTransparency = flags.reduceTransparency
      self.restyle(force: true)
    }))
    observations.append(PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.restyle(force: true)
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  private var usesGlass: Bool { colors.glassFrame && !reduceTransparency && !MaxGlass.drawsFlat }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle(force: true)
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    restyle(force: true)
  }

  override func layout() {
    super.layout()
    restyle(force: false)
  }

  private func restyle(force: Bool) {
    let size = bounds.size
    guard size.width > 0, size.height > 0 else { return }
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let liveGlass = usesGlass
    let key = "\(size)|\(dark)|\(scale)|\(liveGlass)|\(increaseContrast)"
    guard force || key != styledFor else { return }
    styledFor = key
    let reach = HintArt.surfaceReach
    let cardRect = CGRect(origin: .zero, size: size)
    let outlinePath = shape.path(in: cardRect)
    let alpha: Double = liveGlass ? (colors.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)) : 1
    let fill = colors.background.opacity(alpha).cgColor(in: appearance)
    let lightHairline: CGColor? = (!liveGlass && !dark) ? NSColor.labelColor.opacity(0.3).cgColor(in: appearance) : nil
    let outline: CGColor? = liveGlass && !dark ? NSColor.labelColor.opacity(0.05).cgColor(in: appearance) : nil
    let rim: (opacity: CGFloat, width: CGFloat) = liveGlass ? (0.05, 2) : (0.16, 1.5)
    let contrastLook = liveGlass && MaxGlassRimView.drawsNow
      ? MaxGlassContrastLook.make(increase: increaseContrast, dark: dark, reduceTransparency: reduceTransparency)
      : nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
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
    if let image = HintArt.surface(size: size, shape: shape, fill: fill, dark: dark, scale: scale, lightHairline: lightHairline,
                                   darkRim: rim, lightOutline: outline) {
      surface.contents = image
      surface.contentsScale = scale
    }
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
  }
}

/// The corner cards' look (`NeedsYouCard`'s statics): the insets, the ink and the accent ink's contrast.
@MainActor
enum NeedsYouCornerLook {
  /// Insets (design rule K11's, verbatim).
  static let insets = CGSize(width: 11, height: 9)
  /// The accent ink's contrast on the theme's background (the ✋, Go to it, +N more; design rule C10, fixed in the ink:
  /// design rule C11).
  static let accentInkContrast = 5.0

  static var increasedContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

  /// The accent as the card's ✋ and Go to it draw it.
  static func accentInk(_ colors: PaletteColors) -> NSColor {
    colors.accent.readable(on: colors.background, minimum: increasedContrast ? 7 : accentInkContrast)
  }

  /// Every corner card's ink: the tip's on glass, its ✋ in the card's deeper accent.
  static func ink(_ colors: PaletteColors) -> HintInk {
    let ic = increasedContrast
    return HintInk(title: .labelColor, body: NSColor.labelColor.opacity(ic ? 1 : 0.8), mainFill: colors.accent,
                   mainLabel: colors.onAccent, quietLabel: NSColor.labelColor.opacity(ic ? 1 : 0.7), discInk: accentInk(colors))
  }
}

/// The toast's dismiss on a card's title line (design rule X10, `HintA2StripBody.Trailing.close`): `multiply` 13
/// semibold in the secondary color at 90 %, no plate, at the trailing edge of a 22 pt square (the buttons' edge below
/// it).
@MainActor
final class CornerClose: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let glyph = StillLayer()
  var action: (() -> Void)?

  init(label: String, id: String) {
    super.init(frame: .zero)
    wantsLayer = true
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(label)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func accessibilityPerformPress() -> Bool { action?(); return true }

  override func layout() {
    super.layout()
    guard let image = SymbolImages.image("multiply", pointSize: 13, weight: .semibold, color: NSColor.secondaryLabelColor.opacity(0.9),
                                        appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) else { return }
    image.apply(to: glyph)
    glyph.frame = CGRect(x: bounds.width - image.size.width, y: ((bounds.height - image.size.height) / 2 * 2).rounded() / 2,
                         width: image.size.width, height: image.size.height)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
}

/// A needs-you card's Go to it on its title's line, just left of the ✕ (`NeedsYouGoToArrow`): `arrow.up.forward`
/// 12 semibold in design rule K25's 24 x 24 squircle at radius 6, the secondary ink, the plate primary 8 % under the
/// pointer and 14 % pressed (design rule M2), Dew's tooltip "Go to it", VoiceOver's "Go to it". Another agent's click
/// is refused.
@MainActor
final class NeedsYouGoToArrow: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  static let size: CGFloat = 24
  private let plate = StillLayer()
  private let glyph = StillLayer()
  private let action: () -> Void
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?

  init(app: AppState, id: String, action: @escaping () -> Void) {
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(plate)
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Go to it")
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    Pointer.button(self)
    tip = ToolTip(on: self, app: app, text: { "Go to it" }, side: .above)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func press() {
    guard !AgentInput.refuse(NeedsYou.onlyYouAnswer) else { return }
    action()
  }

  override func accessibilityPerformPress() -> Bool { press(); return true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    Shapes.fill(plate, bounds, radius: 6)
    let color = NSColor.labelColor.opacity(pressed ? 0.14 : hovering ? 0.08 : 0).cgColor(in: appearance)
    LayerMotion.replace(plate, "backgroundColor", to: color, animation: AnimationPolicy.app(.easeOut(duration: 0.1)))
    guard let image = SymbolImages.image("arrow.up.forward", pointSize: 12, weight: .semibold, color: .secondaryLabelColor,
                                        appearance: appearance, scale: window?.backingScaleFactor ?? 2) else { return }
    image.apply(to: glyph)
    glyph.frame = CGRect(x: ((bounds.width - image.size.width) / 2 * 2).rounded() / 2, y: ((bounds.height - image.size.height) / 2 * 2).rounded() / 2,
                         width: image.size.width, height: image.size.height)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover plate (design rule K25)
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover plate (design rule K25)
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover plate (design rule K25)
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return }
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { press() }
  }
}

/// One card at the corner (`HintA2StripBody` on `HintCardSurface`, 11 x 9 in): its icon, title and ✕ on one line (22 pt,
/// or the title's height when it wraps), 5 pt under it its body, 5 pt under that what it shows below (its answers).
@MainActor
final class CornerCard: NSView {
  enum Icon {
    case symbol(String)
  }

  let id: String
  let app: AppState
  private let surface: CornerSurface
  /// The icon's layer, in a view of its own over the surface (a raw sublayer of the card's layer would sit under its
  /// subviews' layers, the glass included).
  private let iconView = HintLayerView()
  private let iconLayer = StillLayer()
  private let icon: Icon
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let titleText: String
  private let titleLines: Int
  private let close: CornerClose
  /// On the title's line just before the ✕ (a needs-you card's ↗ Go to it).
  private let accessory: NSView?
  private let bodyText: String?
  private let body = WrapLabel(wrappingLabelWithString: "")
  private let bodyLines: Int
  let below: (any CornerPart)?
  private var colors: PaletteColors
  private var observation: StateObservation?
  /// Parts drawn in the card's ink (Go to it, +N more's): restyled with it.
  var restyleParts: [(PaletteColors) -> Void] = []

  /// The title's row, grown with Text size as the body line does.
  static var headerHeight: CGFloat { DewType.height(22) }

  init(app: AppState, id: String, icon: Icon, title: String, titleLines: Int = 1, titleID: String? = nil, body: String?,
       bodyLines: Int = 0, closeID: String, below: (any CornerPart)?, accessory: NSView? = nil, close action: @escaping () -> Void) {
    self.app = app
    self.id = id
    self.icon = icon
    titleText = title
    self.titleLines = titleLines
    bodyText = body?.isEmpty == false ? body : nil
    self.bodyLines = bodyLines
    self.below = below
    self.accessory = accessory
    surface = CornerSurface(app: app)
    close = CornerClose(label: "Dismiss", id: closeID)
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    addSubview(surface)
    iconLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    iconLayer.contentsGravity = .resizeAspect
    iconView.layer?.addSublayer(iconLayer)
    addSubview(iconView)
    DewType.track(self.title, 13.5, weight: .bold, design: .display)
    self.title.stringValue = title
    self.title.maximumNumberOfLines = titleLines
    if titleLines == 1 {
      self.title.lineBreakMode = .byTruncatingTail
      self.title.cell?.truncatesLastVisibleLine = true
    }
    self.title.setAccessibilityRole(.staticText)
    addSubview(self.title)
    if let titleID { ViewAnchors.tag(self.title, titleID) }
    close.action = action
    addSubview(close)
    if let accessory { addSubview(accessory) }
    if let bodyText {
      self.body.attributedStringValue = Self.bodyWords(bodyText, ink: NSColor.labelColor)
      self.body.maximumNumberOfLines = bodyLines
      if bodyLines > 0 {
        self.body.lineBreakMode = .byTruncatingTail
        self.body.cell?.truncatesLastVisibleLine = true
      }
      addSubview(self.body)
    }
    if let below { addSubview(below) }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(title)
    observation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      self.restyle()
    }
    restyle()
    // A Text size change: the body's words made again at the new size, and the column measures the card again (a card
    // whose answers stop fitting is made again with Go to it only: `NeedsYouColumn`'s signature).
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.restyle()
      self.cornerCardResized()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The body's 12 pt words on 17 pt lines (`HintBodyText`'s 18.5 at 13 pt, at 12: (12 × 1.42 × 2).rounded() / 2).
  static func bodyWords(_ text: String, ink: NSColor) -> NSAttributedString {
    let font = DewType.font(12)
    let lineHeight = (DewType.size(12) * 1.42 * 2).rounded() / 2
    let natural = ceil(font.ascender - font.descender + font.leading)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = max(0, lineHeight - natural)
    return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph])
  }

  private var ink: HintInk { NeedsYouCornerLook.ink(colors) }

  func restyle() {
    let ink = self.ink
    title.textColor = ink.title
    if let bodyText { body.attributedStringValue = Self.bodyWords(bodyText, ink: ink.body) }
    for part in restyleParts { part(colors) }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The icon's size: the symbol's own at 12 pt semibold.
  private func iconSize(_ appearance: NSAppearance, _ scale: CGFloat) -> CGSize {
    switch icon {
    case .symbol(let name):
      return SymbolImages.image(name, pointSize: DewType.icon(12), weight: .semibold, color: ink.discInk, appearance: appearance, scale: scale)?.size
        ?? CGSize(width: DewType.icon(12), height: DewType.icon(12))
    }
  }

  private func titleWidth(inner: CGFloat, icon: CGSize) -> CGFloat {
    // The stack's 6 pt thrice and the spacer's 4: the title's room beside the icon and the ✕ (and the ↗, 6 before it).
    max(0, inner - icon.width - 6 - 6 - 4 - 6 - 22 - (accessory == nil ? 0 : NeedsYouGoToArrow.size + 6))
  }

  private func titleHeight(_ width: CGFloat) -> CGFloat {
    ceil(title.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height)
  }

  private func bodyHeight(_ width: CGFloat) -> CGFloat {
    guard bodyText != nil else { return 0 }
    return ceil(body.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height)
  }

  func height(width: CGFloat) -> CGFloat {
    let inner = width - 2 * NeedsYouCornerLook.insets.width
    let iconSize = iconSize(effectiveAppearance, window?.backingScaleFactor ?? 2)
    var h = NeedsYouCornerLook.insets.height
    h += max(Self.headerHeight, titleHeight(titleWidth(inner: inner, icon: iconSize)))
    if bodyText != nil { h += 5 + bodyHeight(inner) }
    if let below, !below.isHidden {
      let bh = below.height(width: inner)
      if bh > 0 { h += 5 + bh }
    }
    return ceil(h + NeedsYouCornerLook.insets.height)
  }

  override func layout() {
    super.layout()
    surface.frame = bounds
    iconView.frame = bounds
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let x = NeedsYouCornerLook.insets.width
    let inner = bounds.width - 2 * x
    var y = NeedsYouCornerLook.insets.height
    let iconSize = iconSize(appearance, scale)
    let tw = titleWidth(inner: inner, icon: iconSize)
    let th = titleHeight(tw)
    let header = max(Self.headerHeight, th)
    // One line: as wide as its words (the ✕ stays at the end); wrapped: the room.
    let natural = ceil(title.attributedStringValue.size().width) + 1
    let titleX = x + iconSize.width + 6
    title.frame = CGRect(x: titleX - 2, y: y + ((header - th) / 2 * 2).rounded() / 2, width: min(natural, tw) + 4, height: th)
    let iconY = y + ((header - iconSize.height) / 2 * 2).rounded() / 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    switch icon {
    case .symbol(let name):
      if let image = SymbolImages.image(name, pointSize: DewType.icon(12), weight: .semibold, color: ink.discInk, appearance: appearance, scale: scale) {
        image.apply(to: iconLayer)
      }
      iconLayer.cornerRadius = 0
      iconLayer.masksToBounds = false
    }
    iconLayer.frame = CGRect(x: x, y: iconY, width: iconSize.width, height: iconSize.height)
    CATransaction.commit()
    close.frame = CGRect(x: x + inner - 22, y: y + (header - 22) / 2, width: 22, height: 22)
    // The ↗ 6 before the ✕, its squircle 1 past the ✕'s line each way.
    accessory?.frame = CGRect(x: close.frame.minX - 6 - NeedsYouGoToArrow.size, y: y + (header - NeedsYouGoToArrow.size) / 2,
                              width: NeedsYouGoToArrow.size, height: NeedsYouGoToArrow.size)
    y += header
    if bodyText != nil {
      let bh = bodyHeight(inner)
      body.frame = CGRect(x: x - 2, y: y + 5, width: inner + 4, height: bh)
      y += 5 + bh
    }
    if let below, !below.isHidden {
      let bh = below.height(width: inner)
      below.frame = CGRect(x: x, y: y + (bh > 0 ? 5 : 0), width: inner, height: bh)
    }
  }
}

extension NSView {
  /// A part of a corner card changed its height (a reply's next line, a device found, a problem said): the column lays
  /// its cards out again.
  @MainActor func cornerCardResized() {
    var view: NSView? = self
    while let current = view {
      if let column = current as? NeedsYouColumn {
        column.cardResized()
        return
      }
      current.needsLayout = true
      view = current.superview
    }
  }
}

// MARK: - The two kinds of card

@MainActor
enum CornerCards {
  /// A needs-you card (`NeedsYouCard`): "<Agent> needs you" with the accent ✋, "<task>: <what it needs>", the ✕ (a held
  /// question's: the person's own dismissal, as on its page; a chat's ask's only hides its card). A quick ask: its
  /// answers under the body, every one the source offers (the rest in the main button's ⌄), Go to it the ↗ just left of
  /// the ✕; a big ask: its line in one or two lines and one trailing filled Go to it.
  static func needsYou(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> CornerCard {
    let needsYou = app.services.needsYou
    // A permission's task on a line of its own, cut alone, and what it needs whole under it. A T3 Code thread's: its
    // name, then "Waiting for you in T3 Code" in the quiet ink.
    let split = entry.keepsNeedWhole
    let t3 = entry.kind == .t3Box
    // Encrypted sync's cards (another device's key request, this Mac's own ask): their line and digits are drawn with
    // their answers (`NeedsYouKeyAnswers`), and there's nowhere else to go.
    let key = entry.kind == .keyRequest || entry.kind == .keyAsk
    // An extension asking to be the default password manager (its line, then Not now and Use), or the default's Mac app
    // to get or connect (Not now or Done, then Get or Open): nowhere else to go.
    let passwords = entry.kind == .passwordDefault || entry.kind == .passwordApp
    let here = needsYou.answersInCard(entry)
    let below = NeedsYouBelow(app: app, entry: entry, host: host, need: split || t3 ? entry.need : nil, quiet: t3, here: here)
    // A T3 Code thread's card has one button, Open T3: no Go to it.
    let arrow = here && !t3 && !key && !passwords ? NeedsYouGoToArrow(app: app, id: "needsYou.goTo.\(entry.id)") { [weak needsYou] in needsYou?.goTo(entry) } : nil
    let card = CornerCard(app: app, id: entry.id, icon: .symbol(key ? "lock.fill" : passwords ? "key.fill" : "hand.raised.fill"), title: entry.title,
                              titleLines: key || passwords ? 2 : 1,
                              body: key ? nil : t3 ? entry.task ?? "" : split ? "\(entry.task ?? ""):" : entry.line, bodyLines: split ? 1 : here ? 3 : 2,
                              closeID: "needsYou.dismiss.\(entry.id)", below: below, accessory: arrow) { [weak needsYou] in
      guard let needsYou, !AgentInput.refuse(NeedsYou.onlyYouAnswer) else { return }
      if entry.kind == .passwordApp {
        needsYou.answerPasswordApp(entry, main: false, in: host)
      } else if passwords {
        needsYou.answerPasswordDefault(entry, use: false, in: host)
      } else if let modal = needsYou.heldModal(entry) {
        // An answer: not in the guard after the card came up.
        guard needsYou.answerable(entry, in: host) else { return }
        needsYou.answeredInCard(modal)
        ModalPresenter.answerDefault(modal)
      } else {
        needsYou.closeCard(entry.id)
        needsYou.keysBack(from: host, now: true)
      }
    }
    card.restyleParts.append { [weak below] colors in below?.restyle(colors) }
    card.setAccessibilityIdentifier("needsYou.card.\(entry.id)")
    ViewAnchors.tag(card, "needsYou.card.\(entry.id)")
    return card
  }

  /// An agent's box at the window's top right (`CornerPageCard`; a page's questions are its page cards, `PageCards`):
  /// the accent ✋, "<Agent> needs you" as the title (one line), its line, then its inline controls. ✕ is the question's
  /// safe answer. Its controls answer clicks only, the person's alone, and not in the double-click interval after it came
  /// up or moved.
  static func page(app: AppState, modal: ModalPresenter.Modal, presenter: ModalPresenter, host: NeedsYou.Host) -> CornerCard {
    let needsYou = app.services.needsYou
    let guardID = pageGuardID(modal)
    weak let presenter = presenter
    let answers: () -> Bool = { [weak needsYou] in
      guard let needsYou, let presenter else { return false }
      return !needsYou.inGuard(guardID) && presenter.corner.contains { $0.id == modal.id }
    }
    // The question is still this presenter's: it settles once, here.
    let settle: () -> Bool = { [weak needsYou] in
      guard let presenter, presenter.owns(modal.id) else { return false }
      presenter.remove(id: modal.id)
      needsYou?.keysBack(from: host)
      return true
    }
    let below = CornerStack([CornerAgentBox(app: app, modal: modal, answers: answers, settle: settle)], spacing: 8, top: 3)
    let card = CornerCard(app: app, id: guardID, icon: .symbol("hand.raised.fill"), title: CornerPageCopy.title(modal),
                              titleLines: 1, titleID: "corner.title.\(modal.id)", body: CornerPageCopy.text(modal, app: app),
                              closeID: "corner.dismiss.\(modal.id)", below: below) {
      guard !AgentInput.refuse(NeedsYou.onlyYouAnswer), answers(), settle() else { return }
      ModalPresenter.answerDefault(modal)
    }
    card.setAccessibilityIdentifier(CornerPageCopy.accessibilityID(modal))
    ViewAnchors.tag(card, "corner.card.\(modal.id)")
    return card
  }

  /// A corner card's place in the column, for the guard (`NeedsYou.placed`), apart from the needs-you cards' ids.
  static func pageGuardID(_ modal: ModalPresenter.Modal) -> String { "page.\(modal.id)" }
}

/// `CornerPageCard`'s words: its title, its line and its accessibility id.
@MainActor
enum CornerPageCopy {
  static func agentAsk(_ modal: ModalPresenter.Modal) -> AgentAsk? {
    switch modal {
    case .agentPermission(let question): return question
    case .agentFiles(let question): return question
    case .agentSwitch(let question): return question
    default: return nil
    }
  }

  /// "<Agent> needs you".
  static func title(_ modal: ModalPresenter.Modal) -> String {
    agentAsk(modal).map { "\(AppExtras.needsYouAgents?.agentName($0) ?? "An agent") needs you" } ?? ""
  }

  /// What it wants, as a needs-you card's line, under its task where it has one.
  static func text(_ modal: ModalPresenter.Modal, app: AppState) -> String? {
    guard let ask = agentAsk(modal) else { return nil }
    var task: String?
    if let thread = ask.threadID, let chat: AgentThread = app.library.agentThread(thread) { task = chat.title }
    let need = AppExtras.needsYouAgents?.cardNeed(ask) ?? AgentPermissions.historyTitle(ask)
    return NeedsYou.Entry(id: modal.id, kind: .agentAsk, created: Date(), agent: "", task: task, need: need).line
  }

  /// The centered dialog's own id, so what VoiceOver and the AX checks find stays the same.
  static func accessibilityID(_ modal: ModalPresenter.Modal) -> String {
    switch modal {
    case .agentPermission: return "modal.agentPermission"
    case .agentSwitch: return "modal.agentSwitch"
    case .agentFiles: return "modal.agentFiles"
    default: return "corner.card"
    }
  }
}

// MARK: - A needs-you card's answers

/// What a needs-you card shows under its body (`NeedsYouCardBelow`): a quick ask's context to read before deciding
/// (an exact call whole in a carved well) and its answers, and why one didn't go (13 pt, the failure color,
/// design rule K27), 8 apart, 3 pt down; a big ask's one trailing filled Go to it.
@MainActor
final class NeedsYouBelow: NSView, CornerPart {
  private let stack: CornerStack
  private let problem: CornerText
  private var observation: StateObservation?

  /// `quiet`: the need in the card's quiet ink (a T3 Code thread's "Waiting for you in T3 Code"), not its body's.
  init(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host, need: String? = nil, quiet: Bool = false, here: Bool = true) {
    let needsYou = app.services.needsYou
    problem = CornerText("", font: DewType.font(13), color: .alert)
    problem.setAccessibilityIdentifier("needsYou.problem.\(entry.id)")
    ViewAnchors.tag(problem, "needsYou.problem.\(entry.id)")
    var parts: [any CornerPart] = []
    if let need {
      // The body's own 12 pt words, 2 pt under the task's line, never cut.
      let ink = NeedsYouCornerLook.ink(PaletteColors(app.palette))
      let words = CornerText(CornerCard.bodyWords(need, ink: quiet ? ink.quietLabel : ink.body))
      ViewAnchors.tag(words, "needsYou.need.\(entry.id)")
      parts.append(words)
    }
    if here {
      if let content = Self.content(app: app, entry: entry, host: host) { parts.append(content) }
      parts.append(problem)
    } else {
      // Its one main button, trailing, filled, at least 128 (design rule K3).
      parts.append(CornerButtonRow(app: app, buttons: [
        PromptCard.Button(title: "Go to it", role: .mainAction, testID: "needsYou.goTo.\(entry.id)", shortcutEnabled: false) { [weak needsYou] in
          guard let needsYou, !AgentInput.refuse(NeedsYou.onlyYouAnswer) else { return }
          needsYou.goTo(entry)
        },
      ]))
    }
    stack = CornerStack(parts, spacing: 8, top: need == nil ? 3 : -3)
    super.init(frame: .zero)
    addSubview(stack)
    // Why an answer didn't go: the card's own (`problems`), or its outside prompt's lasting row.
    let id = entry.id
    let promptProblem = AppExtras.needsYouAgents?.promptProblem(entry, needsYou: needsYou)
    let words: @MainActor @Sendable () -> String? = { [weak needsYou] in needsYou?.problems[id] ?? promptProblem?() }
    showProblem(here ? words() : nil)
    observation = StateObservation(value: words, changed: { [weak self] _ in
      guard let self, here else { return }
      self.showProblem(words())
      self.cornerCardResized()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func showProblem(_ words: String?) {
    problem.isHidden = words == nil
    problem.set(NSAttributedString(string: words ?? "", attributes: [.font: DewType.font(13), .foregroundColor: NSColor.alert]))
    problem.needsLayout = true
  }

  func restyle(_ colors: PaletteColors) {}

  func height(width: CGFloat) -> CGFloat { stack.height(width: width) }

  override func layout() {
    super.layout()
    stack.frame = bounds
  }

  /// The card's own answers by where its ask lives: a held page question's, an outside agent's Dew ask's, Dew Agent's
  /// question's, `dew ask-human`'s, an outside agent's own prompt's.
  private static func content(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> (any CornerPart)? {
    let needsYou = app.services.needsYou
    let answers: () -> Bool = { [weak needsYou] in needsYou?.answerable(entry, in: host) ?? false }
    if let modal = needsYou.heldModal(entry) {
      // Its line already says what the site wants: no row saying it again.
      return CornerAnswers.make(app: app, modal: modal, answers: answers) { [weak needsYou] in
        needsYou?.answeredInCard(modal) ?? false
      }
    }
    if let ask = needsYou.agentAsk(entry), let modal = ModalPresenter.Modal.agent(ask) {
      return CornerAgentBox(app: app, modal: modal, answers: answers, settle: { true })
    }
    if needsYou.pageAskAnswersInCard(entry) { return CornerPageAskAnswers(app: app, entry: entry, host: host) }
    if let part = AppExtras.needsYouAgents?.cardContent(app: app, entry: entry, host: host) { return part }
    if entry.kind == .keyRequest || entry.kind == .keyAsk {
      return NeedsYouKeyAnswers.make(app: app, entry: entry, host: host)
    }
    if entry.kind == .passwordDefault, let name = app.services.extensions?.passwordDefaultAskName {
      // Not now, then Use <name>: as the install's question, the main one on the right.
      typealias Text = ExtensionsSystem.PasswordDefaultAskText
      return CornerButtonRow(app: app, buttons: [
        PromptCard.Button(title: Text.notNow, role: .cancelAction, testID: "needsYou.passwordDefault.notNow", shortcutEnabled: false) { [weak needsYou] in
          needsYou?.answerPasswordDefault(entry, use: false, in: host)
        },
        PromptCard.Button(title: Text.use(name), role: .mainAction, testID: "needsYou.passwordDefault.use", shortcutEnabled: false) { [weak needsYou] in
          needsYou?.answerPasswordDefault(entry, use: true, in: host)
        },
      ])
    }
    if entry.kind == .passwordApp, let card = app.services.extensions?.passwordAppCard {
      // Connect's steps as a breadcrumb, then Done or Not now and Open or Get <name>: the main one on the right.
      typealias Text = ExtensionsSystem.PasswordAppCardText
      let row = CornerButtonRow(app: app, buttons: [
        PromptCard.Button(title: Text.quiet(card.stage), role: .cancelAction, testID: "needsYou.passwordApp.quiet", shortcutEnabled: false) { [weak needsYou] in
          needsYou?.answerPasswordApp(entry, main: false, in: host)
        },
        PromptCard.Button(title: Text.main(card.name, card.stage), role: .mainAction, testID: "needsYou.passwordApp.main", shortcutEnabled: false) { [weak needsYou] in
          needsYou?.answerPasswordApp(entry, main: true, in: host)
        },
      ])
      guard card.stage == .connect else { return row }
      let steps = CornerSteps.make(Text.steps(card.name), ink: NeedsYouCornerLook.ink(PaletteColors(app.palette)), id: "needsYou.passwordApp.steps")
      return CornerStack([steps, row], spacing: 12, top: 0)
    }
    return nil
  }
}

extension NeedsYou {
  /// A source's button for a card: the same title, role, list and call, behind the card's checks (the person's
  /// alone, out of the guard, the same ask still this card's), no key, and its own id (`needsYou.<source's id>.<entry>`).
  func cardButton(_ button: PromptCard.Button, entry: Entry, host: Host) -> PromptCard.Button {
    var copy = button
    copy.shortcutEnabled = false
    copy.testID = "needsYou.\(button.testID ?? "button.\(button.title)").\(entry.id)"
    copy.action = { [weak self] in
      guard let self, self.mayAnswer(entry, in: host) else { return }
      button.action()
      self.keysBack(from: host, now: true)
      self.refreshSoon()
    }
    copy.more = button.more.map { cardItem($0, entry: entry, host: host) }
    return copy
  }

  private func cardItem(_ item: DewMenuItem, entry: Entry, host: Host) -> DewMenuItem {
    var copy = item
    switch item.kind {
    case .action(let perform):
      copy.kind = .action { [weak self] in
        guard let self, self.mayAnswer(entry, in: host) else { return }
        perform()
        self.refreshSoon()
      }
    case .submenu(let items): copy.kind = .submenu(items.map { cardItem($0, entry: entry, host: host) })
    case .section(let items): copy.kind = .section(items.map { cardItem($0, entry: entry, host: host) })
    case .divider: break
    }
    return copy
  }
}

/// A choice in a corner card's ⌄ list (`AgentDialogDropdown.item`): an unticked one carries a blank 16 pt image, so every
/// title starts after the tick's column.
@MainActor
enum CornerMenu {
  static func item(_ title: String, checked: Bool, action: @escaping @MainActor () -> Void) -> DewMenuItem {
    DewMenuItem.button(title, image: checked ? nil : NSImage(size: NSSize(width: 16, height: 16)), checked: checked, action: action)
  }
}

// MARK: - A held question's answers

/// A question held for the person's answers in its needs-you card (`CornerAnswers`: a running job's unseen page's site
/// permission or camera / microphone, `NeedsYou.holds`): its buttons in one row (design rule K3), the lasting answers
/// in their button's ⌄. `settle` takes the question from its owner first and says whether it was still open there; only
/// then is it answered (once). Every control is the person's alone.
@MainActor
enum CornerAnswers {
  static func make(app: AppState, modal: ModalPresenter.Modal, answers: @escaping () -> Bool, settle: @escaping () -> Bool) -> any CornerPart {
    let only = NeedsYou.onlyYouAnswer
    /// Clicks only, the person's alone, not in the guard after the card came up, and once: its owner gives it up first.
    func button(_ title: String, role: ActionButtonRole, _ action: @escaping () -> Void) -> PromptCard.Button {
      PromptCard.Button(title: title, role: role, testID: "needsYou.button.\(title)", shortcutEnabled: false) {
        guard !AgentInput.refuse(only), answers(), settle() else { return }
        action()
      }
    }
    func row(_ buttons: [PromptCard.Button]) -> CornerButtonRow { CornerButtonRow(app: app, buttons: buttons, sharesRow: true) }
    /// A split button: its answer, and the source's other answers in its ⌄ list (nil: a divider), each behind the
    /// card's checks (`button`), its list's rows whole.
    func split(_ title: String, role: ActionButtonRole, _ action: @escaping () -> Void, rows: [(String, Bool, () -> Void)?],
               label: String = "More ways to allow") -> PromptCard.Button {
      var main = button(title, role: role, action)
      main.more = rows.map { row in
        guard let row else { return DewMenuItem.divider }
        let (title, checked, perform) = row
        let guarded = button(title, role: role, perform).action
        return CornerMenu.item(title, checked: checked) { guarded() }
      }
      main.moreLabel = label
      main.morePersonOnly = only
      return main
    }
    var parts: [any CornerPart] = []
    switch modal {
    case .permission(let request, _):
      if request.canAllowOnce {
        // Don't allow asks again next visit, Never allow (its ⌄) is the lasting block; Allow once, with Always
        // allow in its ⌄.
        parts.append(row([split("Don't allow", role: .cancelAction, { request.respond(.deny, remember: false) },
                                rows: [("Never allow", false, { request.respond(.deny, remember: true) })], label: "More ways to refuse"),
                          split("Allow once", role: .mainAction, { request.respond(.allow, remember: false) },
                                rows: [("Allow once", true, { request.respond(.allow, remember: false) }), nil,
                                       ("Always allow", false, { request.respond(.allow, remember: true) })])]))
      } else {
        // PromptCopy's labels and lengths: Not now (asked again), Always allow; no ⌄.
        let copy = PromptCopy.permissionAnswers(canAllowOnce: false)
        parts.append(row([button(copy.refuseTitle, role: .cancelAction) { request.respond(copy.refusal, remember: copy.remember(allow: false, toggle: false)) },
                          button(copy.allowTitle, role: .mainAction) { request.respond(.allow, remember: copy.remember(allow: true, toggle: false)) }]))
      }
    case .mediaCapture(let request, _, let isPrivate):
      // The centered camera card's System Settings note (D). Screen sharing is never held (`NeedsYou.holds`).
      if let note = MediaNote.note(for: request, screenShare: false) {
        let view = PermissionRows(rows: [], note: note, bodyInk: NeedsYouCornerLook.ink(PaletteColors(app.palette)).body)
        parts.append(CornerBox(view) { [weak view] width in view?.height(width: width) ?? 0 })
      }
      if request.canAllowOnce {
        // An extension's: Always allow first, Allow once in its ⌄ (`PageCards.alwaysAllowFirst`).
        let always = PageCards.alwaysAllowFirst(request)
        let first = always ? "Always allow" : "Allow once", second = always ? "Allow once" : "Always allow"
        parts.append(row([split("Don't allow", role: .cancelAction, { request.respond(allowed: [], remember: false) },
                                rows: [("Never allow", false, { request.respond(allowed: [], remember: true) })], label: "More ways to refuse"),
                          split(first, role: .mainAction, { request.respond(allowed: request.kinds, remember: always) },
                                rows: [(first, true, { request.respond(allowed: request.kinds, remember: always) }), nil,
                                       (second, false, { request.respond(allowed: request.kinds, remember: !always) })])]))
      } else {
        let copy = PromptCopy.mediaAnswers(screenShare: false, canAllowOnce: false, isPrivate: isPrivate)
        parts.append(row([button(copy.refuseTitle, role: .cancelAction) { request.respond(allowed: [], remember: copy.remember(allow: false, toggle: false)) },
                          button(copy.allowTitle, role: .mainAction) { request.respond(allowed: request.kinds, remember: copy.remember(allow: true, toggle: false)) }]))
      }
    default:
      break
    }
    return CornerStack(parts, spacing: 10, top: 2)
  }
}

// MARK: - An agent's box

/// An agent's box in a corner card (`AgentDialogCard` drawn bare inside a corner card): no icon tile or title of its
/// own (the card's title says who asks), what an answer lets it do in the card's 12 pt
/// (the primary at 85 %, 1 pt between lines, **bold** for the broad parts), a notice first (12 pt medium), a list in
/// its well, the footnote (12 pt gray, 12 down); then 10 pt down at the trailing end, the way out and the main answer
/// at one width filling the row, never under the wider one's words or 128, 8 apart, as tall (design rule K3,
/// `NeedsYouPlacement.pairWidths`). Where an answer applies (this site or every site) ends the main answer's list.
/// Clicks only, once its owner gives it up (`settle`), the person's alone.
@MainActor
final class CornerAgentBox: NSView, CornerPart {
  private let app: AppState
  private let modal: ModalPresenter.Modal
  private let answers: () -> Bool
  private let settle: () -> Bool
  private var everySite = false
  private var parts: [NSView] = []
  private var decline: PromptCard.ActionButton?
  private var main: (any PromptCardButtonView)?
  private var tips: [ToolTip] = []
  /// Gaps above each shown part, in order.
  private var gaps: [CGFloat] = []

  init(app: AppState, modal: ModalPresenter.Modal, answers: @escaping () -> Bool, settle: @escaping () -> Bool) {
    self.app = app
    self.modal = modal
    self.answers = answers
    self.settle = settle
    super.init(frame: .zero)
    // The box's own anchor, as the bare box and the centered dialog keep it.
    if case .agentPermission = modal { ViewAnchors.tag(self, "agentPermission.card") }
    build()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var permissions: AgentPermissions? { (NSApp.delegate as? AppDelegate)?.agentPermissions }

  /// The person's, out of the guard, once.
  private func go(_ body: () -> Void) {
    guard !AgentInput.refuse(AgentPermissionModalView.onlyYou), answers(), settle() else { return }
    body()
  }

  private func build() {
    for view in parts { view.removeFromSuperview() }
    decline?.removeFromSuperview()
    main?.removeFromSuperview()
    parts = []
    gaps = []
    tips = []
    var notice: String?, text: String?, list: AgentDialogList?, footnote: String?
    var buttons: [PromptCard.Button] = []
    switch modal {
    case .agentPermission(let question):
      let only = AgentPermissionModalView.onlyYou
      let asksScope = question.allowsLastingAnswers && question.allowsEverySite
      let wide = everySite && question.allowsEverySite
      let lengths = AgentPermissionModalView.lengths(question, everySite: wide)
      let mainLength = AgentPermissionModalView.mainLength(lengths)
      let dewAgent = AgentPermissions.isDewAgent(question.agent)
      let answer: (AgentAnswer, Bool) -> Void = { [weak self] answer, every in self?.go { self?.permissions?.answer(question, answer, everySite: every) } }
      let row = { (length: AgentPermissionModalView.Length) in
        AgentDialogDropdown.item(AgentPermissionModalView.allowTitle(length, everySite: wide, dewAgent: dewAgent, inList: true),
                                     checked: length == mainLength) { answer(AgentPermissionModalView.answer(length), wide) }
      }
      let lengthRows = lengths.count < 2 ? [] : [row(mainLength)] + lengths.filter { $0 != mainLength && $0 != .always }.map(row)
        + (lengths.contains(.always) ? [DewMenuItem.divider, row(.always)] : [])
      let scope = [
        AgentDialogDropdown.item("This site", checked: !wide) { [weak self] in
          guard let self, !AgentInput.refuse(only) else { return }
          self.everySite = false
          self.build()
          self.cornerCardResized()
        },
        AgentDialogDropdown.item("Every site", checked: wide) { [weak self] in
          guard let self, !AgentInput.refuse(only) else { return }
          self.everySite = true
          self.build()
          self.cornerCardResized()
        },
      ]
      // Where it applies ends the list ("Where": this site or every site), ticked as its button was.
      let more = asksScope ? lengthRows + (lengthRows.isEmpty ? [] : [.divider]) + [DewMenuItem.section("Where", scope)] : lengthRows
      let hint = dewAgent && mainLength == .session ? AgentPermissionModalView.sessionHint : nil
      buttons = [
        PromptCard.Button(title: AgentPermissionModalView.allowTitle(mainLength, everySite: wide, dewAgent: dewAgent), role: .mainAction,
                              shortcutEnabled: false, more: more, moreLabel: "More ways to allow", morePersonOnly: more.isEmpty ? nil : only,
                              toolTip: hint, hint: hint) { answer(AgentPermissionModalView.answer(mainLength), wide) },
        PromptCard.Button(title: "Don't allow", role: .cancelAction, shortcutEnabled: false) { answer(.deny, false) },
      ]
      notice = AgentPermissionModalView.noticeText(question)
      text = AgentPermissionModalView.allowsText(question, everySite: wide)
      footnote = AgentPermissionModalView.durationText(question)
    case .agentFiles(let question):
      buttons = [
        PromptCard.Button(title: question.files.count == 1 ? "Send 1 file" : "Send \(question.files.count) files", role: .mainAction,
                              shortcutEnabled: false) { [weak self] in self?.go { self?.permissions?.answer(question, allow: true) } },
        PromptCard.Button(title: "Don't allow", role: .cancelAction, shortcutEnabled: false) { [weak self] in
          self?.go { self?.permissions?.answer(question, allow: false) }
        },
      ]
      list = AgentFileModalView.listed(question)
    case .agentSwitch(let question):
      buttons = [
        PromptCard.Button(title: "Turn on AI agents", role: .mainAction, shortcutEnabled: false) { [weak self] in
          self?.go { self?.permissions?.answer(question, allow: true) }
        },
        PromptCard.Button(title: "Not now", role: .cancelAction, shortcutEnabled: false) { [weak self] in
          self?.go { self?.permissions?.answer(question, allow: false) }
        },
      ]
      notice = AgentPermissionModalView.signerText(question.agent)
      text = AgentSwitchModalView.text
    default:
      break
    }
    if let notice {
      add(CornerText(notice, font: DewType.font(12, weight: .medium), color: .labelColor), gap: 0, id: "agentDialog.notice")
    }
    if let text {
      // Made again at a new Text size (`CornerText` reads it each time).
      let marked = { () -> NSAttributedString in
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        let marked = NSMutableAttributedString(attributedString: PromptCard.markdown(text, strong: .bold))
        let all = NSRange(location: 0, length: marked.length)
        marked.addAttribute(.paragraphStyle, value: paragraph, range: all)
        marked.addAttribute(.foregroundColor, value: NSColor.labelColor.opacity(0.85), range: all)
        marked.enumerateAttribute(.font, in: all) { value, range, _ in
          let bold = (value as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
          marked.addAttribute(.font, value: DewType.font(12, weight: bold ? .bold : .regular), range: range)
        }
        return marked
      }
      let words = CornerText(marked())
      words.maxWidth = AgentDialogCard.textWidth
      add(words, gap: notice == nil ? 0 : 6, id: "agentDialog.text")
    }
    if let list { add(CornerAgentList(list: list), gap: text == nil ? 14 : 10, id: "agentDialog.list") }
    if let footnote {
      add(CornerText(footnote, font: DewType.font(12), color: .secondaryLabelColor), gap: 12, id: "agentDialog.footnote")
    }
    // Raised keys, as every corner card's (`CornerButtonRow`): the way out gray, the main one on its fill, a split one
    // (its ⌄ list) too, as a modal's.
    if let way = buttons.first(where: { $0.role == .cancelAction }) {
      let view = PromptCard.ActionButton(app: app, raised: true, spec: way)
      view.showsKeys = false
      addSubview(view)
      decline = view
    } else {
      decline = nil
    }
    if let spec = buttons.first(where: { $0.role == .mainAction }) {
      let view = PromptCard.makeButton(app: app, spec: spec, splitPadding: NeedsYouPlacement.splitPadding, raised: true)
      view.showsKeys = false
      addSubview(view)
      main = view
      if let text = spec.toolTip {
        let host = (view as? PromptCard.SplitButton)?.answerView ?? view
        tips.append(ToolTip(on: host, app: app, text: { text }, side: .above))
      }
    } else {
      main = nil
    }
    needsLayout = true
  }

  private func add(_ part: NSView & CornerPart, gap: CGFloat, id: String) {
    ViewAnchors.tag(part, id)
    addSubview(part)
    parts.append(part)
    gaps.append(gap)
  }

  private var rowHeight: CGFloat { PromptCard.ActionButton.height }

  private func place(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    for (part, gap) in zip(parts, gaps) {
      guard let part = part as? (any CornerPart) else { continue }
      y += gap
      let h = part.height(width: width)
      if apply { part.frame = CGRect(x: 0, y: y, width: width, height: h) }
      y += h
    }
    guard main != nil || decline != nil else { return y }
    y += parts.isEmpty ? 0 : 10
    let bh = rowHeight
    if apply {
      // One width filling the row, at least 128 each, 8 apart, its ⌄ inside the main answer.
      let widths = NeedsYouPlacement.pairWidths(decline: decline.map { $0.idealWidth }, main: main.map { $0.idealWidth }, in: width)
      var right = width
      if let main {
        main.frame = CGRect(x: right - widths.main, y: y, width: widths.main, height: bh)
        right -= widths.main + NeedsYouPlacement.buttonSpacing
      }
      if let decline {
        decline.frame = CGRect(x: right - widths.decline, y: y, width: widths.decline, height: bh)
      }
    }
    return y + bh
  }

  func height(width: CGFloat) -> CGFloat { place(width: width, apply: false) }

  override func layout() {
    super.layout()
    _ = place(width: bounds.width, apply: true)
  }
}

/// `AgentDialogCard.list` in a corner card: its heading (12 pt gray, 2 pt more under it), its items (13 pt, one line each
/// cut in the middle) and how many more (12 pt gray), 3 apart, 10 x 8 pt in, on the primary at 5 % (r8).
@MainActor
final class CornerAgentList: NSView, CornerPart {
  private let well = StillLayer()
  private var labels: [Label] = []
  private let hasHeading: Bool

  init(list: AgentDialogList) {
    hasHeading = list.heading != nil
    super.init(frame: .zero)
    wantsLayer = true
    well.cornerRadius = 8
    well.cornerCurve = .continuous
    well.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(well)
    func add(_ words: String, size: CGFloat, gray: Bool, middle: Bool) {
      let label = Label(labelWithString: words)
      DewType.track(label, size)
      label.textColor = gray ? .secondaryLabelColor : .labelColor
      label.lineBreakMode = middle ? .byTruncatingMiddle : .byTruncatingTail
      label.maximumNumberOfLines = 1
      addSubview(label)
      labels.append(label)
    }
    if let heading = list.heading { add(heading, size: 12, gray: true, middle: false) }
    for item in list.items { add(item, size: 13, gray: false, middle: true) }
    if let more = list.more { add(more, size: 12, gray: true, middle: false) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    guard !labels.isEmpty else { return 0 }
    var h: CGFloat = 16 + (hasHeading ? 2 : 0)
    for (k, label) in labels.enumerated() {
      if k > 0 { h += 3 }
      h += ceil(label.intrinsicContentSize.height)
    }
    return h
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    well.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: effectiveAppearance)
    var y: CGFloat = 8
    for (k, label) in labels.enumerated() {
      if k > 0 { y += 3 }
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 10 - 2, y: y, width: min(s.width, bounds.width - 20 + 4), height: s.height)
      y += ceil(s.height) + (k == 0 && hasHeading ? 2 : 0)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// Encrypted sync's Needs you cards (out of the sidebar's footer): another device's key request (Don't allow and
/// Show numbers, then the digits with Don't allow and Allow) and this Mac's own ask (the digits or how it ended,
/// Other ways and Ask again). The line in the body's 12 pt with the digits in 13 pt semibold monospaced, then the
/// answers in one row (design rule K3; `CornerButtonRow`: 128 each, trailing, the way out first, the one main last and
/// filled). Every answer is the person's, out of the guard, for the request the card was made for.
@MainActor
enum NeedsYouKeyAnswers {
  static func make(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> (any CornerPart)? {
    var parts: [any CornerPart] = []
    if !entry.need.isEmpty {
      let ink = NeedsYouCornerLook.ink(PaletteColors(app.palette))
      let words = CornerText(line(entry.need, ink: ink.body))
      ViewAnchors.tag(words, "needsYou.keyLine.\(entry.id)")
      parts.append(words)
    }
    let buttons = entry.kind == .keyRequest ? requestButtons(app: app, entry: entry, host: host) : askButtons(app: app, entry: entry, host: host)
    if !buttons.isEmpty { parts.append(CornerButtonRow(app: app, buttons: buttons)) }
    return parts.isEmpty ? nil : CornerStack(parts, spacing: 8, top: 3)
  }

  /// The line, its trailing digits ("482 913") in 13 pt semibold monospaced.
  static func line(_ text: String, ink: NSColor) -> NSAttributedString {
    let words = NSMutableAttributedString(attributedString: CornerCard.bodyWords(text, ink: ink))
    if let range = text.range(of: #"\d{3} \d{3}$"#, options: .regularExpression) {
      words.addAttribute(.font, value: DewType.font(13, weight: .semibold, design: .monospaced), range: NSRange(range, in: text))
    }
    return words
  }

  private static func requestButtons(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> [PromptCard.Button] {
    let needsYou = app.services.needsYou
    guard let approval = needsYou.keyRequest(entry, app: app) else { return [] }
    func button(_ title: String, _ role: ActionButtonRole, _ id: String, enabled: Bool = true,
                _ answer: @escaping (AppState, String) -> Void) -> PromptCard.Button {
      PromptCard.Button(title: title, role: role, testID: "needsYou.keyRequest.\(id)", shortcutEnabled: false, isEnabled: enabled) {
        [weak needsYou, weak app] in
        guard let needsYou, let app else { return }
        needsYou.answerKeyRequest(entry, in: host, app: app, answer)
      }
    }
    let refuse = button(KeyRequestCardText.dontAllow, .cancelAction, "refuse") { $0.refuseKeyRequest($1) }
    switch approval.stage {
    case .asking: return [refuse, button(KeyRequestCardText.showNumbers, .mainAction, "show") { $0.showKeyRequestNumbers($1) }]
    case .checking: return [refuse, button(KeyRequestCardText.allow, .mainAction, "allow", enabled: false) { $0.allowKeyRequest($1) }]
    case .digits: return [refuse, button(KeyRequestCardText.allow, .mainAction, "allow") { $0.allowKeyRequest($1) }]
    case .elsewhere: return []
    case .tooMany: return [button(KeyRequestCardText.dismiss, .cancelAction, "refuse") { $0.refuseKeyRequest($1) }]
    }
  }

  private static func askButtons(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> [PromptCard.Button] {
    guard let ask = app.keyAskShown else { return [] }
    let needsYou = app.services.needsYou
    func button(_ title: String, _ role: ActionButtonRole, _ id: String, _ act: @escaping (AppState) -> Void) -> PromptCard.Button {
      PromptCard.Button(title: title, role: role, testID: "needsYou.keyAsk.\(id)", shortcutEnabled: false) { [weak needsYou, weak app] in
        guard let needsYou, let app, needsYou.mayAnswer(entry, in: host) else { return }
        act(app)
        needsYou.keysBack(from: host, now: true)
      }
    }
    let other = button(KeyAskText.otherWays, KeyAskText.canAskAgain(ask) ? .secondaryAction : .mainAction, "open") { $0.openRecoveryCodePage() }
    guard KeyAskText.canAskAgain(ask) else { return [other] }
    return [other, button(KeyAskText.askTitle(ask), .mainAction, "again") { $0.askAgainForKey() }]
  }
}
