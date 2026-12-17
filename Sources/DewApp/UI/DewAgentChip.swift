import AppKit
import DewCore

/// A row of chips that gives the keys on when one is taken off with the keyboard (Dew Agent's picture row): the chip
/// leaves its removal to it.
@MainActor
protocol DewAgentChipRow: NSView {
  func removeWithKeyboard(_ chip: DewAgentChip, remove: () -> Void)
}

/// A choice chip (`DewAgentChipStyle`). Or, made with a picture (`init(app:picture:name:onRemove:)`), a removable
/// picture chip (design rule K17): the picture 32 pt square in a 4 pt even inset (design rule S2), at the inner radius
/// 4 of the chip's 8 (design rule R3), on Dew's embossed glass; under the pointer, or with the keyboard on it, its ✕
/// shows as a badge centered on the chip's top-trailing corner, half outside it (`DewAgentChipRemoveBadge`), and the
/// chip keeps its size. Or, made with a file (`init(app:file:onRemove:)`), a removable file chip, as tall: its 32 pt
/// tile (a PDF's first page, else its kind's symbol: `DewAgentFileLook`) in the same inset, then 8 pt on its name (12
/// medium, its middle cut, at most 190 pt) over its kind and size (11, secondary: "PDF · 12 pages"), 10 pt from its
/// end; the same ✕ badge, keyboard and Remove.
@MainActor
final class DewAgentChip: NSView {
  /// To VoiceOver as a button: enabled, its words its name, not elements of their own.
  override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let label = WrapLabel(wrappingLabelWithString: "")
  private let outline = StillShapeLayer()
  /// Off: Dew's embossed glass behind it.
  private let glass: EmbossedCard
  var action: (() -> Void)? { didSet { if (action == nil) != (oldValue == nil) { Pointer.refresh(self) } } }
  var on: Bool { didSet { needsLayout = true } }
  /// `DewAgentChipStyle(accent:background:)`: another accent than the theme's (Dew Agent's on its question card), and the plate
  /// when off (clear there).
  var accent: NSColor? { didSet { needsLayout = true } }
  var plainBackground: NSColor? { didSet { needsLayout = true } }
  private var pressed = false
  /// The theme's colors (read by `paletteObservation`, not in `layout()`).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  /// A picture chip's picture, its layer, its ✕, and whether the pointer is on it (the ✕ shows then, and while the
  /// chip has the keyboard).
  private var picture: CGImage?
  private let pictureLayer = StillLayer()
  private var remove: DewAgentChipRemoveBadge?
  private var onRemove: (() -> Void)?
  /// Its ✕ doesn't show for now (a report's file while it's sent); the owner refuses the keyboard's and VoiceOver's Remove.
  var removeLocked = false { didSet { if removeLocked != oldValue { needsLayout = true } } }
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// A file chip's tile and its two lines.
  private var fileTile: DewAgentFileLook.Tile?
  private let fileName = Label(labelWithString: "")
  private let fileDetail = Label(labelWithString: "")
  /// Removable (a picture's or a file's): its ✕ badge, the keyboard and Remove.
  private var removable: Bool { picture != nil || fileTile != nil }

  /// A picture chip: `picture`, named `name` to VoiceOver; its ✕ (on hover, or VoiceOver's Remove) calls `onRemove`.
  convenience init(app: AppState, picture: CGImage, name: String, onRemove: @escaping () -> Void) {
    self.init(app: app, title: "", on: false)
    self.picture = picture
    label.isHidden = true
    // The picture chip's radius is design rule K17's 8; the choice chip's 7 is its listed debt (D5, D6), unchanged
    // here.
    layer?.cornerRadius = Self.pictureRadius
    glass.cornerRadius = Self.pictureRadius
    pictureLayer.contents = picture
    pictureLayer.contentsGravity = .resizeAspectFill
    pictureLayer.masksToBounds = true
    pictureLayer.cornerRadius = Self.pictureRadius - Self.pictureInset
    pictureLayer.cornerCurve = .continuous
    layer?.addSublayer(pictureLayer)
    addRemove("Remove picture", onRemove)
    setAccessibilityRole(.image)
    setAccessibilityLabel(name)
  }

  /// A file chip of any tile: a report's picture or recording (`ReportMediaStrip`), its thumbnail, name and "0:42 · 48 MB".
  convenience init(app: AppState, tile: DewAgentFileLook.Tile, name: String, detail: String, spoken: String, onRemove: @escaping () -> Void) {
    self.init(app: app, title: "", on: false)
    label.isHidden = true
    layer?.cornerRadius = Self.pictureRadius
    glass.cornerRadius = Self.pictureRadius
    for part in tile.layers { layer?.addSublayer(part) }
    fileTile = tile
    fileName.stringValue = name
    DewType.track(fileName, 12, weight: .medium)
    fileName.textColor = .labelColor
    fileName.lineBreakMode = .byTruncatingMiddle
    fileDetail.stringValue = detail
    DewType.track(fileDetail, 11)
    fileDetail.textColor = .secondaryLabelColor
    fileDetail.lineBreakMode = .byTruncatingTail
    addSubview(fileName)
    addSubview(fileDetail)
    addRemove("Remove file", onRemove)
    setAccessibilityRole(.group)
    setAccessibilityLabel(spoken)
  }

  /// The ✕ badge over the chip's corner, and the keyboard's and VoiceOver's Remove.
  private func addRemove(_ words: String, _ onRemove: @escaping () -> Void) {
    // Design exception S3, K17: the ✕ lies over the chip's corner instead of the chip growing for it, so nothing beside it
    // moves under the pointer.
    let remove = DewAgentChipRemoveBadge(action: onRemove)
    remove.setAccessibilityLabel(words)
    remove.isHidden = true
    addSubview(remove)
    self.remove = remove
    self.onRemove = onRemove
    focusRingType = .default
    setAccessibilityCustomActions([YourButtons.action(words) { onRemove() }])
  }

  /// A file chip's words' width: the longer line, at most `fileTextMax`.
  private var fileTextWidth: CGFloat {
    let scale = window?.backingScaleFactor ?? 2
    let widest = max(fileName.attributedStringValue.size().width, fileDetail.attributedStringValue.size().width)
    return min(Self.fileTextMax, ceil(widest * scale) / scale)
  }

  static let fileTextMax: CGFloat = 190

  static let pictureSide: CGFloat = 32
  static let pictureInset: CGFloat = 4
  static let pictureRadius: CGFloat = 8

  init(app: AppState, title: String, on: Bool) {
    self.app = app
    self.on = on
    glass = EmbossedCard(app: app)
    // A button keeps the frame's fill (`EmbossedCardBackground(cornerRadius: 7, stepsUp: false)`).
    glass.stepsUp = false
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
    glass.cornerRadius = 7
    addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    layer?.addSublayer(outline)
    DewType.track(label, 12.5, weight: .medium)
    label.stringValue = title
    // One word (Work, School) is never broken inside: one line.
    if !title.contains(where: \.isWhitespace) { label.maximumNumberOfLines = 1 }
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(title)
    Pointer.button(self) { [weak self] in self?.action != nil }
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func size(maxWidth: CGFloat) -> CGSize {
    if fileTile != nil {
      // The tile, 8 pt, the words, 10 pt; the same hovered or not: the ✕ lies over the corner.
      let side = Self.pictureSide + 2 * Self.pictureInset
      return CGSize(width: min(maxWidth, Self.pictureInset + Self.pictureSide + 8 + fileTextWidth + 10), height: side)
    }
    if picture != nil {
      // The same hovered or not: the ✕ lies over the picture.
      let side = Self.pictureSide + 2 * Self.pictureInset
      return CGSize(width: side, height: side)
    }
    // The words' one-line width from the cell with no width limit, rounded up. (A wrapping field's intrinsic width is
    // measured against the frame it has, so it can come back short of the words, and the last letters wrapped: "Wor k",
    // "Scho ol".) The width is the words' rounded up TO THE PIXEL, not the point (at 1x the two agree): on macOS 27 at
    // 2x the "The cheapest" chip is 101.5 pt wide; rounded to a whole point it was 102, and each chip after it in the
    // row sat 1-3 px right.
    let words = label.attributedStringValue.size().width
    let scale = window?.backingScaleFactor ?? 2
    let natural = words > 0 ? ceil(words * scale) / scale
      : ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).width
        ?? label.intrinsicContentSize.width) - 4
    let w = min(natural, maxWidth - 20)
    let h = ceil(label.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
    return CGSize(width: w + 20, height: h + 14)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let accent = self.accent ?? colors.accent
    // On: the accent at 22 %; off: Dew's embossed glass, the same on every card in the chat.
    layer?.backgroundColor = (on ? accent.opacity(0.22) : NSColor.clear).cgColor(in: appearance)
    glass.isHidden = on
    glass.frame = bounds
    // `.overlay(RoundedRectangle(7).stroke(…, lineWidth: 1))`: the line on the chip's edge, half outside it, as the card
    // plate's; a layer border lay inside (macOS 27 at 2x: a pixel in on each side).
    clipsToBounds = false
    layer?.masksToBounds = false
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds, radius: 7)
    outline.strokeColor = (pressed && !on ? accent : NSColor.clear).cgColor(in: appearance)
    if let fileTile {
      outline.path = Shapes.continuous(bounds, radius: Self.pictureRadius)
      let inset = Self.pictureInset, side = Self.pictureSide
      fileTile.layout(CGRect(x: inset, y: inset, width: side, height: side), radius: Self.pictureRadius - inset, appearance: appearance,
                      scale: window?.backingScaleFactor ?? 2)
      let x = inset + side + 8
      let room = max(0, bounds.width - x - 10)
      // No detail (a report's picture still being made ready): the name alone, on the chip's middle.
      let ns = fileName.intrinsicContentSize, ds = fileDetail.stringValue.isEmpty ? .zero : fileDetail.intrinsicContentSize
      let top = ((bounds.height - ns.height - ds.height) / 2).rounded()
      fileName.frame = CGRect(x: x - 2, y: top, width: room + 4, height: ns.height)
      fileDetail.frame = CGRect(x: x - 2, y: top + ns.height, width: room + 4, height: ds.height)
      placeRemove()
      return
    }
    if picture != nil {
      outline.path = Shapes.continuous(bounds, radius: Self.pictureRadius)
      let inset = Self.pictureInset, side = Self.pictureSide
      pictureLayer.frame = CGRect(x: inset, y: inset, width: side, height: side)
      placeRemove()
      return
    }
    label.textColor = .labelColor
    label.frame = CGRect(x: 10 - 2, y: 7, width: bounds.width - 20 + 4, height: bounds.height - 14)
  }

  /// A picture or file chip's ✕: centered on the chip's top-trailing corner where its curve is (the arc's 45° point, the
  /// radius × (1 − 1/√2) in from each edge), partly outside it; its hit box too, reaching no further past the chip than
  /// the gap to the next one (`pictureGap`), so it never covers that chip or the field's edge.
  private func placeRemove() {
    guard let remove else { return }
    let hit = DewAgentChipRemoveBadge.hitSide
    let inward = Self.pictureRadius * (1 - 1 / 2.squareRoot())
    let center = CGPoint(x: bounds.maxX - inward, y: inward)
    let box = CGRect(x: center.x - hit / 2, y: center.y - hit / 2, width: hit, height: hit)
      .intersection(bounds.insetBy(dx: -Self.pictureGap, dy: -Self.pictureGap))
    remove.isHidden = removeLocked || !(hovering || hasKeyboard)
    remove.frame = box
    remove.plateCenter = CGPoint(x: center.x - box.minX, y: center.y - box.minY)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    guard removable else { return }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
    overhangMoved()
  }
  override var frame: NSRect {
    didSet { if frame != oldValue { overhangMoved() } }
  }

  func setHover(_ on: Bool) {
    guard removable, on != hovering else { return }
    hovering = on
    needsLayout = true
  }

  // MARK: The keyboard (a picture chip): Tab reaches it with Full Keyboard Access, whose ring macOS draws
  // (design rule M10); its ✕ shows while it has the keys, and Delete or Space takes it off.

  private var hasKeyboard: Bool { window?.firstResponder === self }
  // The keyboard reaches it by Tab (Full Keyboard Access), never by a click: a click on a picture or file leaves the keys
  // in the field, where the person is typing.
  override var acceptsFirstResponder: Bool { removable && NSApp.currentEvent?.type != .leftMouseDown }
  override var canBecomeKeyView: Bool { removable && NSApp.isFullKeyboardAccessEnabled }
  override func becomeFirstResponder() -> Bool {
    needsLayout = true
    return super.becomeFirstResponder()
  }
  override func resignFirstResponder() -> Bool {
    needsLayout = true
    return super.resignFirstResponder()
  }
  override func drawFocusRingMask() {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.addPath(Shapes.continuous(bounds, radius: Self.pictureRadius))
    context.fillPath()
  }
  override var focusRingMaskBounds: NSRect { bounds }
  override func keyDown(with event: NSEvent) {
    guard removable, let onRemove else { return super.keyDown(with: event) }
    switch event.keyCode {
    // Delete, Forward Delete, Space: the keys go on to the next chip, or back to the field when none is left.
    case 51, 117, 49: if let row = superview as? DewAgentChipRow { row.removeWithKeyboard(self, remove: onRemove) } else { onRemove() }
    default: super.keyDown(with: event)
    }
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    stopOverhang()
    setHover(true)
  }
  // Pointer action: none — the hover look (onto its ✕, past the chip's edge, it stays)
  override func mouseExited(with event: NSEvent) { pointerLeft(event.locationInWindow) }

  /// The pointer left the chip or its ✕ (either's tracking area): the hover goes on while it's on either. Off the chip
  /// but on the ✕'s part past its edge, it's followed there (`followOverhang`).
  fileprivate func pointerLeft(_ windowPoint: NSPoint) {
    guard removable else { return }
    if bounds.contains(convert(windowPoint, from: nil)) { return stopOverhang() }
    if pointerOnBadge(windowPoint) {
      if overhang == nil { followOverhang() }
      return
    }
    stopOverhang()
    setHover(false)
  }

  /// The pointer on the part of the ✕ past the chip's edge, where no tracking area of the chip's or the ✕'s reaches (both
  /// are clipped to the chip): a tracking area over the ✕ on the window's content view, which nothing clips, until the
  /// pointer leaves it. Back on the chip, the chip's tracking takes over; off the ✕, the hover ends.
  private var overhang: (area: NSTrackingArea, host: NSView)?
  private lazy var overhangExit = DewAgentChipOverhangExit { [weak self] at in self?.leftOverhang(at) }
  private func followOverhang() {
    stopOverhang()
    guard let remove, let host = window?.contentView else { return }
    // Pointer action: none — the hover look (its end, past the chip's edge)
    let area = NSTrackingArea(rect: host.convert(remove.bounds, from: remove), options: [.mouseEnteredAndExited, .activeAlways, .assumeInside],
                              owner: overhangExit)
    host.addTrackingArea(area)
    overhang = (area, host)
  }
  /// Off the ✕'s part past the edge (`windowPoint`, where it left).
  private func leftOverhang(_ windowPoint: NSPoint) {
    guard overhang != nil else { return }
    stopOverhang()
    guard hovering, !bounds.contains(convert(windowPoint, from: nil)) else { return }
    setHover(false)
  }
  private func stopOverhang() {
    if let overhang { overhang.host.removeTrackingArea(overhang.area) }
    overhang = nil
  }
  /// The chip moved while the pointer was on the ✕'s part past its edge (a chip before it taken off, its row laid out
  /// again, a scroll): the area over the ✕ goes with it while the pointer is still on the ✕, and otherwise the hover ends
  /// as it would have had the pointer left (`pointerLeft`), though the pointer didn't move.
  private func overhangMoved() {
    guard overhang != nil, let window else { return }
    stopOverhang()
    pointerLeft(window.mouseLocationOutsideOfEventStream)
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil { stopOverhang() }
  }

  /// Between chips in a row: the room a chip's ✕ hangs into.
  static let pictureGap: CGFloat = 10

  /// Whether `windowPoint` is on the ✕ while it shows (it hangs past the chip's edge).
  private func pointerOnBadge(_ windowPoint: NSPoint) -> Bool {
    guard let remove, !remove.isHidden else { return false }
    return remove.frame.contains(convert(windowPoint, from: nil))
  }

  /// The ✕ under `windowPoint` when it shows (it lies partly outside the chip, so what holds the chip asks).
  func badgeHit(_ windowPoint: NSPoint) -> NSView? { pointerOnBadge(windowPoint) ? remove : nil }

  override func hitTest(_ point: NSPoint) -> NSView? {
    if let superview, let remove, pointerOnBadge(superview.convert(point, to: nil)) { return remove }
    return super.hitTest(point)
  }

  private func press(_ on: Bool) {
    pressed = on
    let s: CGFloat = on ? 0.97 : 1
    let transform = PeekSpring.transform(scale: CGSize(width: s, height: s), of: layer!, size: bounds.size)
    layer?.transform = transform
    needsLayout = true
  }

  // (No action: a sent form's chip, `.disabled`: no press, the arrow, nothing for VoiceOver to press.)
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { if action != nil { press(true) } }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard action != nil else { return }
    press(false)
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
  override func accessibilityPerformPress() -> Bool {
    guard let action else { return false }
    action()
    return true
  }
  override func isAccessibilityEnabled() -> Bool { action != nil }
}

/// Hears the pointer leave a chip's ✕ past the chip's edge (`DewAgentChip.followOverhang`): an owner of its own, so the
/// chip's own enter and exit stay the chip's.
@MainActor
final class DewAgentChipOverhangExit: NSResponder {
  private let left: (NSPoint) -> Void

  init(left: @escaping (NSPoint) -> Void) {
    self.left = left
    super.init()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // Pointer action: none — the hover look (the pointer off the ✕ past the chip's edge)
  override func mouseExited(with event: NSEvent) { left(event.locationInWindow) }
}

/// A picture chip's ✕ (`DewAgentChip`): a 16 pt squircle plate (design rule R4) centered on the chip's top-trailing
/// corner, in a 24 pt hit box (design rule K25's), on its own plate so it reads on any picture, light or dark. Lazy
/// Search's remove button (`lazySearch.removeSuggestion`: `xmark` 9 bold on a squircle plate at radius 6, darker under
/// the pointer) made small, on the window's own color instead of a tint of it, with a hairline and a soft shadow to
/// lift it off the picture.
@MainActor
final class DewAgentChipRemoveBadge: NSView {
  static let plateSide: CGFloat = 16
  static let hitSide: CGFloat = 24
  /// Where the plate's center is in the badge (the chip's corner): the hit box is trimmed at the chip's side.
  var plateCenter = CGPoint(x: 12, y: 12) { didSet { needsLayout = true } }
  private let plate = CAShapeLayer()
  private let glyph = StillLayer()
  private let action: () -> Void
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(action: @escaping () -> Void) {
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    plate.lineWidth = 0.5
    plate.shadowOpacity = 1
    plate.shadowRadius = 1.5
    plate.shadowOffset = CGSize(width: 0, height: -0.5)
    layer?.addSublayer(plate)
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let side = Self.plateSide
    let box = CGRect(x: plateCenter.x - side / 2, y: plateCenter.y - side / 2, width: side, height: side)
    plate.frame = bounds
    plate.path = Shapes.continuous(box, radius: 5)
    let dark = ColorMath.isDark(appearance)
    // The window's color, a step toward the ink under the pointer and pressed (Lazy Search's 8 % → 16 %).
    let toward: CGFloat = pressed ? 0.16 : hovering ? 0.08 : 0
    var fill = CGColor(gray: dark ? 0.15 : 1, alpha: 0.94)
    appearance.performAsCurrentDrawingAppearance {
      let base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .white
      let ink = NSColor.labelColor.usingColorSpace(.sRGB) ?? .black
      fill = (base.blended(withFraction: toward, of: ink) ?? base).withAlphaComponent(0.94).cgColor
    }
    plate.fillColor = fill
    plate.strokeColor = NSColor.labelColor.opacity(dark ? 0.22 : 0.14).cgColor(in: appearance)
    plate.shadowColor = NSColor.black.opacity(dark ? 0.5 : 0.25).cgColor(in: appearance)
    if let image = SymbolImages.image("xmark", pointSize: 8, weight: .bold, color: NSColor.labelColor.opacity(hovering ? 0.95 : 0.75),
                                     appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glyph)
      glyph.frame = CGRect(x: box.midX - image.size.width / 2, y: box.midY - image.size.height / 2,
                           width: image.size.width, height: image.size.height)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    // Its own bounds, not the visible rect: half of it lies past the chip, which would clip a visible rect.
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    hovering = false
    needsLayout = true
    (superview as? DewAgentChip)?.pointerLeft(event.locationInWindow)
  }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
  override func accessibilityPerformPress() -> Bool {
    action()
    return true
  }
}
